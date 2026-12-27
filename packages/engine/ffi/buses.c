// The mixer. Every track, aux return and the master is one Bus: rack (in Blood), plugin
// inserts, sends, fader, meter.
//
//   clips, input, instrument -> rack -> inserts -> wait -> gate -+-> pre-fader sends
//                                                         +-> fader, pan -+-> post-fader sends
//                                                                         +-> wait -> master
//   sends -> rack -> inserts -> fader, pan -> wait -> master
//   master -> rack -> inserts -> fader -> limiter -> loudness -> output
//
// The waits make up for what racks and plugins delay on the paths beside them (delays.c).
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_PARAM_WORDS 64

typedef struct {
    _Atomic float gain, pan;
    _Atomic uint32_t mute, solo;
    _Atomic float send_gain[DAW_MAX_AUX];
    _Atomic uint32_t send_pre[DAW_MAX_AUX];
    _Atomic uint32_t params[MAX_PARAM_WORDS]; // settings glide one by one, so a torn update is harmless
    _Atomic(float *) space;                   // published once, freed at shutdown
    _Atomic uint32_t faults;
    bool fault_logged; // UI thread only
    // Audio thread only: the rack's state and the gains being ramped.
    void *state;
    float cur_open, cur_l, cur_r, cur_direct;
    float cur_pre[DAW_MAX_AUX], cur_post[DAW_MAX_AUX];
} Bus;

typedef struct {
    _Atomic float peak[2], rms[2], reduction, pitch, note;
    float mean_sq[2]; // writer thread only
} Meter;

static Bus buses[DAW_BUSES];
static Meter meters[DAW_BUSES];
static uint32_t param_words;
static uint64_t space_len, strip_bytes;
static void *nobodys; // rack state for `buses_greet`
static _Atomic bool hush;

#define GET(x) atomic_load_explicit(&(x), memory_order_relaxed)

static void raise_peak(_Atomic float *slot, float v) {
    float seen = GET(*slot);
    while (v > seen && !atomic_compare_exchange_weak_explicit(slot, &seen, v, memory_order_relaxed, memory_order_relaxed)) {}
}

void buses_add_levels(uint32_t meter, const float *l, const float *r, uint32_t frames) {
    Meter *m = &meters[meter];
    const float *side[2] = {l, r};
    float smooth = 1.0f - expf(-(float)frames / (0.1f * DAW_SAMPLE_RATE));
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
#define RAMP 64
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

// `lag` is how late the audio already is.
static void run_rack(uint32_t bus, const Clock *c, uint32_t lag, const Autos *autos, float *l, float *r, uint32_t n) {
    Bus *b = &buses[bus];
    const PluginTime then = time_behind(c, lag, autos), *now = &then;
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(b->params[i]);
    float *space = atomic_load_explicit(&b->space, memory_order_acquire);
    const Autos *a = now->autos && now->autos->kinds & 1u << DAW_AUTO_FX ? now->autos : NULL;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_FX || lane->param >= param_words) continue;
            float value = daw_auto_value(DAW_AUTO_FX, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            memcpy(&params[lane->param], &value, sizeof value);
        }
        float reduction = daw_dsp_strip(b->state, params, (float)now->tempo, space, space ? space_len : 0, l + from, to - from, r + from, to - from);
        if (isnan(reduction)) atomic_fetch_add_explicit(&b->faults, 1, memory_order_relaxed);
        else raise_peak(&meters[bus].reduction, reduction);
    }
    float pitch, note;
    daw_dsp_pitch(b->state, &pitch, &note);
    atomic_store_explicit(&meters[bus].pitch, pitch, memory_order_relaxed);
    atomic_store_explicit(&meters[bus].note, note, memory_order_relaxed);
    plugins_run(bus, c, lag + plan_now()->racks[bus], autos, l, r, n);
}

// Blood keeps something per thread, which is allocated on its first use there. The device's thread does
// that here, on its first callback, which is silent, instead of in the middle of a block.
void buses_greet(void) {
    float l[1] = {0}, r[1] = {0};
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(buses[DAW_BUS_MASTER].params[i]);
    if (nobodys) daw_dsp_strip(nobodys, params, 120, NULL, 0, l, 1, r, 1);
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

float buses_master_gain(void) { return GET(buses[DAW_BUS_MASTER].gain); }

// Without its space a rack does not tune, so it delays nothing.
uint32_t buses_latency(uint32_t bus) {
    if (!atomic_load(&buses[bus].space)) return 0;
    uint32_t params[MAX_PARAM_WORDS];
    for (uint32_t i = 0; i < param_words; i++) params[i] = GET(buses[bus].params[i]);
    return daw_dsp_latency(params);
}

// How late the signal is behind a bus's inserts, if it was `lag` late before them.
static uint32_t after_slots(const Plan *plan, uint32_t bus, uint32_t lag) {
    lag += plan->racks[bus];
    for (uint32_t s = 0; s < DAW_INSERTS; s++) lag += plan->slots[bus][s];
    return lag;
}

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

void buses_render(const Clock *c, bool click, const Taps *taps, float *mix_l, float *mix_r, uint32_t n) {
    float l[CHUNK], r[CHUNK], aux_l[DAW_MAX_AUX][CHUNK] = {{0}}, aux_r[DAW_MAX_AUX][CHUNK] = {{0}};
    memset(mix_l, 0, n * sizeof *mix_l);
    memset(mix_r, 0, n * sizeof *mix_r);
    if (atomic_exchange_explicit(&hush, false, memory_order_relaxed))
        for (int i = 0; i < DAW_BUSES; i++) memset(buses[i].state, 0, strip_bytes);
    plugins_begin_chunk();
    const Plan *plan = plan_now();
    // A soloed track keeps its returns audible. A soloed return keeps its tracks feeding it, but
    // takes their direct sound away.
    bool track_solo = any_solo(0, DAW_MAX_TRACKS), aux_solo = any_solo(DAW_BUS_AUX, DAW_MAX_AUX);

    if (!c->offline) monitor_begin(c, n);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        Bus *b = &buses[t];
        memset(l, 0, n * sizeof *l);
        memset(r, 0, n * sizeof *r);
        const Autos *autos = autos_of(t);
        PluginTime now = time_behind(c, 0, autos);
        clips_mix(t, c->pos, c->rolling, c->offline, l, r, n);
        if (!c->offline) monitor_mix(t, c, l, r, n);
        midi_render(t, &now, GET(b->mute), l, r, n);
        run_rack(t, c, plan->slots[t][DAW_INSTRUMENT_SLOT], autos, l, r, n);
        line_run(&pad_lines[t], plan->pads[t], l, r, n);
        now = time_behind(c, plan->tracks, autos);
        bool solo = GET(b->solo), open = !GET(b->mute) && (!track_solo || solo);
        scale_ramped(r, &(float){b->cur_open}, open, n);
        scale_ramped(l, &b->cur_open, open, n);
        run_strip(b, &now, l, r, aux_l, aux_r, n);
        add_ramped(mix_l, mix_r, l, r, &b->cur_direct, !aux_solo || solo, n);
        buses_add_levels(t, l, r, n);
        tap(taps, t, l, r, n);
    }
    line_run(&direct_line, plan->direct, mix_l, mix_r, n);

    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) {
        uint32_t bus = DAW_BUS_AUX + a;
        Bus *b = &buses[bus];
        const Autos *autos = autos_of(bus);
        run_rack(bus, c, plan->tracks, autos, aux_l[a], aux_r[a], n);
        bool audible = !GET(b->mute) && (!aux_solo || GET(b->solo));
        scale_ramped(aux_r[a], &(float){b->cur_open}, audible, n);
        scale_ramped(aux_l[a], &b->cur_open, audible, n);
        PluginTime now = time_behind(c, after_slots(plan, bus, plan->tracks), autos);
        run_strip(b, &now, aux_l[a], aux_r[a], NULL, NULL, n);
        line_run(&pad_lines[bus], plan->pads[bus], aux_l[a], aux_r[a], n);
        add_ramped(mix_l, mix_r, aux_l[a], aux_r[a], &b->cur_direct, 1, n);
        buses_add_levels(bus, aux_l[a], aux_r[a], n);
        tap(taps, bus, aux_l[a], aux_r[a], n);
    }

    Bus *master = &buses[DAW_BUS_MASTER];
    const Autos *autos = autos_of(DAW_BUS_MASTER);
    run_rack(DAW_BUS_MASTER, c, plan->returns, autos, mix_l, mix_r, n);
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

int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats) {
    if (params_bytes > sizeof buses[0].params || params_bytes % 4 != 0) {
        daw_log("error", "buses.init", DAW_ERR_LIMIT, "rack settings do not fit MAX_PARAM_WORDS");
        return DAW_ERR_LIMIT;
    }
    param_words = (uint32_t)(params_bytes / 4);
    space_len = space_floats;
    strip_bytes = state_bytes;
    nobodys = alloc_touched(state_bytes); // without it that happens a little later, no more
    for (int i = 0; i < DAW_BUSES; i++) {
        atomic_store(&buses[i].gain, 1.0f);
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
    for (int i = 0; i < DAW_BUSES; i++) {
        free(buses[i].state);
        buses[i].state = NULL;
        free(atomic_exchange(&buses[i].space, NULL));
    }
}

// The delay and reverb lines keep their contents: a zeroed state never reads what it did not write.
void buses_reset(void) {
    for (int i = 0; i < DAW_BUSES; i++) {
        Bus *b = &buses[i];
        memset(b->state, 0, strip_bytes);
        b->cur_open = b->cur_l = b->cur_r = b->cur_direct = 0;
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

void daw_audio_set_send(uint32_t track, uint32_t aux, float gain, uint32_t pre) {
    if (!valid("send.set", track, DAW_MAX_TRACKS) || !valid("send.set", aux, DAW_MAX_AUX)) return;
    atomic_store(&buses[track].send_gain[aux], gain);
    atomic_store(&buses[track].send_pre[aux], pre);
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
    float *fresh = alloc_touched(space_len * sizeof(float));
    if (!fresh) {
        daw_log("error", "fx.space", DAW_ERR_NO_MEMORY, "no room for the lines of the tuning, delay and reverb");
        return DAW_ERR_NO_MEMORY;
    }
    atomic_store_explicit(&buses[bus].space, fresh, memory_order_release);
    return 0;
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
}
