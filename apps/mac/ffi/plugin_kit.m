// What every hosted plugin has, whichever kind it is, and whoever hosts it: the app, or the checker in ../checker.
#include "plugins.h"
#include <CoreAudio/HostTime.h>
#include <stdlib.h>
#include <string.h>

@implementation PluginEntry
@end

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

static void ring_init(PluginRing *r) {
    for (uint32_t i = 0; i < EDIT_RING; i++) atomic_init(&r->cells[i].turn, i);
}

static bool ring_push(PluginRing *r, PluginEdit edit) {
    uint32_t at = atomic_load_explicit(&r->head, memory_order_relaxed);
    while (true) {
        int32_t ahead = (int32_t)(atomic_load_explicit(&r->cells[at % EDIT_RING].turn, memory_order_acquire) - at);
        if (ahead < 0) {
            atomic_fetch_add_explicit(&r->lost, 1, memory_order_relaxed);
            return false;
        }
        if (ahead > 0) at = atomic_load_explicit(&r->head, memory_order_relaxed);
        else if (atomic_compare_exchange_weak_explicit(&r->head, &at, at + 1, memory_order_relaxed, memory_order_relaxed)) break;
    }
    r->cells[at % EDIT_RING].edit = edit;
    atomic_store_explicit(&r->cells[at % EDIT_RING].turn, at + 1, memory_order_release);
    return true;
}

static bool ring_pop(PluginRing *r, PluginEdit *out) {
    uint32_t at = r->tail;
    if (atomic_load_explicit(&r->cells[at % EDIT_RING].turn, memory_order_acquire) != at + 1) return false;
    *out = r->cells[at % EDIT_RING].edit;
    atomic_store_explicit(&r->cells[at % EDIT_RING].turn, at + EDIT_RING, memory_order_release);
    r->tail = at + 1;
    return true;
}

void plugin_init(Plugin *p, const PluginKind *kind, const char *id, bool instrument) {
    p->kind = kind;
    strlcpy(p->id, id, sizeof p->id);
    p->instrument = instrument;
    p->level = 1;
    ring_init(&p->to_audio);
    ring_init(&p->to_main);
}

void plugin_free(Plugin *p) {
    if (p->known) CFRelease(p->known);
    free(p->params);
    free(p->by_id);
    free(p);
}

bool plugin_push_edit(Plugin *p, uint32_t id, double value) { return ring_push(&p->to_audio, (PluginEdit){id, DAW_EDIT_CHANGE, value}); }
bool plugin_next_report(Plugin *p, PluginEdit *out) { return ring_pop(&p->to_main, out); }
bool plugin_next_edit(Plugin *p, PluginEdit *out) { return ring_pop(&p->to_audio, out); }
void plugin_edited(Plugin *p, uint32_t param, uint32_t phase, double value) { ring_push(&p->to_main, (PluginEdit){param, phase, value}); }

uint64_t plugin_now_ms(void) { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000; }

void plugin_stir(Plugin *p, bool by_hand) {
    p->stirred = true;
    p->by_hand = p->by_hand || by_hand;
    p->stirred_ms = plugin_now_ms();
}

const Autos *plugin_lanes(const Plugin *p, const PluginTime *now) {
    const Autos *a = now->autos;
    return a && a->slots & 1u << atomic_load_explicit(&p->slot, memory_order_relaxed) && a->serial > p->born ? a : NULL;
}
