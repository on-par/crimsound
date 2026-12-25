// The plugin catalog and the insert slots after each bus's built-in rack.
//
// A slot publishes its plugin through one atomic pointer, so the audio thread never waits. A plugin
// that leaves its slot is destroyed only after the renderer has finished a block begun without it.
// Blood calls in from outside AppKit's autorelease pools, so entry points bring their own.
#include "plugins.h"
#include "vst3_host.h"
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <string.h>
#include <unistd.h>

typedef struct {
    _Atomic(Plugin *) live; // written by the main thread, or by the audio thread while it waits for a move
    _Atomic bool bypass;
    int32_t status;
    uint32_t ticket;        // tells a late asynchronous instance that its slot has moved on
} Slot;

#define SETTLES_MS 250 // in which what a plugin reports is its answer to what we did
#define QUIET_MS 400   // after which a gesture in an editor is over

static Slot slots[DAW_BUSES][SLOTS];
static Plugin *retired;
static NSArray<NSArray<NSString *> *> *catalog; // in DAW_PLUGIN_ID.. order
static DawPluginEdit edited[1024];               // moved in editors and not collected yet
static uint32_t edited_count;
static NSMutableArray<dispatch_block_t> *arrivals; // plugins that were ready in the middle of a bounce

// Where the plugins of a move come from: what is now in `from[i]` goes to `to[i]`. The main thread
// writes it, asks, and waits; the audio thread fades them out over a chunk, then moves them.
enum { MOVE_NONE, MOVE_ASKED, MOVE_FADING, MOVE_UNDER_WAY, MOVE_DONE };
static struct {
    _Atomic uint32_t state;
    uint32_t count;
    struct { uint32_t bus, slot; } from[SLOTS], to[SLOTS];
} move;

// Audio thread only.
static struct { uint64_t from, to; bool on; } cycle;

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

// Collects what plugins reported, for daw_plugin_take_edits.
static void hear(Plugin *p, uint32_t bus, uint32_t slot, uint64_t now) {
    bool deaf = now < p->deaf_until_ms;
    if (atomic_exchange(&p->changed, false) && !deaf) plugin_stir(p, false);
    uint32_t dropped = 0;
    PluginEdit e;
    for (uint32_t i = 0; i < EDIT_RING && ring_pop(&p->to_main, &e); i++) {
        if (deaf) continue;
        plugin_stir(p, true);
        const PluginParam *param = plugin_param(p, e.id);
        if (!param) continue;
        if (e.phase != DAW_EDIT_CHANGE) e.value = p->kind->get(p, param);
        // Some report a hair more than the range has, and that would not be a valid breakpoint.
        e.value = isfinite(e.value) ? fmin(fmax(e.value, 0), 1) : 0;
        DawPluginEdit fresh = {bus, slot, e.id, e.phase, (float)e.value};
        DawPluginEdit *last = edited_count ? &edited[edited_count - 1] : NULL;
        bool again = last && e.phase == DAW_EDIT_CHANGE && last->phase == e.phase && last->bus == bus && last->slot == slot && last->param == e.id;
        if (again) *last = fresh;
        else if (edited_count < sizeof edited / sizeof *edited) edited[edited_count++] = fresh;
        else dropped++;
    }
    uint32_t lost = dropped + atomic_exchange(&p->to_main.lost, 0) + atomic_exchange(&p->to_audio.lost, 0);
    if (lost) plugin_log("warn", "plugin.edit", (OSStatus)lost, p->id, @"this many parameter edits arrived faster than they could be handled and were lost");
}

// A click or a key in an editor may have loaded a preset, which not every plugin reports.
static void watch_editors(void) {
    static uint32_t seen;
    uint32_t now = CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventLeftMouseUp)
                 + CGEventSourceCounterForEventType(kCGEventSourceStateCombinedSessionState, kCGEventKeyDown);
    if (now == seen) return;
    seen = now;
    Plugin *p = plugin_window_key();
    if (!p) return;
    // Where automation moves the plugin its state is another one all the time.
    for (uint32_t t = 0; t < DAW_BUSES; t++)
        for (uint32_t s = 0; s < SLOTS; s++)
            if (atomic_load(&slots[t][s].live) == p && autos_of(t) && autos_of(t)->slots & 1u << s) return;
    plugin_stir(p, true);
}

static bool finite(const float *l, const float *r, uint32_t n) {
    float sum = 0;
    for (uint32_t i = 0; i < n; i++) sum += l[i] + r[i];
    return isfinite(sum);
}

static void take_part(bool on) {
    for (uint32_t i = 0; i < move.count; i++) {
        Plugin *p = atomic_load_explicit(&slots[move.from[i].bus][move.from[i].slot].live, memory_order_acquire);
        if (p) p->parting = on;
    }
}

static void carry_out_move(void) {
    Plugin *moved[SLOTS];
    bool bypass[SLOTS];
    for (uint32_t i = 0; i < move.count; i++) {
        Slot *from = &slots[move.from[i].bus][move.from[i].slot];
        moved[i] = atomic_load_explicit(&from->live, memory_order_acquire);
        bypass[i] = atomic_load(&from->bypass);
    }
    for (uint32_t i = 0; i < move.count; i++) {
        Slot *to = &slots[move.to[i].bus][move.to[i].slot];
        if (moved[i]) {
            atomic_store(&moved[i]->slot, move.to[i].slot);
            moved[i]->displaced = true;
        }
        atomic_store(&to->bypass, bypass[i]);
        atomic_store_explicit(&to->live, moved[i], memory_order_release);
    }
}

void plugins_begin_chunk(void) {
    cycle.on = engine_cycle(&cycle.from, &cycle.to);
    uint32_t state = atomic_load_explicit(&move.state, memory_order_acquire);
    if (state == MOVE_ASKED) {
        if (atomic_compare_exchange_strong(&move.state, &state, MOVE_FADING)) take_part(true);
    } else if (state == MOVE_FADING && atomic_compare_exchange_strong(&move.state, &state, MOVE_UNDER_WAY)) {
        take_part(false);
        carry_out_move();
        atomic_store_explicit(&move.state, MOVE_DONE, memory_order_release);
    }
}

// Audio thread. A bypassed plugin keeps running, so its tails and parameters stay current.
void plugins_run(uint32_t bus, const Clock *c, uint32_t lag, double tempo, const Autos *autos, float *l, float *r, uint32_t n) {
    const Plan *plan = plan_now();
    for (int s = 0; s < DAW_INSERTS; s++) {
        Slot *slot = &slots[bus][s];
        Plugin *p = atomic_load_explicit(&slot->live, memory_order_acquire);
        if (!p || atomic_load(&p->gate) == GATE_SHUT) {
            if (p) p->wet = 0;
            // Goes on all the same, or it would keep what was heard long ago for the next plugin here.
            line_run(&dry_lines[bus][s], plan->slots[bus][s], l, r, n);
            lag += plan->slots[bus][s];
            continue;
        }
        PluginTime now = time_behind(c, lag, tempo, autos);
        float out_l[CHUNK], out_r[CHUNK];
        OSStatus st = p->kind->render(p, &now, (const float *const[2]){l, r}, (float *const[2]){out_l, out_r}, n);
        // The dry signal waits as long as the plugin takes, so the two never comb, whatever is heard.
        line_run(&dry_lines[bus][s], plan->slots[bus][s], l, r, n);
        lag += plan->slots[bus][s];
        if (st == noErr && !finite(out_l, out_r, n)) st = DAW_ERR_NOT_FINITE;
        if (st != noErr) { // the dry signal passes, and the plugin fades in again once it recovers
            atomic_store_explicit(&p->fault, st, memory_order_relaxed);
            p->wet = 0;
            continue;
        }
        float target = atomic_load_explicit(&slot->bypass, memory_order_relaxed) || p->parting ? 0 : 1;
        float from = p->wet, step = (target - from) / (float)n;
        p->wet = target;
        for (uint32_t i = 0; i < n; i++) {
            float wet = from + step * (float)(i + 1);
            l[i] += (out_l[i] - l[i]) * wet;
            r[i] += (out_r[i] - r[i]) * wet;
        }
    }
}

const void *plugins_instrument(uint32_t track) { return atomic_load_explicit(&slots[track][DAW_INSTRUMENT_SLOT].live, memory_order_acquire); }

// Instruments

#define HUSH_FRAMES 480 // over which an instrument fades out after a stop
#define CC_ALL_SOUND_OFF 120

static OSStatus sound_off(Plugin *p) {
    OSStatus refused = noErr;
    for (uint8_t ch = 0; ch < 16; ch++) {
        if (!(p->channels & 1u << ch)) continue;
        OSStatus st = p->kind->midi(p, &(DawMidi){.status = 0xb0 | ch, .a = CC_ALL_SOUND_OFF});
        if (st != noErr) refused = st;
    }
    return refused;
}

static bool is_start(const DawMidi *e) { return (e->status & 0xf0) == 0x90 && e->b > 0; }

static OSStatus play_event(Plugin *p, const DawMidi *e) {
    uint8_t ch = e->status & 0xf, kind = e->status & 0xf0;
    p->channels |= 1u << ch;
    if (kind == 0x90 || kind == 0x80) {
        uint32_t bit = 1u << (e->a & 31), *word = &p->down[ch][(e->a & 127) / 32];
        *word = is_start(e) ? *word | bit : *word & ~bit;
    }
    return p->kind->midi(p, e);
}

static bool any_down(const Plugin *p) {
    for (int c = 0; c < 16; c++)
        for (int w = 0; w < 4; w++)
            if (p->down[c][w]) return true;
    return false;
}

// Ends what an instrument was playing on the track it came from, which will not do so any more.
static OSStatus let_go(Plugin *p) {
    OSStatus refused = sound_off(p);
    for (uint8_t ch = 0; ch < 16; ch++)
        for (uint8_t key = 0; key < 128; key++) {
            if (!(p->down[ch][key / 32] & 1u << (key & 31))) continue;
            OSStatus st = p->kind->midi(p, &(DawMidi){.status = 0x80 | ch, .a = key});
            if (st != noErr) refused = st;
        }
    memset(p->down, 0, sizeof p->down);
    p->displaced = false;
    return refused;
}

// While an instrument is being silenced its events wait. Of too many, the ends of notes win.
static void keep_late(Plugin *p, const DawMidi *events, uint32_t count) {
    for (uint32_t i = 0; i < count; i++) {
        if (p->late_count >= LATE_EVENTS - (is_start(&events[i]) ? LATE_EVENTS / 2 : 0)) {
            atomic_store_explicit(&p->fault, DAW_ERR_LIMIT, memory_order_relaxed);
            continue;
        }
        p->late[p->late_count] = events[i];
        p->late[p->late_count++].offset = 0;
    }
}

// Audio thread. When playback stops, the sequenced notes have just been let go. What they leave ringing
// fades out, and then the main thread silences the plugin, which only it may do. A key that is still
// held by hand, or a new note, prevents that. After a jump the plugin is told to cut what sounds, since
// the notes at the new place cannot wait for the main thread; a loop's repeats ring over.
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n) {
    static const float silence[CHUNK];
    Plugin *p = atomic_load_explicit(&slots[track][DAW_INSTRUMENT_SLOT].live, memory_order_acquire);
    if (!p) return;
    bool wraps = cycle.on && p->next_pos == cycle.to && now->pos == cycle.from;
    bool stops = p->rolled && !now->rolling, jumps = p->rolled && now->rolling && now->pos != p->next_pos && !wraps;
    p->rolled = now->rolling;
    p->next_pos = now->pos + n;

    bool starts = false;
    for (uint32_t i = 0; i < p->late_count; i++) starts = starts || is_start(&p->late[i]);
    for (uint32_t i = 0; i < count; i++) starts = starts || is_start(&events[i]);
    uint32_t gate = atomic_load(&p->gate);
    if (gate == GATE_ASKED && starts) atomic_compare_exchange_strong(&p->gate, &gate, GATE_OPEN); // on failure it has just been shut
    if (gate == GATE_SHUT) {
        keep_late(p, events, count);
        return;
    }
    OSStatus refused = noErr;
    if (p->displaced) refused = let_go(p);
    if ((jumps && !now->offline) || (starts && (p->hushing || gate == GATE_ASKED))) refused = sound_off(p);
    if (starts) p->hushing = false;
    if (p->muted && (starts || gate == GATE_OPEN)) {
        p->muted = false;
        p->level = 1;
    }
    for (uint32_t i = 0; i < p->late_count + count; i++) {
        OSStatus st = play_event(p, i < p->late_count ? &p->late[i] : &events[i - p->late_count]);
        if (st != noErr) refused = st;
    }
    p->late_count = 0;
    if (stops && !now->offline && !any_down(p)) p->hushing = true;

    float out_l[CHUNK], out_r[CHUNK];
    OSStatus st = p->kind->render(p, now, (const float *const[2]){silence, silence}, (float *const[2]){out_l, out_r}, n);
    if (st == noErr && !finite(out_l, out_r, n)) st = DAW_ERR_NOT_FINITE;
    if (st != noErr || refused != noErr) atomic_store_explicit(&p->fault, st != noErr ? st : refused, memory_order_relaxed);
    if (st != noErr) return;
    float target = p->hushing || p->muted || p->parting ? 0 : 1, most = p->parting ? 1.0f / (float)n : 1.0f / HUSH_FRAMES;
    for (uint32_t i = 0; i < n; i++) {
        p->level = fmaxf(target, p->level - most) * (target == 0) + fminf(target, p->level + most) * (target != 0);
        l[i] += out_l[i] * p->level;
        r[i] += out_r[i] * p->level;
    }
    if (p->hushing && p->level == 0) {
        p->hushing = false;
        p->muted = true;
        atomic_store(&p->gate, GATE_ASKED);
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

// Moves the controls in a bus's plugin editors along with its automation.
static void show_automation(uint32_t bus) {
    const Autos *a = autos_of(bus);
    if (!a || !a->slots) return;
    for (uint32_t i = 0; i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_PLUGIN || lane->slot >= SLOTS) continue;
        Plugin *p = atomic_load(&slots[bus][lane->slot].live);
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

// Lets the main thread work on plugins that nothing renders meanwhile. Effects pass sound on dry, and
// instruments get their events late. False if the renderer is stuck.
static bool shut(Plugin *const *all, uint32_t count) {
    for (uint32_t i = 0; i < count; i++) atomic_store(&all[i]->gate, GATE_SHUT);
    return count == 0 || engine_wait_quiescent();
}

static void open_gates(Plugin *const *all, uint32_t count) {
    for (uint32_t i = 0; i < count; i++) atomic_store(&all[i]->gate, GATE_OPEN);
}

// Finishes a stop for the instruments that have faded out.
static void silence_instruments(void) {
    Plugin *all[DAW_MAX_TRACKS];
    uint32_t count = 0;
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        Plugin *p = atomic_load(&slots[t][DAW_INSTRUMENT_SLOT].live);
        uint32_t asked = GATE_ASKED;
        if (p && atomic_compare_exchange_strong(&p->gate, &asked, GATE_SHUT)) all[count++] = p;
    }
    if (shut(all, count))
        for (uint32_t i = 0; i < count; i++) all[i]->kind->silence(all[i]);
    open_gates(all, count);
}

// Asks again wherever a plugin has said that its latency changed.
static void renew_latencies(void) {
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < SLOTS; s++) {
            Slot *slot = &slots[b][s];
            Plugin *p = atomic_load(&slot->live);
            if (!p || !atomic_load(&p->latency_changed)) continue;
            if (p->kind->rests) { // a short dropout
                if (shut(&p, 1)) p->kind->reset(p, false);
                open_gates(&p, 1);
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
                p->offline = offline;
                p->kind->reset(p, offline);
                atomic_store(&p->gate, GATE_OPEN);
                p->level = 1;
                p->rolled = p->hushing = p->muted = false;
                p->late_count = 0;
                memset(p->down, 0, sizeof p->down);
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
        if (!engine_detached()) {
            NSArray<dispatch_block_t> *ready = arrivals;
            arrivals = nil;
            for (dispatch_block_t arrive in ready) arrive();
            renew_latencies();
            silence_instruments();
        }
        vst3_poll();
        watch_editors();
        uint64_t ms = plugin_now_ms();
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
        for (uint32_t b = 0; b < DAW_BUSES; b++) show_automation(b);
        for (int b = 0; b < DAW_BUSES; b++) {
            for (int s = 0; s < SLOTS; s++) {
                Plugin *p = atomic_load(&slots[b][s].live);
                if (!p) continue;
                hear(p, (uint32_t)b, (uint32_t)s, ms);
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
        for (dispatch_block_t arrive in arrivals) arrive(); // too late for their slots, so they end there
        arrivals = nil;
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
        PluginFound add = ^(PluginEntry e) { [found addObject:@[e.id, e.name, e.maker, e.kind, e.role]]; };
        uint32_t units = au_scan(add);
        NSUInteger from_au = found.count, played[2] = {0};
        uint32_t bundles = vst3_scan(add);
        for (NSUInteger i = 0; i < found.count; i++) {
            if ([found[i][DAW_PLUGIN_ROLE] isEqualToString:@"effect"]) continue;
            played[i >= from_au]++;
            daw_log("info", "plugins.instrument", 0, [NSString stringWithFormat:@"%@: %@", found[i][DAW_PLUGIN_MAKER], found[i][DAW_PLUGIN_NAME]].UTF8String);
        }
        [found sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
            NSComparisonResult by_maker = [a[DAW_PLUGIN_MAKER] localizedCaseInsensitiveCompare:b[DAW_PLUGIN_MAKER]];
            return by_maker != NSOrderedSame ? by_maker : [a[DAW_PLUGIN_NAME] localizedCaseInsensitiveCompare:b[DAW_PLUGIN_NAME]];
        }];
        catalog = found;
        daw_log("info", "plugins.scan", 0, [NSString stringWithFormat:@"au=%u au_effects=%lu aumu_instruments=%lu vst3_bundles=%u vst3_effects=%lu vst3_instruments=%lu", units,
                                            from_au - played[0], played[0], bundles, found.count - from_au - played[1], played[1]].UTF8String);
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
        if (ix >= catalog.count || field > DAW_PLUGIN_ROLE) return 0;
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

void daw_plugin_cancel(uint32_t bus, uint32_t slot) {
    Slot *at = slot_at("plugin.cancel", bus, slot);
    if (!at || at->status != DAW_PLUGIN_LOADING) return;
    at->ticket++;
    at->status = atomic_load(&at->live) ? 0 : DAW_ERR_NO_PLUGIN;
}

static void place(uint32_t i, uint32_t from_bus, uint32_t from_slot, uint32_t to_bus, uint32_t to_slot) {
    move.from[i].bus = from_bus;
    move.from[i].slot = from_slot;
    move.to[i].bus = to_bus;
    move.to[i].slot = to_slot;
}

int32_t daw_plugin_move(uint32_t bus, uint32_t slot, uint32_t to_bus, uint32_t to_slot, uint32_t shift) {
    if (!slot_at("plugin.move", bus, slot) || !slot_at("plugin.move", to_bus, to_slot)) return DAW_ERR_LIMIT;
    if ((slot == DAW_INSTRUMENT_SLOT) != (to_slot == DAW_INSTRUMENT_SLOT)) {
        daw_log("warn", "plugin.move", DAW_ERR_LIMIT, "instruments and effects do not trade places");
        return DAW_ERR_LIMIT;
    }
    if (bus == to_bus && slot == to_slot) return 0;
    uint32_t count = 0;
    place(count++, bus, slot, to_bus, to_slot);
    if (shift && bus == to_bus) {
        for (uint32_t s = slot; s != to_slot; s = slot < to_slot ? s + 1 : s - 1) place(count++, bus, slot < to_slot ? s + 1 : s - 1, bus, s);
    } else {
        place(count++, to_bus, to_slot, bus, slot);
    }
    move.count = count;
    bool loading = false;
    int32_t status[SLOTS];
    for (uint32_t i = 0; i < count; i++) {
        status[i] = slots[move.from[i].bus][move.from[i].slot].status;
        loading = loading || status[i] == DAW_PLUGIN_LOADING;
    }
    if (loading || engine_detached()) {
        daw_log("warn", "plugin.move", DAW_ERR_BUSY, loading ? "one of them is still loading" : "a bounce is under way");
        return DAW_ERR_BUSY;
    }
    atomic_store_explicit(&move.state, MOVE_ASKED, memory_order_release);
    for (int i = 0; atomic_load_explicit(&move.state, memory_order_acquire) != MOVE_DONE; i++) {
        uint32_t was = atomic_load(&move.state);
        if (i >= 500 && was != MOVE_UNDER_WAY && was != MOVE_DONE && atomic_compare_exchange_strong(&move.state, &was, MOVE_NONE)) {
            // Nothing renders, so nothing hears it either; should it go on after all, that takes a whole block.
            daw_log("warn", "plugin.move", DAW_ERR_BUSY, "the renderer is stuck: nothing was moved");
            if (was == MOVE_FADING) take_part(false);
            return DAW_ERR_BUSY;
        }
        usleep(1000);
    }
    atomic_store(&move.state, MOVE_NONE);
    for (uint32_t i = 0; i < count; i++) slots[move.to[i].bus][move.to[i].slot].status = status[i];
    plan_update();
    daw_log("info", "plugin.move", 0, [NSString stringWithFormat:@"bus=%u slot=%u to bus=%u slot=%u", bus, slot, to_bus, to_slot].UTF8String);
    return 0;
}

void daw_plugin_order(const uint32_t *from, size_t count) {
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
                was[t][s].status = at->status == DAW_PLUGIN_LOADING ? DAW_ERR_NO_PLUGIN : at->status;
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
                if (p && to[t] != t) p->displaced = true; // nothing renders it at the moment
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
        daw_log("info", "plugin.order", 0, "tracks were put in a new order");
    }
}

static NSDictionary *decode_state(const uint8_t *text, size_t len) {
    NSData *plist = [[NSData alloc] initWithBase64EncodedData:[NSData dataWithBytes:text length:len] options:0];
    id state = plist ? [NSPropertyListSerialization propertyListWithData:plist options:0 format:NULL error:NULL] : nil;
    return [state isKindOfClass:NSDictionary.class] ? state : nil;
}

static void know(Plugin *p, NSDictionary *state) {
    if (!state || p->fickle) return;
    if (p->known) CFRelease(p->known);
    p->known = CFBridgingRetain(state);
}

static void go_live(Slot *at, Plugin *p, uint32_t slot) {
    atomic_store(&p->slot, slot);
    sort_params(p);
    ask_latency(p);
    p->born = autos_serial();
    p->deaf_until_ms = plugin_now_ms() + SETTLES_MS;
    Plugin *old = atomic_exchange(&at->live, p);
    if (old) retire(old);
    plan_update();
}

int32_t daw_plugin_insert(uint32_t bus, uint32_t slot, const uint8_t *id, size_t id_len, const uint8_t *state, size_t state_len) {
    @autoreleasepool {
        Slot *at = slot_at("plugin.insert", bus, slot);
        if (!at) return DAW_ERR_LIMIT;
        daw_plugin_cancel(bus, slot);
        char name[sizeof ((Plugin *)0)->id] = {0};
        if (id_len == 0 || id_len >= sizeof name) {
            daw_log("warn", "plugin.insert", DAW_ERR_LIMIT, "unusable plugin id");
            return at->status = DAW_ERR_LIMIT;
        }
        memcpy(name, id, id_len);
        bool instrument = slot == DAW_INSTRUMENT_SLOT, au = strncmp(name, "au:", 3) == 0, vst3 = strncmp(name, "vst3:", 5) == 0;
        if ((au && !au_plays(name, instrument)) || (vst3 && !vst3_plays(name, instrument))) {
            plugin_log("warn", "plugin.insert", DAW_ERR_NO_PLUGIN, name, @"instruments go in the instrument slot, effects in the others");
            return at->status = DAW_ERR_NO_PLUGIN;
        }
        NSDictionary *saved = state_len ? decode_state(state, state_len) : nil;
        if (state_len && !saved) {
            plugin_log("warn", "plugin.state", DAW_ERR_STATE, name, @"saved state is not a base64 property list");
            return at->status = DAW_ERR_STATE;
        }
        NSString *id_text = @(name);
        uint32_t ticket = ++at->ticket;
        at->status = DAW_PLUGIN_LOADING;
        void (^arrive)(Plugin *, OSStatus) = ^(Plugin *p, OSStatus st) {
            const char *who = id_text.UTF8String;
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
                OSStatus asked = noErr;
                know(p, p->kind->save(p, &asked)); // changes count from here
                go_live(at, p, slot);
            }
            plugin_log(p ? "info" : "warn", "plugin.insert", st, who, [NSString stringWithFormat:@"bus=%u slot=%u %s", bus, slot, p ? "live" : "unavailable"]);
        };
        PluginCreated created = ^(Plugin *p, OSStatus st) {
            if (!engine_detached()) {
                arrive(p, st);
                return;
            }
            plugin_log("info", "plugin.insert", st, id_text.UTF8String, @"is ready, and waits for the end of the bounce");
            if (!arrivals) arrivals = [NSMutableArray array];
            [arrivals addObject:^{ arrive(p, st); }];
        };
        if (au) au_create(name, created);
        else if (vst3) vst3_create(name, instrument, created);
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
        know(p, state);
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

int32_t daw_plugin_restore(uint32_t bus, uint32_t slot, const uint8_t *text, size_t len) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.restore", bus, slot);
        if (!p) return DAW_ERR_NO_PLUGIN;
        NSDictionary *state = decode_state(text, len);
        OSStatus st = state ? p->kind->restore(p, state) : DAW_ERR_STATE;
        OSStatus asked = noErr;
        if (st == noErr) know(p, p->kind->save(p, &asked)); // it may put it a little differently
        p->stirred = p->by_hand = false;
        p->deaf_until_ms = plugin_now_ms() + SETTLES_MS;
        plugin_log(st == noErr ? "info" : "warn", "plugin.restore", st, p->id, st == noErr ? @"" : @"it refused an earlier state of its own");
        return st;
    }
}

uint32_t daw_plugin_settled(uint32_t bus, uint32_t slot, uint32_t now) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.settled", bus, slot);
        if (!p) return false;
        if (now) hear(p, bus, slot, plugin_now_ms());
        if (!p->stirred) return false;
        bool held = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft);
        if (!now && (held || plugin_now_ms() < p->stirred_ms + QUIET_MS)) return false;
        uint32_t how = p->by_hand ? 2 : 1;
        p->stirred = p->by_hand = false;
        return how;
    }
}

uint32_t daw_plugin_changed(uint32_t bus, uint32_t slot) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.changed", bus, slot);
        if (!p || p->fickle) return false;
        OSStatus st = noErr;
        NSDictionary *now = p->kind->save(p, &st);
        if (!now || [now isEqual:(__bridge NSDictionary *)p->known]) return false;
        NSDictionary *again = p->kind->save(p, &st);
        if ([again isEqual:now]) return true;
        p->fickle = true;
        plugin_log("warn", "plugin.state", 0, p->id, @"differs each time it is asked for: changes in its editor cannot be undone");
        return false;
    }
}

uint32_t daw_plugin_editing(uint32_t bus, uint32_t slot) {
    Plugin *p = live_at("plugin.editing", bus, slot);
    @autoreleasepool { return p && plugin_window_showing(p); }
}

void daw_plugin_retitle(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len) {
    @autoreleasepool {
        Plugin *p = live_at("plugin.retitle", bus, slot);
        NSString *text = [[NSString alloc] initWithBytes:title length:title_len encoding:NSUTF8StringEncoding];
        if (p && text) plugin_window_retitle(p, text);
    }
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
