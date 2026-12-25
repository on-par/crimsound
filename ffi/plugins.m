// The plugin catalog and the insert slots after each bus's built-in rack.
//
// A slot publishes its plugin through one atomic pointer, so the audio thread never waits. A plugin
// that leaves its slot is destroyed only after the renderer has finished a block begun without it.
// Blood calls in from outside AppKit's autorelease pools, so entry points bring their own.
#include "plugins.h"
#include <math.h>
#include <string.h>

typedef struct {
    _Atomic(Plugin *) live; // written by the main thread only
    _Atomic bool bypass;
    int32_t status;
    uint32_t ticket;        // tells a late asynchronous instance that its slot has moved on
} Slot;

static Slot slots[DAW_BUSES][SLOTS];
static Plugin *retired;
static NSArray<NSArray<NSString *> *> *catalog; // in DAW_PLUGIN_ID.. order
static DawPluginEdit edited[256];                // moved in editors and not collected yet
static uint32_t edited_count;

void plugin_log(const char *level, const char *op, OSStatus status, const char *id, NSString *detail) {
    daw_log(level, op, status, [NSString stringWithFormat:@"plugin=%s %@", id, detail].UTF8String);
}

const PluginParam *plugin_param(const Plugin *p, uint32_t id) {
    uint32_t lo = 0, hi = p->param_count;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        const PluginParam *at = &p->params[p->by_id[mid]];
        if (at->id == id) return at;
        if (at->id < id) lo = mid + 1;
        else hi = mid;
    }
    return NULL;
}

bool plugin_reserve_params(Plugin *p, uint32_t count) {
    if (count > MAX_PARAMS) {
        plugin_log("warn", "plugin.params", (OSStatus)count, p->id, @"only its first 4096 parameters can be automated");
        count = MAX_PARAMS;
    }
    if (count == 0) return true;
    p->params = calloc(count, sizeof *p->params);
    p->by_id = calloc(count, sizeof *p->by_id);
    if (p->params && p->by_id) return true;
    plugin_log("warn", "plugin.params", DAW_ERR_NO_MEMORY, p->id, @"its parameters cannot be automated");
    return false;
}

static void sort_params(Plugin *p) {
    for (uint32_t i = 0; i < p->param_count; i++) p->by_id[i] = (uint16_t)i;
    if (p->param_count < 2) return;
    const PluginParam *params = p->params;
    qsort_b(p->by_id, p->param_count, sizeof *p->by_id, ^int(const void *a, const void *b) {
        uint32_t x = params[*(const uint16_t *)a].id, y = params[*(const uint16_t *)b].id;
        return x < y ? -1 : x > y;
    });
}

void plugin_free(Plugin *p) {
    free(p->params);
    free(p->by_id);
    free(p);
}

bool plugin_push_edit(Plugin *p, uint32_t id, double value) {
    if (!NSThread.isMainThread) { // the ring has room for one writer only
        plugin_log("warn", "plugin.edit", DAW_ERR_BUSY, p->id, @"parameter edited off the main thread was ignored");
        return false;
    }
    uint32_t head = atomic_load_explicit(&p->ring_head, memory_order_relaxed);
    if (head - atomic_load_explicit(&p->ring_tail, memory_order_acquire) == EDIT_RING) {
        plugin_log("warn", "plugin.edit", DAW_ERR_LIMIT, p->id, @"parameter edits arrive faster than they are rendered");
        return false;
    }
    p->ring[head % EDIT_RING] = (PluginEdit){id, value};
    atomic_store_explicit(&p->ring_head, head + 1, memory_order_release);
    return true;
}

bool plugin_next_edit(Plugin *p, PluginEdit *out) {
    uint32_t tail = atomic_load_explicit(&p->ring_tail, memory_order_relaxed);
    if (tail == atomic_load_explicit(&p->ring_head, memory_order_acquire)) return false;
    *out = p->ring[tail % EDIT_RING];
    atomic_store_explicit(&p->ring_tail, tail + 1, memory_order_release);
    return true;
}

void plugin_edited(Plugin *p, uint32_t param, uint32_t phase, double value) {
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < SLOTS; s++) {
            if (atomic_load(&slots[b][s].live) != p) continue; // `p` itself may be gone already
            DawPluginEdit e = {b, s, param, phase, (float)value};
            DawPluginEdit *last = edited_count ? &edited[edited_count - 1] : NULL;
            bool again = last && phase == DAW_EDIT_CHANGE && last->phase == phase && last->bus == b && last->slot == s && last->param == param;
            if (again) *last = e;
            else if (edited_count < sizeof edited / sizeof *edited) edited[edited_count++] = e;
            else daw_log("warn", "plugin.edited", DAW_ERR_LIMIT, "too many editor changes at once: one was not recorded");
            return;
        }
}

// Audio thread. A bypassed plugin keeps running, so its tails and parameters stay current.
void plugins_run(uint32_t bus, const Clock *c, uint32_t lag, double tempo, const Autos *autos, float *l, float *r, uint32_t n) {
    const Plan *plan = plan_now();
    for (int s = 0; s < DAW_INSERTS; s++) {
        Slot *slot = &slots[bus][s];
        Plugin *p = atomic_load_explicit(&slot->live, memory_order_acquire);
        if (!p) continue;
        PluginTime now = time_behind(c, lag, tempo, autos);
        float out_l[CHUNK], out_r[CHUNK];
        OSStatus st = p->kind->render(p, &now, (const float *const[2]){l, r}, (float *const[2]){out_l, out_r}, n);
        // The dry signal waits as long as the plugin takes, so the two never comb, whatever is heard.
        line_run(&dry_lines[bus][s], plan->slots[bus][s], l, r, n);
        lag += plan->slots[bus][s];
        if (st == noErr) {
            float sum = 0;
            for (uint32_t i = 0; i < n; i++) sum += out_l[i] + out_r[i];
            if (!isfinite(sum)) st = DAW_ERR_NOT_FINITE;
        }
        if (st != noErr) { // the dry signal passes, and the plugin fades in again once it recovers
            atomic_store_explicit(&p->fault, st, memory_order_relaxed);
            p->wet = 0;
            continue;
        }
        float target = atomic_load_explicit(&slot->bypass, memory_order_relaxed) ? 0 : 1;
        float from = p->wet, step = (target - from) / (float)n;
        p->wet = target;
        for (uint32_t i = 0; i < n; i++) {
            float wet = from + step * (float)(i + 1);
            l[i] += (out_l[i] - l[i]) * wet;
            r[i] += (out_r[i] - r[i]) * wet;
        }
    }
}

// Audio thread.
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n) {
    static const float silence[CHUNK];
    Plugin *p = atomic_load_explicit(&slots[track][DAW_INSTRUMENT_SLOT].live, memory_order_acquire);
    if (!p) return;
    float out_l[CHUNK], out_r[CHUNK];
    OSStatus refused = noErr;
    for (uint32_t i = 0; i < count; i++) {
        OSStatus st = p->kind->midi(p, &events[i]);
        if (st != noErr) refused = st;
    }
    OSStatus st = p->kind->render(p, now, (const float *const[2]){silence, silence}, (float *const[2]){out_l, out_r}, n);
    if (st == noErr) {
        float sum = 0;
        for (uint32_t i = 0; i < n; i++) sum += out_l[i] + out_r[i];
        if (!isfinite(sum)) st = DAW_ERR_NOT_FINITE;
    }
    if (st != noErr || refused != noErr) atomic_store_explicit(&p->fault, st != noErr ? st : refused, memory_order_relaxed);
    if (st != noErr) return;
    for (uint32_t i = 0; i < n; i++) {
        l[i] += out_l[i];
        r[i] += out_r[i];
    }
}

static void retire(Plugin *p) {
    plugin_window_close(p);
    p->retired_at = engine_epoch();
    p->next_retired = retired;
    retired = p;
}

static void destroy(Plugin *p) {
    plugin_log("info", "plugin.destroy", 0, p->id, @"");
    p->kind->destroy(p);
}

// Moves the controls in a track's plugin editors along with its automation.
static void show_automation(uint32_t track) {
    const Autos *a = autos_of(track);
    if (!a || !a->slots) return;
    for (uint32_t i = 0; i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_PLUGIN || lane->slot >= SLOTS) continue;
        Plugin *p = atomic_load(&slots[track][lane->slot].live);
        const PluginParam *param = p && plugin_window_showing(p) ? plugin_param(p, lane->param) : NULL;
        if (param) p->kind->show(p, param, lane_height(a, lane, engine_position(), false));
    }
}

uint32_t plugins_latency(uint32_t bus, uint32_t slot) {
    Plugin *p = atomic_load(&slots[bus][slot].live);
    return p ? p->latency : 0;
}

static void ask_latency(Plugin *p) {
    atomic_store(&p->latency_changed, false);
    uint32_t was = p->latency;
    p->latency = p->kind->latency(p);
    if (p->latency != was) plugin_log("info", "plugin.latency", (OSStatus)p->latency, p->id, @"frames");
}

// Asks again wherever a plugin has said that its latency changed.
static void renew_latencies(void) {
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < SLOTS; s++) {
            Slot *slot = &slots[b][s];
            Plugin *p = atomic_load(&slot->live);
            if (!p || !atomic_load(&p->latency_changed)) continue;
            if (p->kind->rests) { // out of its slot for the moment, which is a short dropout
                atomic_store(&slot->live, NULL);
                if (engine_wait_quiescent()) p->kind->reset(p, false);
                atomic_store(&slot->live, p);
            }
            ask_latency(p);
        }
    plan_update();
}

void plugins_reset(bool offline) {
    @autoreleasepool {
        for (uint32_t b = 0; b < DAW_BUSES; b++)
            for (uint32_t s = 0; s < SLOTS; s++) {
                Plugin *p = atomic_load(&slots[b][s].live);
                if (!p) continue;
                p->kind->reset(p, offline);
                ask_latency(p); // it may differ between the two
            }
        plan_update();
    }
}

double plugins_tail(void) {
    @autoreleasepool {
        double longest = 0;
        for (uint32_t b = 0; b < DAW_BUSES; b++)
            for (uint32_t s = 0; s < SLOTS; s++) {
                Plugin *p = atomic_load(&slots[b][s].live);
                if (p) longest = fmax(longest, p->kind->tail(p));
            }
        return longest;
    }
}

void plugins_poll(void) {
    @autoreleasepool {
        if (!engine_detached()) renew_latencies();
        uint64_t epoch = engine_epoch();
        for (Plugin **at = &retired; *at;) {
            Plugin *p = *at;
            if (epoch < p->retired_at + 2) {
                at = &p->next_retired;
                continue;
            }
            *at = p->next_retired;
            destroy(p);
        }
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) show_automation(t);
        for (int b = 0; b < DAW_BUSES; b++) {
            for (int s = 0; s < SLOTS; s++) {
                Plugin *p = atomic_load(&slots[b][s].live);
                if (!p) continue;
                OSStatus fault = atomic_exchange(&p->fault, noErr);
                if (fault != noErr && !p->fault_logged)
                    plugin_log("warn", "plugin.render", fault, p->id, [NSString stringWithFormat:s == DAW_INSTRUMENT_SLOT ? @"track=%d instrument (slot %d) refused events or audio" : @"bus=%d slot=%d is passed dry", b, s]);
                p->fault_logged = fault != noErr;
            }
        }
    }
}

void plugins_free(void) {
    @autoreleasepool {
        for (int b = 0; b < DAW_BUSES; b++)
            for (int s = 0; s < SLOTS; s++) {
                slots[b][s].ticket++;
                Plugin *p = atomic_exchange(&slots[b][s].live, NULL);
                if (p) retire(p);
            }
        while (retired) {
            Plugin *p = retired;
            retired = p->next_retired;
            destroy(p);
        }
        vst3_unload();
    }
}

static Slot *slot_at(const char *op, uint32_t bus, uint32_t slot) {
    if (bus < DAW_BUSES && (slot < DAW_INSERTS || (slot == DAW_INSTRUMENT_SLOT && bus < DAW_MAX_TRACKS))) return &slots[bus][slot];
    daw_log("warn", op, DAW_ERR_LIMIT, "no such insert slot");
    return NULL;
}

uint32_t daw_plugin_scan(void) {
    @autoreleasepool {
        NSMutableArray<NSArray<NSString *> *> *found = [NSMutableArray array];
        PluginFound add = ^(PluginEntry e) { [found addObject:@[e.id, e.name, e.maker, e.kind]]; };
        uint32_t units = au_scan(add);
        NSUInteger instruments = 0;
        for (NSArray<NSString *> *e in found)
            if ([e[DAW_PLUGIN_ID] hasPrefix:@INSTRUMENT_ID]) {
                instruments++;
                daw_log("info", "plugins.instrument", 0, [NSString stringWithFormat:@"%@: %@", e[DAW_PLUGIN_MAKER], e[DAW_PLUGIN_NAME]].UTF8String);
            }
        NSUInteger au_effects = found.count - instruments;
        uint32_t bundles = vst3_scan(add);
        [found sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
            NSComparisonResult by_maker = [a[DAW_PLUGIN_MAKER] localizedCaseInsensitiveCompare:b[DAW_PLUGIN_MAKER]];
            return by_maker != NSOrderedSame ? by_maker : [a[DAW_PLUGIN_NAME] localizedCaseInsensitiveCompare:b[DAW_PLUGIN_NAME]];
        }];
        catalog = found;
        daw_log("info", "plugins.scan", 0, [NSString stringWithFormat:@"au=%u au_effects=%lu aumu_instruments=%lu vst3_bundles=%u vst3_effects=%lu", units,
                                            au_effects, instruments, bundles, found.count - au_effects - instruments].UTF8String);
        return (uint32_t)found.count;
    }
}

// Copies `bytes` if they fit and returns their length, so a caller can ask again with more room.
static int64_t give(NSData *bytes, uint8_t *out, size_t cap) {
    if (bytes.length && bytes.length <= cap) memcpy(out, bytes.bytes, bytes.length);
    return (int64_t)bytes.length;
}

int64_t daw_plugin_text(uint32_t ix, uint32_t field, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (ix >= catalog.count || field > DAW_PLUGIN_KIND) return 0;
        return give([catalog[ix][field] dataUsingEncoding:NSUTF8StringEncoding], out, cap);
    }
}

void daw_plugin_remove(uint32_t bus, uint32_t slot) {
    Slot *at = slot_at("plugin.remove", bus, slot);
    if (!at) return;
    at->ticket++;
    at->status = 0;
    atomic_store(&at->bypass, false);
    Plugin *p = atomic_exchange(&at->live, NULL);
    if (!p) return;
    retire(p);
    plan_update();
}

void daw_plugin_move(const uint32_t *from, size_t count) {
    @autoreleasepool {
        static Slot was[DAW_MAX_TRACKS][SLOTS]; // main thread only
        uint32_t to[DAW_MAX_TRACKS];
        memset(to, 0xff, sizeof to);
        for (uint32_t t = 0; t < count && t < DAW_MAX_TRACKS; t++)
            if (from[t] < DAW_MAX_TRACKS && to[from[t]] == UINT32_MAX) to[from[t]] = t;
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++)
            for (uint32_t s = 0; s < SLOTS; s++) {
                Slot *at = &slots[t][s];
                atomic_store(&was[t][s].bypass, atomic_load(&at->bypass));
                was[t][s].status = at->status == DAW_PLUGIN_LOADING ? 0 : at->status;
                atomic_store(&was[t][s].live, atomic_exchange(&at->live, NULL));
                atomic_store(&at->bypass, false);
                at->status = 0;
                at->ticket++;
            }
        // No block may play a plugin in its old place and in its new one.
        engine_wait_quiescent();
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++)
            for (uint32_t s = 0; s < SLOTS; s++) {
                Plugin *p = atomic_load(&was[t][s].live);
                if (to[t] == UINT32_MAX) {
                    if (p) retire(p);
                    continue;
                }
                Slot *at = &slots[to[t]][s];
                at->status = was[t][s].status;
                atomic_store(&at->bypass, atomic_load(&was[t][s].bypass));
                atomic_store_explicit(&at->live, p, memory_order_release);
            }
        uint32_t kept = 0;
        for (uint32_t i = 0; i < edited_count; i++) {
            DawPluginEdit e = edited[i];
            if (e.bus < DAW_MAX_TRACKS) e.bus = to[e.bus];
            if (e.bus != UINT32_MAX) edited[kept++] = e;
        }
        edited_count = kept;
        plan_update();
        daw_log("info", "plugin.move", 0, "tracks were put in a new order");
    }
}

static NSDictionary *decode_state(const uint8_t *text, size_t len) {
    NSData *plist = [[NSData alloc] initWithBase64EncodedData:[NSData dataWithBytes:text length:len] options:0];
    id state = plist ? [NSPropertyListSerialization propertyListWithData:plist options:0 format:NULL error:NULL] : nil;
    return [state isKindOfClass:NSDictionary.class] ? state : nil;
}

int32_t daw_plugin_insert(uint32_t bus, uint32_t slot, const uint8_t *id, size_t id_len, const uint8_t *state, size_t state_len) {
    @autoreleasepool {
        Slot *at = slot_at("plugin.insert", bus, slot);
        if (!at) return DAW_ERR_LIMIT;
        daw_plugin_remove(bus, slot);
        char name[sizeof ((Plugin *)0)->id] = {0};
        if (id_len == 0 || id_len >= sizeof name) {
            daw_log("warn", "plugin.insert", DAW_ERR_LIMIT, "unusable plugin id");
            return at->status = DAW_ERR_LIMIT;
        }
        memcpy(name, id, id_len);
        if ((slot == DAW_INSTRUMENT_SLOT) != (strncmp(name, INSTRUMENT_ID, strlen(INSTRUMENT_ID)) == 0)) {
            plugin_log("warn", "plugin.insert", DAW_ERR_NO_PLUGIN, name, @"instruments go in the instrument slot, effects in the others");
            return at->status = DAW_ERR_NO_PLUGIN;
        }
        NSDictionary *saved = state_len ? decode_state(state, state_len) : nil;
        if (state_len && !saved) {
            plugin_log("warn", "plugin.state", DAW_ERR_STATE, name, @"saved state is not a base64 property list");
            return at->status = DAW_ERR_STATE;
        }
        NSString *id_text = @(name);
        uint32_t ticket = at->ticket;
        at->status = DAW_PLUGIN_LOADING;
        PluginCreated created = ^(Plugin *p, OSStatus st) {
            const char *who = id_text.UTF8String;
            if (p) strlcpy(p->id, who, sizeof p->id);
            if (at->ticket != ticket) {
                plugin_log("info", "plugin.insert", st, who, @"arrived after its slot was changed");
                if (p) destroy(p);
                return;
            }
            // A plugin that refuses its state is not used: saving would then overwrite that state.
            if (p && saved && (st = p->kind->restore(p, saved)) != noErr) {
                plugin_log("warn", "plugin.state", st, who, @"the plugin refused its saved state");
                destroy(p);
                p = NULL;
            }
            at->status = st;
            if (p) {
                p->slot = slot;
                sort_params(p);
                ask_latency(p);
                atomic_store_explicit(&at->live, p, memory_order_release);
                plan_update();
            }
            plugin_log(p ? "info" : "warn", "plugin.insert", st, who, [NSString stringWithFormat:@"bus=%u slot=%u %s", bus, slot, p ? "live" : "unavailable"]);
        };
        if (strncmp(name, "au:", 3) == 0) au_create(name, created);
        else if (strncmp(name, "vst3:", 5) == 0) vst3_create(name, created);
        else created(NULL, DAW_ERR_NO_PLUGIN);
        return at->status;
    }
}

int32_t daw_plugin_status(uint32_t bus, uint32_t slot) {
    Slot *at = slot_at("plugin.status", bus, slot);
    return at ? at->status : DAW_ERR_LIMIT;
}

void daw_plugin_set_bypass(uint32_t bus, uint32_t slot, uint32_t on) {
    Slot *at = slot_at("plugin.bypass", bus, slot);
    if (at) atomic_store(&at->bypass, on != 0);
}

int64_t daw_plugin_state(uint32_t bus, uint32_t slot, uint8_t *out, size_t cap) {
    @autoreleasepool {
        Slot *at = slot_at("plugin.state", bus, slot);
        Plugin *p = at ? atomic_load(&at->live) : NULL;
        if (!p) return DAW_ERR_NO_PLUGIN;
        OSStatus st = noErr;
        NSError *error = nil;
        NSDictionary *state = p->kind->save(p, &st);
        NSData *plist = state ? [NSPropertyListSerialization dataWithPropertyList:state format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error] : nil;
        if (plist) return give([plist base64EncodedDataWithOptions:0], out, cap);
        if (st == noErr) st = DAW_ERR_STATE;
        plugin_log("warn", "plugin.state", st, p->id, error ? error.localizedDescription : @"the plugin gave no state");
        return st < 0 ? st : DAW_ERR_STATE;
    }
}

static Plugin *live_at(const char *op, uint32_t bus, uint32_t slot) {
    Slot *at = slot_at(op, bus, slot);
    return at ? atomic_load(&at->live) : NULL;
}

uint32_t daw_plugin_param_count(uint32_t bus, uint32_t slot) {
    Plugin *p = live_at("plugin.params", bus, slot);
    return p ? p->param_count : 0;
}

int64_t daw_plugin_param_text(uint32_t bus, uint32_t slot, uint32_t ix, uint32_t *id, uint8_t *out, size_t cap) {
    Plugin *p = live_at("plugin.param", bus, slot);
    if (!p || ix >= p->param_count) return 0;
    *id = p->params[ix].id;
    size_t len = strlen(p->params[ix].name);
    if (len <= cap) memcpy(out, p->params[ix].name, len);
    return (int64_t)len;
}

float daw_plugin_param_get(uint32_t bus, uint32_t slot, uint32_t id) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.param_get", bus, slot);
        const PluginParam *param = p ? plugin_param(p, id) : NULL;
        return param ? (float)p->kind->get(p, param) : 0;
    }
}

void daw_plugin_param_set(uint32_t bus, uint32_t slot, uint32_t id, float value) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.param_set", bus, slot);
        const PluginParam *param = p ? plugin_param(p, id) : NULL;
        if (!param) return; // the plugin is still loading or gone, and its slot says so
        if (plugin_push_edit(p, id, value)) p->kind->show(p, param, value);
    }
}

uint64_t daw_plugin_take_edits(DawPluginEdit *out, size_t cap) {
    uint64_t n = edited_count < cap ? edited_count : cap;
    if (n == 0) return 0;
    memcpy(out, edited, n * sizeof *out);
    edited_count -= (uint32_t)n;
    memmove(edited, edited + n, edited_count * sizeof *edited);
    return n;
}

int32_t daw_plugin_edit(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len) {
    @autoreleasepool {
        Slot *at = slot_at("plugin.edit", bus, slot);
        Plugin *p = at ? atomic_load(&at->live) : NULL;
        if (!p) return DAW_ERR_NO_PLUGIN;
        NSString *text = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
        return plugin_window_open(p, text ?: @"Plugin");
    }
}
