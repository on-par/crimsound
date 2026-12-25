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

#define SLOTS (DAW_INSTRUMENT_SLOT + 1)

static Slot slots[DAW_BUSES][SLOTS];
static Plugin *retired;
static NSArray<NSArray<NSString *> *> *catalog; // in DAW_PLUGIN_ID.. order

void plugin_log(const char *level, const char *op, OSStatus status, const char *id, NSString *detail) {
    daw_log(level, op, status, [NSString stringWithFormat:@"plugin=%s %@", id, detail].UTF8String);
}

// Audio thread. A bypassed plugin keeps running, so its tails and parameters stay current.
void plugins_run(uint32_t bus, const PluginTime *now, float *l, float *r, uint32_t n) {
    for (int s = 0; s < DAW_INSERTS; s++) {
        Slot *slot = &slots[bus][s];
        Plugin *p = atomic_load_explicit(&slot->live, memory_order_acquire);
        if (!p) continue;
        float out_l[CHUNK], out_r[CHUNK];
        OSStatus st = p->kind->render(p, now, (const float *const[2]){l, r}, (float *const[2]){out_l, out_r}, n);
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

void plugins_poll(void) {
    @autoreleasepool {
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
    if (p) retire(p);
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
            if (p) atomic_store_explicit(&at->live, p, memory_order_release);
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

int32_t daw_plugin_edit(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len) {
    @autoreleasepool {
        Slot *at = slot_at("plugin.edit", bus, slot);
        Plugin *p = at ? atomic_load(&at->live) : NULL;
        if (!p) return DAW_ERR_NO_PLUGIN;
        NSString *text = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
        return plugin_window_open(p, text ?: @"Plugin");
    }
}
