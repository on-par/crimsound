#include "vst3_host.h"
#include <stdatomic.h>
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
} Stream;

QUERY(stream_query, IID_IBStream)

static uint32_t stream_add_ref(void *self) { return atomic_fetch_add(&((Stream *)self)->refs, 1) + 1; }

static uint32_t stream_release(void *self) {
    Stream *s = self;
    uint32_t left = atomic_fetch_sub(&s->refs, 1) - 1;
    if (left == 0) {
        CFRelease(s->data);
        free(s);
    }
    return left;
}

static tresult stream_read(void *self, void *to, int32_t n, int32_t *done) {
    Stream *s = self;
    int64_t room = CFDataGetLength(s->data) - s->pos;
    int32_t take = n < 0 || room <= 0 ? 0 : room < n ? (int32_t)room : n;
    if (take) memcpy(to, CFDataGetBytePtr(s->data) + s->pos, (size_t)take);
    s->pos += take;
    if (done) *done = take;
    return n < 0 ? kInvalidArgument : kResultOk;
}

static tresult stream_write(void *self, void *from, int32_t n, int32_t *done) {
    Stream *s = self;
    if (done) *done = 0;
    if (n < 0) return kInvalidArgument;
    if (s->pos + n > CFDataGetLength(s->data)) CFDataSetLength(s->data, s->pos + n);
    if (n) memcpy(CFDataGetMutableBytePtr(s->data) + s->pos, from, (size_t)n);
    s->pos += n;
    if (done) *done = n;
    return kResultOk;
}

static tresult stream_seek(void *self, int64_t pos, int32_t mode, int64_t *now) {
    Stream *s = self;
    int64_t base = mode == 0 ? 0 : mode == 1 ? s->pos : CFDataGetLength(s->data);
    if (mode < 0 || mode > 2 || base + pos < 0) return kInvalidArgument;
    s->pos = base + pos;
    if (now) *now = s->pos;
    return kResultOk;
}

static tresult stream_tell(void *self, int64_t *pos) {
    *pos = ((Stream *)self)->pos;
    return kResultOk;
}

static const struct IBStreamTable STREAM = {stream_query, stream_add_ref, stream_release, stream_read, stream_write, stream_seek, stream_tell};

IBStream *vst3_stream(NSData *content) {
    Stream *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->iface.v = &STREAM;
    s->refs = 1;
    s->data = (CFMutableDataRef)CFBridgingRetain(content ? [content mutableCopy] : [NSMutableData data]);
    return &s->iface;
}

NSData *vst3_stream_data(IBStream *s) { return [(__bridge NSData *)((Stream *)s)->data copy]; }

// Attribute lists and messages, which a plugin's two halves use to talk to each other

typedef struct {
    IAttributeList iface;
    _Atomic uint32_t refs;
    CFMutableDictionaryRef values;
} Attributes;

QUERY(attributes_query, IID_IAttributeList)

static uint32_t attributes_add_ref(void *self) { return atomic_fetch_add(&((Attributes *)self)->refs, 1) + 1; }

static uint32_t attributes_release(void *self) {
    Attributes *a = self;
    uint32_t left = atomic_fetch_sub(&a->refs, 1) - 1;
    if (left == 0) {
        CFRelease(a->values);
        free(a);
    }
    return left;
}

static tresult put(void *self, const char *key, id value) {
    if (!key) return kInvalidArgument;
    ((__bridge NSMutableDictionary *)((Attributes *)self)->values)[@(key)] = value;
    return kResultOk;
}

static id look_up(void *self, const char *key, Class kind) {
    id value = key ? ((__bridge NSDictionary *)((Attributes *)self)->values)[@(key)] : nil;
    return [value isKindOfClass:kind] ? value : nil;
}

static tresult set_int(void *self, const char *key, int64_t value) { return put(self, key, @(value)); }
static tresult set_float(void *self, const char *key, double value) { return put(self, key, @(value)); }

static tresult get_int(void *self, const char *key, int64_t *out) {
    NSNumber *n = look_up(self, key, NSNumber.class);
    if (n) *out = n.longLongValue;
    return n ? kResultOk : kResultFalse;
}

static tresult get_float(void *self, const char *key, double *out) {
    NSNumber *n = look_up(self, key, NSNumber.class);
    if (n) *out = n.doubleValue;
    return n ? kResultOk : kResultFalse;
}

static tresult set_binary(void *self, const char *key, const void *data, uint32_t bytes) {
    return put(self, key, [NSData dataWithBytes:data length:bytes]);
}

static tresult get_binary(void *self, const char *key, const void **out, uint32_t *bytes) {
    NSData *d = look_up(self, key, NSData.class);
    if (!d) return kResultFalse;
    *out = d.bytes; // stays valid while the list holds the value
    *bytes = (uint32_t)d.length;
    return kResultOk;
}

static tresult set_string(void *self, const char *key, const uint16_t *text) {
    uint32_t n = 0;
    while (text[n]) n++;
    return set_binary(self, key, text, (n + 1) * 2);
}

static tresult get_string(void *self, const char *key, uint16_t *out, uint32_t bytes) {
    NSData *d = look_up(self, key, NSData.class);
    if (!d || bytes < 2) return kResultFalse;
    size_t n = d.length < bytes ? d.length : bytes & ~1u;
    memcpy(out, d.bytes, n);
    out[n / 2 - 1] = 0;
    return kResultOk;
}

static const struct IAttributeListTable ATTRIBUTES = {attributes_query, attributes_add_ref, attributes_release, set_int, get_int, set_float,
                                                      get_float, set_string, get_string, set_binary, get_binary};

static Attributes *new_attributes(void) {
    Attributes *a = calloc(1, sizeof *a);
    if (!a) return NULL;
    a->iface.v = &ATTRIBUTES;
    a->refs = 1;
    a->values = (CFMutableDictionaryRef)CFBridgingRetain([NSMutableDictionary dictionary]);
    return a;
}

typedef struct {
    IMessage iface;
    _Atomic uint32_t refs;
    char *id;
    Attributes *attributes;
} Message;

QUERY(message_query, IID_IMessage)

static uint32_t message_add_ref(void *self) { return atomic_fetch_add(&((Message *)self)->refs, 1) + 1; }

static uint32_t message_release(void *self) {
    Message *m = self;
    uint32_t left = atomic_fetch_sub(&m->refs, 1) - 1;
    if (left == 0) {
        attributes_release(m->attributes);
        free(m->id);
        free(m);
    }
    return left;
}

static const char *message_get_id(void *self) { return ((Message *)self)->id; }

static void message_set_id(void *self, const char *id) {
    Message *m = self;
    char *fresh = id ? strdup(id) : NULL;
    free(m->id);
    m->id = fresh;
}

static void *message_attributes(void *self) { return ((Message *)self)->attributes; }

static const struct IMessageTable MESSAGE = {message_query, message_add_ref, message_release, message_get_id, message_set_id, message_attributes};

// The host itself

QUERY(host_query, IID_IHostApplication)

static tresult host_name(void *self, String128 out) {
    (void)self;
    memset(out, 0, sizeof(String128));
    [@"Blood DAW" getCharacters:out range:NSMakeRange(0, 9)];
    return kResultOk;
}

static tresult host_create(void *self, const TUID cid, const TUID iid, void **out) {
    (void)self;
    *out = NULL;
    if (vst3_same(cid, IID_IAttributeList) && vst3_same(iid, IID_IAttributeList)) {
        *out = new_attributes();
    } else if (vst3_same(cid, IID_IMessage) && vst3_same(iid, IID_IMessage)) {
        Message *m = calloc(1, sizeof *m);
        Attributes *a = m ? new_attributes() : NULL;
        if (!a) {
            free(m);
            return kResultFalse;
        }
        m->iface.v = &MESSAGE;
        m->refs = 1;
        m->attributes = a;
        *out = m;
    }
    return *out ? kResultOk : kResultFalse;
}

static const struct IHostApplicationTable HOST = {host_query, immortal, immortal, host_name, host_create};

IHostApplication *vst3_host(void) {
    static IHostApplication host = {&HOST};
    return &host;
}

// Parameter changes, used on the audio thread

QUERY(queue_query, IID_IParamValueQueue)
static uint32_t queue_id(void *self) { return ((ParamQueue *)self)->id; }
static int32_t queue_count(void *self) { return ((ParamQueue *)self)->points; }

static tresult queue_point(void *self, int32_t ix, int32_t *offset, double *value) {
    ParamQueue *q = self;
    if (ix < 0 || ix >= q->points) return kInvalidArgument;
    *offset = 0;
    *value = q->value;
    return kResultOk;
}

static tresult queue_add(void *self, int32_t offset, double value, int32_t *ix) {
    (void)offset;
    ParamQueue *q = self;
    q->points = 1;
    q->value = value;
    if (ix) *ix = 0;
    return kResultOk;
}

static const struct IParamValueQueueTable QUEUE = {queue_query, immortal, immortal, queue_id, queue_count, queue_point, queue_add};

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
        c->queues[at] = (ParamQueue){.iface = {&QUEUE}, .id = *id};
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

bool param_changes_put(ParamChanges *c, uint32_t id, double value) {
    ParamQueue *q = changes_add(c, &id, NULL);
    if (q) queue_add(q, 0, value, NULL);
    return q != NULL;
}

QUERY(events_query, IID_IEventList)
static int32_t events_count(void *self) { (void)self; return 0; }
static tresult events_get(void *self, int32_t ix, void *out) { (void)self, (void)ix, (void)out; return kResultFalse; }
static tresult events_add(void *self, void *event) { (void)self, (void)event; return kResultOk; }
static const struct IEventListTable EVENTS = {events_query, immortal, immortal, events_count, events_get, events_add};

IEventList *vst3_no_events(void) {
    static IEventList none = {&EVENTS};
    return &none;
}
