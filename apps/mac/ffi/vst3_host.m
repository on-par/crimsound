#include "vst3_host.h"
#include "mac.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

bool vst3_same(const TUID a, const TUID b) { return memcmp(a, b, sizeof(TUID)) == 0; }

static uint32_t immortal(void *self) {
    (void)self;
    return 1000;
}

// Defines a query function for an object that offers one interface beyond FUnknown.
#define QUERY(name, IID)                                                              \
    static tresult name(void *self, const TUID iid, void **out) {                     \
        bool known = vst3_same(iid, IID_FUnknown) || vst3_same(iid, IID);             \
        *out = known ? self : NULL;                                                   \
        if (known) ((FUnknown *)self)->v->add_ref(self);                              \
        return known ? kResultOk : kNoInterface;                                      \
    }

// Streams

typedef struct {
    IBStream iface;
    _Atomic uint32_t refs;
    CFMutableDataRef data;
    int64_t pos;
} StateStream;

QUERY(state_stream_query, IID_IBStream)

static uint32_t state_stream_add_ref(void *self) { return atomic_fetch_add(&((StateStream *)self)->refs, 1) + 1; }

static uint32_t state_stream_release(void *self) {
    StateStream *s = self;
    uint32_t left = atomic_fetch_sub(&s->refs, 1) - 1;
    if (left == 0) {
        CFRelease(s->data);
        free(s);
    }
    return left;
}

static tresult state_stream_read(void *self, void *to, int32_t n, int32_t *done) {
    StateStream *s = self;
    int64_t room = CFDataGetLength(s->data) - s->pos;
    int32_t take = n < 0 || room <= 0 ? 0 : room < n ? (int32_t)room : n;
    if (take) memcpy(to, CFDataGetBytePtr(s->data) + s->pos, (size_t)take);
    s->pos += take;
    if (done) *done = take;
    return n < 0 ? kInvalidArgument : kResultOk;
}

static tresult state_stream_write(void *self, void *from, int32_t n, int32_t *done) {
    StateStream *s = self;
    if (done) *done = 0;
    if (n < 0) return kInvalidArgument;
    if (s->pos + n > CFDataGetLength(s->data)) CFDataSetLength(s->data, s->pos + n);
    if (n) memcpy(CFDataGetMutableBytePtr(s->data) + s->pos, from, (size_t)n);
    s->pos += n;
    if (done) *done = n;
    return kResultOk;
}

static tresult state_stream_seek(void *self, int64_t pos, int32_t mode, int64_t *now) {
    StateStream *s = self;
    int64_t base = mode == 0 ? 0 : mode == 1 ? s->pos : CFDataGetLength(s->data);
    if (mode < 0 || mode > 2 || base + pos < 0) return kInvalidArgument;
    s->pos = base + pos;
    if (now) *now = s->pos;
    return kResultOk;
}

static tresult state_stream_tell(void *self, int64_t *pos) {
    *pos = ((StateStream *)self)->pos;
    return kResultOk;
}

static const struct IBStreamTable STREAM = {state_stream_query, state_stream_add_ref, state_stream_release, state_stream_read, state_stream_write, state_stream_seek, state_stream_tell};

IBStream *vst3_stream(NSData *content) {
    StateStream *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->iface.v = &STREAM;
    s->refs = 1;
    s->data = (CFMutableDataRef)CFBridgingRetain(content ? [content mutableCopy] : [NSMutableData data]);
    return &s->iface;
}

NSData *vst3_stream_data(IBStream *s) { return [(__bridge NSData *)((StateStream *)s)->data copy]; }

// Attribute lists and messages, which a plugin's two halves use to talk to each other. A plugin may
// make them on any thread, its render thread included, so they are plain memory: a pool of blocks,
// each a message with its list. Off the render thread the heap helps out when the pool cannot.

#define BLOCKS 64
#define BLOCK_ROOM 8192

typedef struct Attribute {
    struct Attribute *next;
    const char *key;
    enum { IS_INT, IS_FLOAT, IS_BINARY } kind;
    uint32_t bytes, room;
    union {
        int64_t whole;
        double real;
        void *data;
    };
} Attribute;

typedef struct Extra {
    struct Extra *next;
    _Alignas(16) char data[];
} Extra;

typedef struct Block {
    IMessage message;
    IAttributeList list;
    _Atomic uint32_t message_refs, list_refs; // a message holds one of its list's
    const char *id;
    Attribute *first;
    Extra *extras;
    uint32_t used;
    bool pooled;
    struct Block *next_dead;
    _Alignas(16) char room[BLOCK_ROOM];
} Block;

static Block pool[BLOCKS];
static _Atomic uint64_t taken; // a bit per block in the pool
static _Atomic(pthread_t) renderers[POOL_MOST]; // the threads that are rendering a VST3 now
static _Atomic uint32_t refused;
static _Atomic(Block *) dead; // let go of on the render thread, which cannot free them

void vst3_rendering(bool on) { atomic_store_explicit(&renderers[pool_here()], on ? pthread_self() : NULL, memory_order_relaxed); }

static bool on_renderer(void) {
    for (int i = 0; i < POOL_MOST; i++)
        if (atomic_load_explicit(&renderers[i], memory_order_relaxed) == pthread_self()) return true;
    return false;
}

// Written once, so that no page of it is missing on the audio thread.
void vst3_warm_pool(void) {
    static bool warm;
    if (!warm) memset(pool, 0, sizeof pool);
    warm = true;
}

static void drop_block(Block *b);

void vst3_host_poll(void) {
    for (Block *b = atomic_exchange(&dead, NULL); b;) {
        Block *next = b->next_dead;
        drop_block(b);
        b = next;
    }
    uint32_t n = atomic_exchange(&refused, 0);
    if (n) daw_log("warn", "vst3.message", (int32_t)n, "this many messages or attributes were refused: too many or too large for a render thread");
}

static void *refuse(void) {
    atomic_fetch_add_explicit(&refused, 1, memory_order_relaxed);
    return NULL;
}

static Block *take_block(void) {
    uint64_t was = atomic_load(&taken);
    while (~was) {
        int at = __builtin_ctzll(~was);
        if (!atomic_compare_exchange_weak(&taken, &was, was | 1ull << at)) continue;
        Block *b = &pool[at];
        b->id = NULL;
        b->first = NULL;
        b->extras = NULL;
        b->used = 0;
        b->pooled = true;
        return b;
    }
    Block *b = on_renderer() ? NULL : calloc(1, sizeof *b);
    return b ?: refuse();
}

static void drop_block(Block *b) {
    if ((b->extras || !b->pooled) && on_renderer()) {
        b->next_dead = atomic_load(&dead);
        while (!atomic_compare_exchange_weak(&dead, &b->next_dead, b)) {}
        return;
    }
    while (b->extras) {
        Extra *e = b->extras;
        b->extras = e->next;
        free(e);
    }
    if (b->pooled) atomic_fetch_and(&taken, ~(1ull << (b - pool)));
    else free(b);
}

// Memory that lives as long as the block.
static void *room_in(Block *b, uint32_t bytes) {
    uint32_t need = bytes <= BLOCK_ROOM ? (bytes + 15) & ~15u : BLOCK_ROOM + 1;
    if (need <= BLOCK_ROOM - b->used) {
        void *at = b->room + b->used;
        b->used += need;
        return at;
    }
    Extra *e = on_renderer() ? NULL : malloc(sizeof *e + bytes);
    if (!e) return refuse();
    e->next = b->extras;
    b->extras = e;
    return e->data;
}

static const char *copy_of(Block *b, const char *text) {
    size_t n = strlen(text) + 1;
    char *own = n <= UINT32_MAX / 2 ? room_in(b, (uint32_t)n) : NULL;
    return own ? memcpy(own, text, n) : NULL;
}

static Block *block_of_list(void *self) { return (Block *)((char *)self - offsetof(Block, list)); }

QUERY(attributes_query, IID_IAttributeList)

static uint32_t attributes_add_ref(void *self) { return atomic_fetch_add(&block_of_list(self)->list_refs, 1) + 1; }

static uint32_t attributes_release(void *self) {
    Block *b = block_of_list(self);
    uint32_t left = atomic_fetch_sub(&b->list_refs, 1) - 1;
    if (left == 0) drop_block(b);
    return left;
}

static Attribute *find(Block *b, const char *key) {
    Attribute *a = key ? b->first : NULL;
    while (a && strcmp(a->key, key) != 0) a = a->next;
    return a;
}

static Attribute *entry(Block *b, const char *key) {
    Attribute *a = find(b, key);
    if (a || !key) return a;
    a = room_in(b, sizeof *a);
    const char *own = a ? copy_of(b, key) : NULL;
    if (!own) return NULL;
    *a = (Attribute){.next = b->first, .key = own};
    b->first = a;
    return a;
}

static tresult set_int(void *self, const char *key, int64_t value) {
    Attribute *a = entry(block_of_list(self), key);
    if (!a) return key ? kResultFalse : kInvalidArgument;
    a->kind = IS_INT;
    a->room = 0;
    a->whole = value;
    return kResultOk;
}

static tresult set_float(void *self, const char *key, double value) {
    Attribute *a = entry(block_of_list(self), key);
    if (!a) return key ? kResultFalse : kInvalidArgument;
    a->kind = IS_FLOAT;
    a->room = 0;
    a->real = value;
    return kResultOk;
}

static tresult get_int(void *self, const char *key, int64_t *out) {
    Attribute *a = find(block_of_list(self), key);
    if (!a || a->kind != IS_INT) return kResultFalse;
    *out = a->whole;
    return kResultOk;
}

static tresult get_float(void *self, const char *key, double *out) {
    Attribute *a = find(block_of_list(self), key);
    if (!a || a->kind != IS_FLOAT) return kResultFalse;
    *out = a->real;
    return kResultOk;
}

static tresult set_binary(void *self, const char *key, const void *data, uint32_t bytes) {
    Block *b = block_of_list(self);
    if (!key || (!data && bytes)) return kInvalidArgument;
    Attribute *a = entry(b, key);
    if (!a) return kResultFalse;
    if (a->kind != IS_BINARY || a->room < bytes || !a->data) {
        void *room = room_in(b, bytes);
        if (!room) return kResultFalse;
        a->kind = IS_BINARY;
        a->room = bytes;
        a->data = room;
    }
    a->bytes = bytes;
    if (bytes) memmove(a->data, data, bytes); // it may be what this very list gave out
    return kResultOk;
}

static tresult get_binary(void *self, const char *key, const void **out, uint32_t *bytes) {
    Attribute *a = find(block_of_list(self), key);
    if (!a || a->kind != IS_BINARY) return kResultFalse;
    *out = a->data;
    *bytes = a->bytes;
    return kResultOk;
}

static tresult set_string(void *self, const char *key, const uint16_t *text) {
    if (!text) return kInvalidArgument;
    uint32_t n = 0;
    while (text[n]) n++;
    return set_binary(self, key, text, (n + 1) * 2);
}

static tresult get_string(void *self, const char *key, uint16_t *out, uint32_t bytes) {
    Attribute *a = find(block_of_list(self), key);
    if (!a || a->kind != IS_BINARY || a->bytes < 2 || bytes < 2) return kResultFalse;
    size_t n = (a->bytes < bytes ? a->bytes : bytes) & ~1u;
    memcpy(out, a->data, n);
    out[n / 2 - 1] = 0;
    return kResultOk;
}

static const struct IAttributeListTable ATTRIBUTES = {attributes_query, attributes_add_ref, attributes_release, set_int, get_int, set_float,
                                                      get_float, set_string, get_string, set_binary, get_binary};

QUERY(message_query, IID_IMessage)

static uint32_t message_add_ref(void *self) { return atomic_fetch_add(&((Block *)self)->message_refs, 1) + 1; }

static uint32_t message_release(void *self) {
    Block *b = self;
    uint32_t left = atomic_fetch_sub(&b->message_refs, 1) - 1;
    if (left == 0) attributes_release(&b->list);
    return left;
}

static const char *message_get_id(void *self) { return ((Block *)self)->id; }
static void message_set_id(void *self, const char *id) { ((Block *)self)->id = id ? copy_of(self, id) : NULL; }
static void *message_attributes(void *self) { return &((Block *)self)->list; }

static const struct IMessageTable MESSAGE = {message_query, message_add_ref, message_release, message_get_id, message_set_id, message_attributes};

static Block *new_block(void) {
    Block *b = take_block();
    if (!b) return NULL;
    b->message.v = &MESSAGE;
    b->list.v = &ATTRIBUTES;
    atomic_store(&b->message_refs, 1);
    atomic_store(&b->list_refs, 1);
    return b;
}

// The host itself

QUERY(host_query, IID_IHostApplication)

static tresult host_name(void *self, String128 out) {
    (void)self;
    static const char name[] = "CrimSound";
    memset(out, 0, sizeof(String128));
    for (size_t i = 0; i < sizeof name; i++) out[i] = (uint16_t)name[i];
    return kResultOk;
}

static tresult host_create(void *self, const TUID cid, const TUID iid, void **out) {
    (void)self;
    *out = NULL;
    bool list = vst3_same(cid, IID_IAttributeList) && vst3_same(iid, IID_IAttributeList);
    if (!list && !(vst3_same(cid, IID_IMessage) && vst3_same(iid, IID_IMessage))) return kNoInterface;
    Block *b = new_block();
    if (b) *out = list ? (void *)&b->list : (void *)&b->message;
    return b ? kResultOk : kResultFalse;
}

static const struct IHostApplicationTable HOST = {host_query, immortal, immortal, host_name, host_create};

IHostApplication *vst3_host(void) {
    static IHostApplication host = {&HOST};
    return &host;
}

// Parameter changes, used on the audio thread

QUERY(queue_query, IID_IParamValueQueue)
static uint32_t queue_id(void *self) { return ((ParamQueue *)self)->id; }
static int32_t queue_count(void *self) { return ((ParamQueue *)self)->count; }

static tresult queue_point(void *self, int32_t ix, int32_t *offset, double *value) {
    ParamQueue *q = self;
    if (ix < 0 || ix >= q->count) return kInvalidArgument;
    *offset = q->points[ix].offset;
    *value = q->points[ix].value;
    return kResultOk;
}

static int32_t put_point(ParamQueue *q, int32_t offset, double value) {
    int32_t at = q->count;
    while (at > 0 && q->points[at - 1].offset >= offset) at--;
    bool same = at < q->count && q->points[at].offset == offset;
    if (!same && q->count == QUEUE_POINTS) {
        // What the parameter ends the block with matters most.
        if (at < q->count) return -1;
        at--;
    } else if (!same) {
        memmove(&q->points[at + 1], &q->points[at], (size_t)(q->count - at) * sizeof *q->points);
        q->count++;
    }
    q->points[at].offset = offset;
    q->points[at].value = value;
    return at;
}

static tresult queue_add(void *self, int32_t offset, double value, int32_t *ix) {
    int32_t at = put_point(self, offset, value);
    if (ix && at >= 0) *ix = at;
    return at >= 0 ? kResultOk : kResultFalse;
}

static const struct IParamValueQueueTable QUEUE = {queue_query, immortal, immortal, queue_id, queue_count, queue_point, queue_add};

void param_queue_put(ParamQueue *q, int32_t offset, double value) { put_point(q, offset, value); }

QUERY(changes_query, IID_IParameterChanges)
static int32_t changes_count(void *self) { return ((ParamChanges *)self)->count; }

static void *changes_get(void *self, int32_t ix) {
    ParamChanges *c = self;
    return ix >= 0 && ix < c->count ? &c->queues[ix] : NULL;
}

static void *changes_add(void *self, const uint32_t *id, int32_t *ix) {
    ParamChanges *c = self;
    int32_t at = 0;
    while (at < c->count && c->queues[at].id != *id) at++;
    if (at == PARAM_QUEUES) return NULL;
    if (at == c->count) {
        ParamQueue *q = &c->queues[at];
        q->iface.v = &QUEUE;
        q->id = *id;
        q->count = 0;
        c->count++;
    }
    if (ix) *ix = at;
    return &c->queues[at];
}

static const struct IParameterChangesTable CHANGES = {changes_query, immortal, immortal, changes_count, changes_get, changes_add};

void param_changes_init(ParamChanges *c) {
    c->iface.v = &CHANGES;
    c->count = 0;
}

ParamQueue *param_changes_queue(ParamChanges *c, uint32_t id) { return changes_add(c, &id, NULL); }

// Events

QUERY(events_query, IID_IEventList)
static int32_t no_count(void *self) { (void)self; return 0; }
static tresult no_event(void *self, int32_t ix, Event *out) { (void)self, (void)ix, (void)out; return kResultFalse; }
static tresult ignore_event(void *self, Event *event) { (void)self, (void)event; return kResultOk; }
static const struct IEventListTable NO_EVENTS = {events_query, immortal, immortal, no_count, no_event, ignore_event};

IEventList *vst3_no_events(void) {
    static IEventList none = {&NO_EVENTS};
    return &none;
}

static int32_t events_count(void *self) { return ((Events *)self)->count; }

static tresult events_get(void *self, int32_t ix, Event *out) {
    Events *e = self;
    if (ix < 0 || ix >= e->count) return kInvalidArgument;
    *out = e->events[ix];
    return kResultOk;
}

static tresult events_put(void *self, Event *event) { return events_add(self, event) ? kResultOk : kResultFalse; }
static const struct IEventListTable EVENTS = {events_query, immortal, immortal, events_count, events_get, events_put};

void events_init(Events *e) {
    e->iface.v = &EVENTS;
    e->count = 0;
}

bool events_add(Events *e, const Event *event) {
    if (e->count == MOST_VST3_EVENTS) return false;
    e->events[e->count++] = *event;
    return true;
}
