// The mixer. Every track, aux return, group and the master is one Bus: rack (in Blood), plugin
// inserts, sends, fader, meter. Rack and inserts are one chain of devices, in the order of Plan.chain: below, "rack -> inserts"
// stands for all of it.
//
//   clips, input, instrument -> rack -> inserts -> wait -> gate -+-> pre-fader sends
//                                                         +-> fader, pan -+-> post-fader sends
//                                                                         +-> its group, or wait -> master
//   tracks of a group -> rack -> inserts -> wait -> gate, sends, fader and pan like a track's -> wait -> master
//   sends -> rack -> inserts -> fader, pan -> wait -> master
//   a track, group or return with outputs of its own -> fader, pan -> wait -> those, and not the master
//   master -> rack -> inserts -> fader -> limiter -> loudness -> output
//
// What a compressor or a gate listens to instead leaves a track or a group behind its inserts, before the wait there, and
// meets its listener where that is in the chain. A listener that would be too early waits before its rack.
//
// The waits make up for what racks and plugins delay on the paths beside them (delays.c).
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_PARAM_WORDS 128

typedef struct {
    _Atomic float gain, pan;
    _Atomic uint32_t mute, solo;
    _Atomic uint32_t route; // of a track: 0, or its group's number + 1, with THROUGH if it is heard through it
    _Atomic uint32_t out; // the outputs of its own: 0, or the first, from 1, with STEREO if it takes the next too
    _Atomic float send_gain[DAW_MAX_AUX];
    _Atomic uint32_t send_pre[DAW_MAX_AUX];
    _Atomic uint32_t params[MAX_PARAM_WORDS]; // settings glide one by one, so a torn update is harmless
    _Atomic(float *) space;                   // published once, freed at shutdown
    _Atomic uint32_t faults;
    bool fault_logged; // UI thread only
    // Audio thread only: the rack's state and the gains being ramped.
    void *state;
    float cur_open, cur_l, cur_r, cur_direct, cur_group[DAW_MAX_GROUPS];
    float cur_pre[DAW_MAX_AUX], cur_post[DAW_MAX_AUX];
    float cur_key_l, cur_key_r, cur_send, cur_out;
    uint32_t out_now; // where `cur_out` leads
} Bus;

typedef struct {
    _Atomic float peak[2], rms[2], reduction, pitch, note, gate, ess, bands[4];
    float mean_sq[2]; // writer thread only
} Meter;

#define THROUGH 0x100u
#define STEREO 0x10000u

static Bus buses[DAW_BUSES];
static Meter meters[DAW_BUSES];
static uint32_t param_words;
static uint64_t strip_bytes;
static void *nobodys; // rack state for `buses_greet`
static _Atomic bool hush;
// What is listened to in this chunk, before a bus's fader and after it.
static float key_l[DAW_BUSES][2][CHUNK], key_r[DAW_BUSES][2][CHUNK]; // written by the one job of that bus

// What goes to outputs of the device beside the master, for one chunk. Audio thread only. `used` are the first of `channels`.
static struct {
    float at[DAW_OUTS][CHUNK];
    bool on[DAW_OUTS];
    uint32_t used, channels[DAW_OUTS];
} outs;

// What goes into and out of the EQ of the one bus that is looked at, for the picture of it. The audio thread writes and
// the UI thread reads; what is overwritten while it reads only blurs one picture. Buses count from 1 here, 0 is none.
#define SCOPE_RING 16384
#define SCOPE_MOST (SCOPE_RING / 2)
static struct {
    _Atomic uint32_t wanted, seen;
    _Atomic uint64_t count; // frames since `seen` was taken up
    _Atomic float before[SCOPE_RING], after[SCOPE_RING];
} scope;

#define GET(x) atomic_load_explicit(&(x), memory_order_relaxed)

static void raise_peak(_Atomic float *slot, float v) {
    float seen = GET(*slot);
    while (v > seen && !atomic_compare_exchange_weak_explicit(slot, &seen, v, memory_order_relaxed, memory_order_relaxed)) {}
}

void buses_add_levels(uint32_t meter, const float *l, const float *r, uint32_t frames) {
    Meter *m = &meters[meter];
    const float *side[2] = {l, r};
    float smooth = 1.0f - expf(-(float)frames / (0.1f * engine_rate()));
    for (int s = 0; s < 2; s++) {
        float peak = 0, sum = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float v = side[s][i];
            peak = fmaxf(peak, fabsf(v));
            sum += v * v;
        }
        raise_peak(&m->peak[s], peak);
        m->mean_sq[s] += (sum / (float)frames - m->mean_sq[s]) * smooth;
        if (m->mean_sq[s] < 1e-10f) m->mean_sq[s] = 0;
        atomic_store_explicit(&m->rms[s], sqrtf(m->mean_sq[s]), memory_order_relaxed);
    }
}

// Gains reach a new target within a stretch of frames, but no faster than over `least`. That is RAMP
// for controls. Automation comes in stretches of its own and is exact at the end of each: AT_ONCE.
#define RAMP frames_at(64)
#define AT_ONCE 1

static float ramp_step(float *cur, float target, uint32_t n, uint32_t least) {
    float from = *cur, step = (target - from) / (float)(n > least ? n : least);
    *cur = n >= least ? target : from + step * (float)n;
    return step;
}

// Adds a stereo signal to another one while its gain ramps from `*cur` to `target`.
static void add_over(uint32_t least, float *to_l, float *to_r, const float *l, const float *r, float *cur, float target, uint32_t n) {
    float from = *cur, step = ramp_step(cur, target, n, least);
    if (from == 0 && target == 0) return;
    for (uint32_t i = 0; i < n; i++) {
        float g = from + step * (float)(i + 1);
        to_l[i] += l[i] * g;
        to_r[i] += r[i] * g;
    }
}

static void add_ramped(float *to_l, float *to_r, const float *l, const float *r, float *cur, float target, uint32_t n) {
    add_over(RAMP, to_l, to_r, l, r, cur, target, n);
}

static void scale_over(uint32_t least, float *x, float *cur, float target, uint32_t n) {
    float from = *cur, step = ramp_step(cur, target, n, least);
    if (from == 1 && target == 1) return;
    for (uint32_t i = 0; i < n; i++) x[i] *= from + step * (float)(i + 1);
}

static void scale_ramped(float *x, float *cur, float target, uint32_t n) { scale_over(RAMP, x, cur, target, n); }

// Audio thread: whether this bus is looked at. One that is new begins with nothing.
static bool scoped(uint32_t bus) {
    if (GET(scope.wanted) != bus + 1) return false;
    if (GET(scope.seen) != bus + 1) {
        atomic_store_explicit(&scope.count, 0, memory_order_relaxed);
        atomic_store_explicit(&scope.seen, bus + 1, memory_order_release);
    }
    return true;
}

static void scope_add(const float *before, const float *after, uint32_t n) {
    uint64_t at = GET(scope.count);
    for (uint32_t i = 0; i < n; i++) {
        atomic_store_explicit(&scope.before[(at + i) % SCOPE_RING], before[i], memory_order_relaxed);
        atomic_store_explicit(&scope.after[(at + i) % SCOPE_RING], after[i], memory_order_relaxed);
    }
    atomic_store_explicit(&scope.count, at + n, memory_order_release);
}

// What a compressor or a gate of this bus listens to, interleaved into `out`. NULL if that is the bus itself.
static const float *key_of(const Plan *plan, uint32_t bus, uint32_t which, float *out, uint32_t n) {
    const Key *key = &plan->keys[bus][which];
    if (!key->from) return NULL;
    float l[CHUNK], r[CHUNK];
    memcpy(l, key_l[key->from - 1][key->pre ? 0 : 1], n * sizeof *l);
    memcpy(r, key_r[key->from - 1][key->pre ? 0 : 1], n * sizeof *r);
    line_run(&key_lines[bus][which], key->wait, l, r, n);
    for (uint32_t i = 0; i < n; i++) out[2 * i] = l[i], out[2 * i + 1] = r[i];
    return out;
}

// What a stretch of the rack needs to know beside its effects.
typedef struct {
    const Autos *autos;
    const float *comp, *gate; // what these two listen to, or NULL
    float *space;
    bool seen; // the EQ is looked at
} RackRun;

// Runs some of the rack's effects, on audio that is `now` late.
static void run_devices(uint32_t bus, const RackRun *with, const PluginTime *now, const uint32_t *devices, uint32_t count, float *l, float *r, uint32_t n) {
    Bus *b = &buses[bus];
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(b->params[i]);
    const Autos *a = with->autos;
    bool seen = false;
    for (uint32_t i = 0; with->seen && i < count; i++) seen |= devices[i] == EQ_DEVICE;
    float heard[2 * CHUNK];
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_FX || lane->param >= param_words) continue;
            float value = daw_auto_value(DAW_AUTO_FX, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            memcpy(&params[lane->param], &value, sizeof value);
        }
        const float *comp = with->comp, *gate = with->gate;
        float reduction = daw_dsp_strip(b->state, params, devices, count, engine_rate(), (float)now->tempo, with->space, with->space ? daw_dsp_space(engine_rate()) : 0, l + from, to - from, r + from, to - from, seen ? heard : NULL, seen ? 2 * (to - from) : 0,
                                       comp ? comp + 2 * from : NULL, comp ? 2 * (to - from) : 0, gate ? gate + 2 * from : NULL, gate ? 2 * (to - from) : 0);
        if (seen) scope_add(heard, heard + (to - from), to - from);
        if (isnan(reduction)) atomic_fetch_add_explicit(&b->faults, 1, memory_order_relaxed);
        else raise_peak(&meters[bus].reduction, reduction);
        // Only what ran has a new value for these.
        float took_gate, took_ess, bands[4];
        daw_dsp_dynamics(b->state, &took_gate, &took_ess, bands, 4);
        for (uint32_t i = 0; i < count; i++) {
            if (devices[i] == GATE_DEVICE) raise_peak(&meters[bus].gate, took_gate);
            if (devices[i] == ESS_DEVICE) raise_peak(&meters[bus].ess, took_ess);
            for (int k = 0; devices[i] == MULTI_DEVICE && k < 4; k++) raise_peak(&meters[bus].bands[k], bands[k]);
        }
    }
}

// The devices of a bus in their order: effects of the rack, as many at once as follow each other, and plugins.
static void run_rack(const Plan *plan, uint32_t bus, const Clock *c, const Autos *autos, float *l, float *r, uint32_t n) {
    Bus *b = &buses[bus];
    uint32_t lag = plan->arrive[bus];
    float comp_keys[2 * CHUNK], gate_keys[2 * CHUNK];
    const RackRun with = {
        .autos = autos && autos->kinds & 1u << DAW_AUTO_FX ? autos : NULL,
        .comp = key_of(plan, bus, DAW_KEY_COMP, comp_keys, n), .gate = key_of(plan, bus, DAW_KEY_GATE, gate_keys, n),
        .space = atomic_load_explicit(&b->space, memory_order_acquire), .seen = !c->offline && scoped(bus),
    };
    const uint8_t *chain = plan->chain[bus];
    for (uint32_t at = 0; at < DAW_CHAIN && chain[at];) {
        const uint32_t slot = chain[at] - 1u - DAW_RACK_DEVICES;
        if (chain[at] > DAW_RACK_DEVICES) {
            plugins_run(bus, slot, c, lag, autos, l, r, n);
            lag += plan->slots[bus][slot];
            at++;
            continue;
        }
        uint32_t devices[DAW_RACK_DEVICES], count = 0, delayed = 0;
        for (; at < DAW_CHAIN && chain[at] && chain[at] <= DAW_RACK_DEVICES && count < DAW_RACK_DEVICES; at++) {
            devices[count++] = chain[at] - 1u;
            if (chain[at] - 1u == TUNE_DEVICE) delayed = plan->racks[bus];
        }
        const PluginTime now = time_behind(c, lag, autos);
        run_devices(bus, &with, &now, devices, count, l, r, n);
        lag += delayed;
    }
    float pitch, note;
    daw_dsp_pitch(b->state, &pitch, &note);
    atomic_store_explicit(&meters[bus].pitch, pitch, memory_order_relaxed);
    atomic_store_explicit(&meters[bus].note, note, memory_order_relaxed);
}

// Blood keeps something per thread, which is allocated on its first use there. The device's thread does
// that here, on its first callback, which is silent, instead of in the middle of a block.
void buses_greet(void) {
    pool_here(); // kept per thread, too
    static const uint32_t usual[DAW_RACK_DEVICES] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11};
    float l[1] = {0}, r[1] = {0};
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(buses[DAW_BUS_MASTER].params[i]);
    if (nobodys) daw_dsp_strip(nobodys, params, usual, DAW_RACK_DEVICES, engine_rate(), 120, NULL, 0, l, 1, r, 1, NULL, 0, NULL, 0, NULL, 0);
}

static void run_fader(Bus *b, uint32_t least, float gain, float pan, float *l, float *r, uint32_t n) {
    // Balance law: unity in the centre, so a panned take never gets louder than it was.
    scale_over(least, l, &b->cur_l, gain * fminf(1, 1 - pan), n);
    scale_over(least, r, &b->cur_r, gain * fminf(1, 1 + pan), n);
}

// A bus's pre-fader sends, fader and post-fader sends, following its automation. Without `aux_l` it has
// no sends.
static void run_strip(Bus *b, const PluginTime *now, float *l, float *r, float aux_l[][CHUNK], float aux_r[][CHUNK], uint32_t n) {
    const uint32_t mine = 1u << DAW_AUTO_VOLUME | 1u << DAW_AUTO_PAN | 1u << DAW_AUTO_SEND;
    const Autos *a = now->autos && now->autos->kinds & mine ? now->autos : NULL;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        float gain = GET(b->gain), pan = GET(b->pan), send[DAW_MAX_AUX];
        uint32_t fader = RAMP, tap[DAW_MAX_AUX];
        for (int x = 0; x < DAW_MAX_AUX; x++) send[x] = GET(b->send_gain[x]), tap[x] = RAMP;
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (!(mine & 1u << lane->kind)) continue;
            float value = daw_auto_value(lane->kind, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            if (lane->kind == DAW_AUTO_VOLUME) gain = value, fader = AT_ONCE;
            else if (lane->kind == DAW_AUTO_PAN) pan = value, fader = AT_ONCE;
            else if (lane->param < DAW_MAX_AUX) send[lane->param] = value, tap[lane->param] = AT_ONCE;
        }
        // Both taps ramp, so switching between them crossfades.
        uint32_t m = to - from;
        for (int x = 0; aux_l && x < DAW_MAX_AUX; x++)
            add_over(tap[x], aux_l[x] + from, aux_r[x] + from, l + from, r + from, &b->cur_pre[x], GET(b->send_pre[x]) ? send[x] : 0, m);
        run_fader(b, fader, gain, pan, l + from, r + from, m);
        for (int x = 0; aux_l && x < DAW_MAX_AUX; x++)
            add_over(tap[x], aux_l[x] + from, aux_r[x] + from, l + from, r + from, &b->cur_post[x], GET(b->send_pre[x]) ? 0 : send[x], m);
    }
}

// Keeps what others listen to of a track or a group. After the fader that is what its volume, pan and mute leave, but not a
// solo elsewhere: what is ducked sounds the same alone. Before it a muted one is heard, too.
static void keep_key(const Plan *plan, uint32_t bus, const Clock *c, const Autos *autos, const float *l, const float *r, uint32_t n) {
    Bus *b = &buses[bus];
    const uint32_t taps = plan->taps[bus];
    if (taps & TAP_PRE) {
        memcpy(key_l[bus][0], l, n * sizeof *l);
        memcpy(key_r[bus][0], r, n * sizeof *r);
    }
    if (!(taps & TAP_POST)) return;
    float *to_l = key_l[bus][1], *to_r = key_r[bus][1];
    memcpy(to_l, l, n * sizeof *l);
    memcpy(to_r, r, n * sizeof *r);
    const PluginTime now = time_behind(c, plan->leave[bus], autos);
    const Autos *a = autos && autos->kinds & (1u << DAW_AUTO_VOLUME | 1u << DAW_AUTO_PAN) ? autos : NULL;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now.pos, now.rolling, from, n);
        float gain = GET(b->gain), pan = GET(b->pan);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_VOLUME && lane->kind != DAW_AUTO_PAN) continue;
            float value = daw_auto_value(lane->kind, lane->param, lane_height(a, lane, now.rolling ? now.pos + to : now.pos, now.rolling));
            *(lane->kind == DAW_AUTO_VOLUME ? &gain : &pan) = value;
        }
        if (GET(b->mute)) gain = 0;
        scale_ramped(to_l + from, &b->cur_key_l, gain * fminf(1, 1 - pan), to - from);
        scale_ramped(to_r + from, &b->cur_key_r, gain * fminf(1, 1 + pan), to - from);
    }
}

float buses_master_gain(void) { return GET(buses[DAW_BUS_MASTER].gain); }

// Without its space a rack does not tune, so it delays nothing.
uint32_t buses_latency(uint32_t bus) {
    if (!atomic_load(&buses[bus].space)) return 0;
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(buses[bus].params[i]);
    return daw_dsp_latency(params, engine_rate());
}

uint32_t buses_through(uint32_t track) {
    uint32_t route = atomic_load(&buses[track].route);
    return route & THROUGH ? route & ~THROUGH : 0;
}

bool buses_goes_out(uint32_t bus) { return atomic_load(&buses[bus].out) != 0; }

static bool any_solo(uint32_t from, uint32_t count) {
    for (uint32_t i = from; i < from + count; i++)
        if (GET(buses[i].solo)) return true;
    return false;
}

static void tap(const Taps *taps, uint32_t bus, const float *l, const float *r, uint32_t n) {
    if (!taps || !taps->l[bus]) return;
    memcpy(taps->l[bus], l, n * sizeof *l);
    memcpy(taps->r[bus], r, n * sizeof *r);
}

// What the solos and mutes come to, for one chunk.
typedef struct {
    bool any, aux;                                                     // whether tracks or groups are soloed, and returns
    uint32_t route[DAW_MAX_TRACKS];
    bool open[DAW_MAX_TRACKS], direct[DAW_MAX_TRACKS];                 // whether a track sounds, and not only on returns
    bool group_open[DAW_MAX_GROUPS], group_direct[DAW_MAX_GROUPS];     // the same of groups
} Heard;

// A solo keeps the returns it feeds audible, and the group it goes through. The solo of a group is one of all its
// tracks, also of those that go past it. The solo of a track that plays another one's instrument is one of that too. A
// soloed return keeps its tracks feeding it, but takes their direct sound away. A track that goes through a muted group is
// as good as muted, or its sends would go on.
static void hear(Heard *h) {
    bool solo[DAW_MAX_GROUPS], mute[DAW_MAX_GROUPS], member[DAW_MAX_GROUPS] = {0};
    h->aux = any_solo(DAW_BUS_AUX, DAW_MAX_AUX);
    h->any = false;
    for (uint32_t g = 0; g < DAW_MAX_GROUPS; g++) {
        solo[g] = GET(buses[DAW_BUS_GROUP + g].solo);
        mute[g] = GET(buses[DAW_BUS_GROUP + g].mute);
        h->any |= solo[g];
    }
    bool own[DAW_MAX_TRACKS];
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        uint32_t route = h->route[t] = GET(buses[t].route);
        h->any |= own[t] = GET(buses[t].solo);
        own[t] |= route && solo[(route & ~THROUGH) - 1];
    }
    midi_carry_solo(own);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        uint32_t route = h->route[t], g = (route & ~THROUGH) - 1;
        bool chosen = own[t], through = route & THROUGH;
        if (through) member[g] |= own[t];
        h->open[t] = !GET(buses[t].mute) && (!h->any || chosen) && !(through && mute[g]);
        h->direct[t] = !h->aux || chosen;
    }
    for (uint32_t g = 0; g < DAW_MAX_GROUPS; g++) {
        bool chosen = solo[g] || member[g];
        h->group_open[g] = !mute[g] && (!h->any || chosen);
        h->group_direct[g] = !h->aux || chosen;
    }
}

// The mix of one chunk on its way.
typedef struct {
    const Clock *c;
    const Plan *plan;
    const Taps *taps;
    Heard heard;
    uint32_t n;
    float *l, *r; // what goes to the master
    Pool *pool;
    const uint32_t *jobs; // the buses being worked on beside each other
    float track_l[DAW_MAX_TRACKS][CHUNK], track_r[DAW_MAX_TRACKS][CHUNK]; // behind the gate, before sends and fader
    float *send_l[DAW_MAX_TRACKS], *send_r[DAW_MAX_TRACKS]; // what its pads send, or NULL
    uint32_t send_to[DAW_MAX_TRACKS];
    float aux_l[DAW_MAX_AUX][CHUNK], aux_r[DAW_MAX_AUX][CHUNK], group_l[DAW_MAX_GROUPS][CHUNK], group_r[DAW_MAX_GROUPS][CHUNK];
} Mix;

// A strip is worked out in two steps. First what takes the time and touches nothing but its own: the source, the rack and the
// plugins, beside other strips on several threads. Then its sends, fader and way out are added to what they share, on the one
// thread and always in the same order, since the order in which floats are added shows in the last bit.

const float *buses_out(uint32_t channel) { return channel < DAW_OUTS && outs.on[channel] ? outs.at[channel] : NULL; }

static float *out_at(uint32_t channel, uint32_t n) {
    if (!outs.on[channel]) {
        outs.on[channel] = true;
        outs.channels[outs.used++] = channel;
        memset(outs.at[channel], 0, n * sizeof(float));
    }
    return outs.at[channel];
}

// Adds what a bus has behind its fader to outputs of its own. Going elsewhere, it first fades out where it was.
static void send_out(const Mix *m, uint32_t bus, const float *l, const float *r, bool audible) {
    Bus *b = &buses[bus];
    const uint32_t want = GET(b->out), n = m->n;
    const bool idle = !want && b->cur_out == 0;
    if (m->c->offline || (idle && !atomic_load_explicit(&out_lines[bus].frames, memory_order_relaxed))) return;
    float late_l[CHUNK], late_r[CHUNK];
    memcpy(late_l, l, n * sizeof *l);
    memcpy(late_r, r, n * sizeof *r);
    line_run(&out_lines[bus], m->plan->outs[bus], late_l, late_r, n);
    if (b->cur_out == 0) b->out_now = want;
    if (idle) return;
    const uint32_t first = (b->out_now & ~STEREO) - 1;
    const bool stereo = b->out_now & STEREO;
    const float target = b->out_now == want && audible, from = b->cur_out, step = ramp_step(&b->cur_out, target, n, RAMP);
    if (from == 0 && target == 0) return;
    float *to_l = out_at(first, n), *to_r = stereo ? out_at(first + 1, n) : NULL;
    for (uint32_t i = 0; i < n; i++) {
        const float g = from + step * (float)(i + 1);
        to_l[i] += (stereo ? late_l[i] : (late_l[i] + late_r[i]) * 0.5f) * g;
        if (to_r) to_r[i] += late_r[i] * g;
    }
}

static void work_track(void *ctx, uint32_t job) {
    Mix *m = ctx;
    const uint32_t t = m->jobs[job];
    const Clock *c = m->c;
    const Plan *plan = m->plan;
    const uint32_t n = m->n;
    Bus *b = &buses[t];
    float *l = m->track_l[t], *r = m->track_r[t];
    memset(l, 0, n * sizeof *l);
    memset(r, 0, n * sizeof *r);
    const Autos *autos = autos_of(t);
    PluginTime now = time_behind(c, 0, autos);
    clips_mix(t, c->pos, c->rolling, c->offline, l, r, n);
    if (!c->offline) monitor_mix(t, c, l, r, n);
    midi_render(t, &now, l, r, n);
    // What pads send goes past the rack and the plugins, and waits as long as they take.
    uint32_t late = plan->faders[t] < MAX_DELAY ? plan->faders[t] : MAX_DELAY;
    if (midi_sends(t, &m->send_l[t], &m->send_r[t], &m->send_to[t])) line_run(&send_lines[t], late, m->send_l[t], m->send_r[t], n);
    else m->send_l[t] = NULL;
    line_run(&wait_lines[t], plan->waits[t], l, r, n);
    run_rack(plan, t, c, autos, l, r, n);
    if (plan->taps[t]) keep_key(plan, t, c, autos, l, r, n);
    line_run(&pad_lines[t], plan->pads[t], l, r, n);
    if (m->taps && m->taps->early_l[t]) {
        memcpy(m->taps->early_l[t], l, n * sizeof *l);
        memcpy(m->taps->early_r[t], r, n * sizeof *r);
    }
    scale_ramped(r, &(float){b->cur_open}, m->heard.open[t], n);
    scale_ramped(l, &b->cur_open, m->heard.open[t], n);
}

static void mix_track(Mix *m, uint32_t t) {
    const uint32_t n = m->n;
    Bus *b = &buses[t];
    float *l = m->track_l[t], *r = m->track_r[t];
    const PluginTime now = time_behind(m->c, m->plan->faders[t], autos_of(t));
    run_strip(b, &now, l, r, m->aux_l, m->aux_r, n);
    // As a send after the fader does, without its pan: a pad has its own.
    if (m->send_l[t]) add_ramped(m->aux_l[m->send_to[t]], m->aux_r[m->send_to[t]], m->send_l[t], m->send_r[t], &b->cur_send, m->heard.open[t] ? fmaxf(b->cur_l, b->cur_r) : 0, n);
    // Every way out has a gain of its own, so that a new route crossfades.
    const uint32_t route = m->heard.route[t];
    for (uint32_t g = 0; g < DAW_MAX_GROUPS; g++)
        add_ramped(m->group_l[g], m->group_r[g], l, r, &b->cur_group[g], route == (THROUGH | (g + 1)), n);
    add_ramped(m->l, m->r, l, r, &b->cur_direct, !(route & THROUGH) && !GET(b->out) && m->heard.direct[t], n);
    send_out(m, t, l, r, m->heard.direct[t]);
    buses_add_levels(t, l, r, n);
    tap(m->taps, t, l, r, n);
}

static void work_group(void *ctx, uint32_t job) {
    Mix *m = ctx;
    const uint32_t bus = m->jobs[job];
    const Clock *c = m->c;
    const Plan *plan = m->plan;
    const uint32_t g = bus - DAW_BUS_GROUP, n = m->n;
    float *l = m->group_l[g], *r = m->group_r[g];
    Bus *b = &buses[bus];
    const Autos *autos = autos_of(bus);
    line_run(&wait_lines[bus], plan->waits[bus], l, r, n);
    run_rack(plan, bus, c, autos, l, r, n);
    if (plan->taps[bus]) keep_key(plan, bus, c, autos, l, r, n);
    line_run(&pad_lines[bus], plan->pads[bus], l, r, n);
    scale_ramped(r, &(float){b->cur_open}, m->heard.group_open[g], n);
    scale_ramped(l, &b->cur_open, m->heard.group_open[g], n);
}

static void mix_group(Mix *m, uint32_t bus) {
    const uint32_t g = bus - DAW_BUS_GROUP, n = m->n;
    float *l = m->group_l[g], *r = m->group_r[g];
    Bus *b = &buses[bus];
    const PluginTime now = time_behind(m->c, m->plan->faders[bus], autos_of(bus));
    run_strip(b, &now, l, r, m->aux_l, m->aux_r, n);
    add_ramped(m->l, m->r, l, r, &b->cur_direct, !GET(b->out) && m->heard.group_direct[g], n);
    send_out(m, bus, l, r, m->heard.group_direct[g]);
    buses_add_levels(bus, l, r, n);
    tap(m->taps, bus, l, r, n);
}

static void work_return(void *ctx, uint32_t a) {
    Mix *m = ctx;
    run_rack(m->plan, DAW_BUS_AUX + a, m->c, autos_of(DAW_BUS_AUX + a), m->aux_l[a], m->aux_r[a], m->n);
}

// Works out `count` tracks or groups that follow each other in the plan. One that listens to another waits for it: those that
// listen to none come first, then those that only listen to these, and so on.
static void work_strips(Mix *m, const uint32_t *order, uint32_t count, PoolJob *work) {
    uint32_t depth[DAW_BUSES], jobs[STRIPS];
    bool among[DAW_BUSES] = {0};
    for (uint32_t i = 0; i < count; i++) {
        uint32_t bus = order[i], at = 0;
        for (int k = 0; k < DAW_KEYS; k++) {
            uint32_t from = m->plan->keys[bus][k].from;
            if (from && among[from - 1] && depth[from - 1] >= at) at = depth[from - 1] + 1;
        }
        among[bus] = true;
        depth[bus] = at;
    }
    m->jobs = jobs;
    for (uint32_t at = 0, found = 0; found < count; at++) {
        uint32_t some = 0;
        for (uint32_t i = 0; i < count; i++)
            if (depth[order[i]] == at) jobs[some++] = order[i];
        pool_run(m->pool, work, m, some);
        found += some;
    }
}

// What is mixed already, for the master and the returns, waits for what comes next.
static void hold_mix(Mix *m, uint32_t stage, uint32_t half, uint32_t frames) {
    line_run(&past_lines[stage][half], frames, m->l, m->r, m->n);
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) line_run(&feed_lines[stage][half][a], frames, m->aux_l[a], m->aux_r[a], m->n);
}

// How many tracks there are. Those behind them are not worked out, once what they left ringing has had time to end.
#define RINGING frames_at(480000)
static _Atomic uint32_t track_count;
static uint32_t worked, stood; // audio thread only: how many are worked out, and how long it has stood still

// A track gets its rack's state when there is one for the first time, and keeps it, or 256 would take half a gigabyte.
void daw_audio_set_tracks(uint32_t count) {
    if (count > DAW_MAX_TRACKS) count = DAW_MAX_TRACKS;
    if (count == atomic_load(&track_count) || !strip_bytes) return;
    for (uint32_t t = 0; t < count; t++) {
        if (buses[t].state || (buses[t].state = alloc_touched(strip_bytes))) continue;
        daw_log("error", "buses.tracks", DAW_ERR_NO_MEMORY, "no room for more tracks: those from here on are silent");
        count = t;
    }
    atomic_store(&track_count, count);
}

// Audio thread: how many are worked out in this chunk.
static void count_tracks(const Clock *c, uint32_t n) {
    const uint32_t count = atomic_load_explicit(&track_count, memory_order_acquire); // with their state
    if (count >= worked || c->rolling) stood = 0;
    if (count > worked) worked = count;
    if (count < worked && !c->rolling && !c->offline && (stood += n) >= RINGING) worked = count;
}

void buses_render(const Clock *c, bool click, const Taps *taps, float *mix_l, float *mix_r, uint32_t n) {
    static Mix m; // only one thread renders at a time
    memset(m.aux_l, 0, sizeof m.aux_l);
    memset(m.aux_r, 0, sizeof m.aux_r);
    memset(m.group_l, 0, sizeof m.group_l);
    memset(m.group_r, 0, sizeof m.group_r);
    while (outs.used) outs.on[outs.channels[--outs.used]] = false;
    memset(mix_l, 0, n * sizeof *mix_l);
    memset(mix_r, 0, n * sizeof *mix_r);
    count_tracks(c, n);
    if (atomic_exchange_explicit(&hush, false, memory_order_relaxed))
        for (uint32_t i = 0; i < DAW_BUSES; i++)
            if (i >= DAW_MAX_TRACKS || i < worked) memset(buses[i].state, 0, strip_bytes);
    plugins_begin_chunk();
    const Plan *plan = plan_now();
    m.pool = pool_now(c->offline);
    m.c = c, m.plan = plan, m.taps = taps, m.n = n, m.l = mix_l, m.r = mix_r;
    hear(&m.heard);
    const Heard heard = m.heard;
    float (*aux_l)[CHUNK] = m.aux_l, (*aux_r)[CHUNK] = m.aux_r;

    if (!c->offline) monitor_begin(c, n);
    // All of them before any sounds: one that hears another gets what that plays in this very chunk, whatever stage it is in.
    const uint32_t *in_turn = midi_order();
    for (uint32_t k = 0; k < DAW_MAX_TRACKS; k++) {
        const uint32_t t = in_turn[k];
        if (t >= worked) continue;
        const PluginTime now = time_behind(c, 0, autos_of(t));
        const bool mute = GET(buses[t].mute);
        midi_collect(t, &now, mute && !(plan->taps[t] & TAP_PRE) && !(taps && taps->early_l[t]), mute, n);
    }
    const uint32_t *next = plan->order;
    for (uint32_t i = 0; i < plan->stage_count; i++) {
        const Stage *s = &plan->stages[i];
        if (i > 0) {
            hold_mix(&m, i, 0, s->hop);
            for (uint32_t k = (uint32_t)(next - plan->order); k < STRIPS; k++) {
                if (plan->order[k] < DAW_BUS_GROUP) continue;
                uint32_t g = plan->order[k] - DAW_BUS_GROUP;
                line_run(&hold_lines[i][g], s->at_tracks - plan->stages[i - 1].at_tracks, m.group_l[g], m.group_r[g], n);
            }
        }
        uint32_t there[DAW_MAX_TRACKS], count = 0;
        for (uint32_t k = 0; k < s->tracks; k++, next++)
            if (*next < worked) there[count++] = *next;
        work_strips(&m, there, count, work_track);
        for (uint32_t k = 0; k < count; k++) mix_track(&m, there[k]);
        hold_mix(&m, i, 1, s->gather);
        work_strips(&m, next, s->groups, work_group);
        for (uint32_t k = 0; k < s->groups; k++) mix_group(&m, *next++);
    }
    line_run(&direct_line, plan->direct, mix_l, mix_r, n);

    pool_run(m.pool, work_return, &m, DAW_MAX_AUX);
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) {
        uint32_t bus = DAW_BUS_AUX + a;
        Bus *b = &buses[bus];
        const Autos *autos = autos_of(bus);
        bool audible = !GET(b->mute) && (!heard.aux || GET(b->solo));
        scale_ramped(aux_r[a], &(float){b->cur_open}, audible, n);
        scale_ramped(aux_l[a], &b->cur_open, audible, n);
        PluginTime now = time_behind(c, plan->leave[bus], autos);
        run_strip(b, &now, aux_l[a], aux_r[a], NULL, NULL, n);
        line_run(&pad_lines[bus], plan->pads[bus], aux_l[a], aux_r[a], n);
        add_ramped(mix_l, mix_r, aux_l[a], aux_r[a], &b->cur_direct, !GET(b->out), n);
        send_out(&m, bus, aux_l[a], aux_r[a], true);
        buses_add_levels(bus, aux_l[a], aux_r[a], n);
        tap(taps, bus, aux_l[a], aux_r[a], n);
    }

    Bus *master = &buses[DAW_BUS_MASTER];
    const Autos *autos = autos_of(DAW_BUS_MASTER);
    if (!c->offline) {
        const Clock here = clock_behind(c, plan->returns);
        preview_mix(&here, mix_l, mix_r, n);
    }
    run_rack(plan, DAW_BUS_MASTER, c, autos, mix_l, mix_r, n);
    PluginTime at_fader = time_behind(c, plan->master, autos);
    run_strip(master, &at_fader, mix_l, mix_r, NULL, NULL, n);
    master_limit(&at_fader, mix_l, mix_r, n);
    buses_add_levels(DAW_BUS_MASTER, mix_l, mix_r, n);
    if (c->offline) return; // a bounce measures what it writes
    master_listen(mix_l, mix_r, n);
    // Last, so the click neither works the limiter nor counts as loudness.
    Clock now = clock_behind(c, plan->total);
    if (click && now.rolling) engine_add_click(now.pos, fmaxf(master->cur_l, master->cur_r), mix_l, mix_r, n);
}

int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes) {
    if (params_bytes > sizeof buses[0].params || params_bytes % 4 != 0) {
        daw_log("error", "buses.init", DAW_ERR_LIMIT, "rack settings do not fit MAX_PARAM_WORDS");
        return DAW_ERR_LIMIT;
    }
    param_words = (uint32_t)(params_bytes / 4);
    strip_bytes = state_bytes;
    nobodys = alloc_touched(state_bytes); // without it that happens a little later, no more
    for (int i = 0; i < DAW_BUSES; i++) {
        atomic_store(&buses[i].gain, 1.0f);
        if (i < DAW_MAX_TRACKS) continue; // see daw_audio_set_tracks
        buses[i].state = alloc_touched(state_bytes);
        if (!buses[i].state) {
            daw_log("error", "buses.init", DAW_ERR_NO_MEMORY, "no room for rack state");
            buses_free();
            return DAW_ERR_NO_MEMORY;
        }
    }
    return 0;
}

void buses_free(void) {
    free(nobodys);
    nobodys = NULL;
    atomic_store(&track_count, 0);
    worked = 0;
    for (int i = 0; i < DAW_BUSES; i++) {
        free(buses[i].state);
        buses[i].state = NULL;
        free(atomic_exchange(&buses[i].space, NULL));
    }
}

void buses_respace(void) {
    for (uint32_t b = 0; b < DAW_BUSES; b++) {
        float *old = atomic_exchange(&buses[b].space, NULL);
        if (!old) continue;
        free(old);
        daw_audio_prepare_space(b); // says so if there is no memory, and then the rack goes without
    }
}

// The delay and reverb lines keep their contents: a zeroed state never reads what it did not write.
void buses_reset(void) {
    for (int i = 0; i < DAW_BUSES; i++) {
        Bus *b = &buses[i];
        if (b->state) memset(b->state, 0, strip_bytes);
        b->cur_open = b->cur_l = b->cur_r = b->cur_direct = 0;
        memset(b->cur_group, 0, sizeof b->cur_group);
        b->cur_key_l = b->cur_key_r = b->cur_send = b->cur_out = 0;
        memset(b->cur_pre, 0, sizeof b->cur_pre);
        memset(b->cur_post, 0, sizeof b->cur_post);
        memset(meters[i].mean_sq, 0, sizeof meters[i].mean_sq);
    }
}

void buses_hush(void) { atomic_store(&hush, true); }

void buses_report_faults(void) {
    for (int i = 0; i < DAW_BUSES; i++) {
        bool faulted = atomic_exchange(&buses[i].faults, 0) != 0;
        if (faulted && !buses[i].fault_logged) daw_log("warn", "dsp.strip", i, "bus carried non-finite audio: it was silenced and its rack reset");
        buses[i].fault_logged = faulted;
    }
}

static bool valid(const char *op, uint32_t index, uint32_t count) {
    if (index < count) return true;
    daw_log("warn", op, DAW_ERR_LIMIT, "no such bus, send or meter");
    return false;
}

void daw_audio_set_bus(uint32_t bus, float gain, float pan, uint32_t mute, uint32_t solo) {
    if (!valid("bus.set", bus, DAW_BUSES)) return;
    atomic_store(&buses[bus].gain, gain);
    atomic_store(&buses[bus].pan, fmaxf(-1, fminf(1, pan)));
    atomic_store(&buses[bus].mute, mute);
    atomic_store(&buses[bus].solo, solo);
}

void daw_audio_set_send(uint32_t bus, uint32_t aux, float gain, uint32_t pre) {
    if (!valid("send.set", bus < DAW_BUS_AUX || bus >= DAW_BUS_GROUP ? bus : DAW_BUSES, DAW_BUS_MASTER) || !valid("send.set", aux, DAW_MAX_AUX)) return;
    atomic_store(&buses[bus].send_gain[aux], gain);
    atomic_store(&buses[bus].send_pre[aux], pre);
}

void daw_audio_set_route(uint32_t track, uint32_t group, uint32_t through) {
    if (!valid("route.set", track, DAW_MAX_TRACKS) || (group != DAW_NO_GROUP && !valid("route.set", group, DAW_MAX_GROUPS))) return;
    uint32_t route = group == DAW_NO_GROUP ? 0 : (group + 1) | (through ? THROUGH : 0);
    // A group is rendered after its tracks.
    if (atomic_exchange(&buses[track].route, route) != route) plan_update();
}

void daw_audio_set_output(uint32_t bus, uint32_t channel, uint32_t stereo) {
    if (!valid("output.set", bus, DAW_BUS_MASTER) || (channel && !valid("output.set", channel - 1 + (stereo ? 1 : 0), DAW_OUTS))) return;
    uint32_t out = channel ? channel | (stereo ? STEREO : 0) : 0;
    // It waits for the master there.
    if (atomic_exchange(&buses[bus].out, out) != out) plan_update();
}

void daw_audio_set_fx(uint32_t bus, const void *params) {
    if (!valid("fx.set", bus, DAW_BUSES)) return;
    uint32_t words[MAX_PARAM_WORDS];
    memcpy(words, params, param_words * 4);
    uint32_t was = buses_latency(bus);
    for (uint32_t i = 0; i < param_words; i++) atomic_store_explicit(&buses[bus].params[i], words[i], memory_order_relaxed);
    if (buses_latency(bus) != was) plan_update();
}

int32_t daw_audio_prepare_space(uint32_t bus) {
    if (!valid("fx.space", bus, DAW_BUSES)) return DAW_ERR_LIMIT;
    if (atomic_load(&buses[bus].space)) return 0;
    float *fresh = alloc_touched(daw_dsp_space(engine_rate()) * sizeof(float));
    if (!fresh) {
        daw_log("error", "fx.space", DAW_ERR_NO_MEMORY, "no room for the lines of the tuning, modulation, delay and reverb");
        return DAW_ERR_NO_MEMORY;
    }
    atomic_store_explicit(&buses[bus].space, fresh, memory_order_release);
    return 0;
}

void daw_audio_set_scope(uint32_t bus) {
    uint32_t wanted = bus < DAW_BUSES ? bus + 1 : 0;
    // Forgotten here, so that a bus chosen again does not begin with what it played long ago.
    if (atomic_exchange(&scope.wanted, wanted) != wanted) atomic_store(&scope.seen, 0);
}

uint64_t daw_audio_take_scope(float *before, size_t before_len, float *after, size_t after_len) {
    size_t n = before_len < after_len ? before_len : after_len;
    memset(before, 0, before_len * sizeof *before);
    memset(after, 0, after_len * sizeof *after);
    uint32_t wanted = GET(scope.wanted);
    if (!wanted || atomic_load_explicit(&scope.seen, memory_order_acquire) != wanted) return 0;
    uint64_t count = atomic_load_explicit(&scope.count, memory_order_acquire);
    uint64_t have = count < n ? count : n;
    if (have > SCOPE_MOST) have = SCOPE_MOST;
    for (uint64_t i = 0; i < have; i++) {
        before[n - have + i] = GET(scope.before[(count - have + i) % SCOPE_RING]);
        after[n - have + i] = GET(scope.after[(count - have + i) % SCOPE_RING]);
    }
    return count;
}

void daw_audio_take_levels(uint32_t meter, DawLevels *out) {
    *out = (DawLevels){0};
    if (!valid("levels.take", meter, DAW_BUSES)) return;
    Meter *m = &meters[meter];
    out->peak_l = atomic_exchange(&m->peak[0], 0.0f);
    out->peak_r = atomic_exchange(&m->peak[1], 0.0f);
    out->rms_l = GET(m->rms[0]);
    out->rms_r = GET(m->rms[1]);
    out->reduction_db = atomic_exchange(&m->reduction, 0.0f);
    out->pitch = atomic_exchange(&m->pitch, 0.0f);
    out->note = atomic_exchange(&m->note, 0.0f);
    out->gate_db = atomic_exchange(&m->gate, 0.0f);
    out->ess_db = atomic_exchange(&m->ess, 0.0f);
    for (int k = 0; k < 4; k++) out->bands_db[k] = atomic_exchange(&m->bands[k], 0.0f);
}
