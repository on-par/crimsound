// The mixer. Every track, aux return and the master is one Bus: rack (in Blood), plugin
// inserts, sends, fader, meter.
//
//   clips, instrument -> rack -> inserts -> gate -+-> pre-fader sends
//                                                 +-> fader, pan -+-> post-fader sends
//                                                                 +-> master
//   sends -> rack -> inserts -> fader, pan -> master -> rack -> inserts -> fader -> output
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
    _Atomic float peak[2], rms[2], reduction;
    float mean_sq[2]; // writer thread only
} Meter;

static Bus buses[DAW_BUSES];
static Meter meters[DAW_BUSES + 1];
static uint32_t param_words;
static uint64_t space_len;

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

// Gains reach a new target within a stretch of frames, but no faster than over this many.
#define RAMP 64

static float ramp_step(float *cur, float target, uint32_t n) {
    float from = *cur, step = (target - from) / (float)(n > RAMP ? n : RAMP);
    *cur = n >= RAMP ? target : from + step * (float)n;
    return step;
}

// Adds a stereo signal to another one while its gain ramps from `*cur` to `target`.
static void add_ramped(float *to_l, float *to_r, const float *l, const float *r, float *cur, float target, uint32_t n) {
    float from = *cur, step = ramp_step(cur, target, n);
    if (from == 0 && target == 0) return;
    for (uint32_t i = 0; i < n; i++) {
        float g = from + step * (float)(i + 1);
        to_l[i] += l[i] * g;
        to_r[i] += r[i] * g;
    }
}

static void scale_ramped(float *x, float *cur, float target, uint32_t n) {
    float from = *cur, step = ramp_step(cur, target, n);
    for (uint32_t i = 0; i < n; i++) x[i] *= from + step * (float)(i + 1);
}

static void run_rack(uint32_t bus, const PluginTime *now, float *l, float *r, uint32_t n) {
    Bus *b = &buses[bus];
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
        float reduction = daw_dsp_strip(b->state, params, space, space ? space_len : 0, l + from, to - from, r + from, to - from);
        if (isnan(reduction)) atomic_fetch_add_explicit(&b->faults, 1, memory_order_relaxed);
        else raise_peak(&meters[bus].reduction, reduction);
    }
    plugins_run(bus, now, l, r, n);
}

static void run_fader(Bus *b, float gain, float pan, float *l, float *r, uint32_t n) {
    // Balance law: unity in the centre, so a panned take never gets louder than it was.
    scale_ramped(l, &b->cur_l, gain * fminf(1, 1 - pan), n);
    scale_ramped(r, &b->cur_r, gain * fminf(1, 1 + pan), n);
}

// A track's pre-fader sends, fader and post-fader sends, following its automation.
static void run_strip(Bus *b, const PluginTime *now, float *l, float *r, float aux_l[][CHUNK], float aux_r[][CHUNK], uint32_t n) {
    const uint32_t mine = 1u << DAW_AUTO_VOLUME | 1u << DAW_AUTO_PAN | 1u << DAW_AUTO_SEND;
    const Autos *a = now->autos && now->autos->kinds & mine ? now->autos : NULL;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        float gain = GET(b->gain), pan = GET(b->pan), send[DAW_MAX_AUX];
        for (int x = 0; x < DAW_MAX_AUX; x++) send[x] = GET(b->send_gain[x]);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (!(mine & 1u << lane->kind)) continue;
            float value = daw_auto_value(lane->kind, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            if (lane->kind == DAW_AUTO_VOLUME) gain = value;
            else if (lane->kind == DAW_AUTO_PAN) pan = value;
            else if (lane->param < DAW_MAX_AUX) send[lane->param] = value;
        }
        // Both taps ramp, so switching between them crossfades.
        uint32_t m = to - from;
        for (int x = 0; x < DAW_MAX_AUX; x++)
            add_ramped(aux_l[x] + from, aux_r[x] + from, l + from, r + from, &b->cur_pre[x], GET(b->send_pre[x]) ? send[x] : 0, m);
        run_fader(b, gain, pan, l + from, r + from, m);
        for (int x = 0; x < DAW_MAX_AUX; x++)
            add_ramped(aux_l[x] + from, aux_r[x] + from, l + from, r + from, &b->cur_post[x], GET(b->send_pre[x]) ? 0 : send[x], m);
    }
}

static bool any_solo(uint32_t from, uint32_t count) {
    for (uint32_t i = from; i < from + count; i++)
        if (GET(buses[i].solo)) return true;
    return false;
}

void buses_render(uint64_t pos, bool rolling, bool click, float *mix_l, float *mix_r, uint32_t n) {
    float l[CHUNK], r[CHUNK], aux_l[DAW_MAX_AUX][CHUNK] = {{0}}, aux_r[DAW_MAX_AUX][CHUNK] = {{0}};
    memset(mix_l, 0, n * sizeof *mix_l);
    memset(mix_r, 0, n * sizeof *mix_r);
    PluginTime now = {pos, rolling, engine_tempo(), NULL};
    // A soloed track keeps its returns audible. A soloed return keeps its tracks feeding it, but
    // takes their direct sound away.
    bool track_solo = any_solo(0, DAW_MAX_TRACKS), aux_solo = any_solo(DAW_BUS_AUX, DAW_MAX_AUX);

    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        Bus *b = &buses[t];
        memset(l, 0, n * sizeof *l);
        memset(r, 0, n * sizeof *r);
        now.autos = autos_of(t);
        clips_mix(t, pos, rolling, l, r, n);
        midi_render(t, &now, l, r, n);
        run_rack(t, &now, l, r, n);
        bool solo = GET(b->solo), open = !GET(b->mute) && (!track_solo || solo);
        scale_ramped(r, &(float){b->cur_open}, open, n);
        scale_ramped(l, &b->cur_open, open, n);
        run_strip(b, &now, l, r, aux_l, aux_r, n);
        add_ramped(mix_l, mix_r, l, r, &b->cur_direct, !aux_solo || solo, n);
        buses_add_levels(t, l, r, n);
    }
    now.autos = NULL;

    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) {
        uint32_t bus = DAW_BUS_AUX + a;
        Bus *b = &buses[bus];
        run_rack(bus, &now, aux_l[a], aux_r[a], n);
        bool audible = !GET(b->mute) && (!aux_solo || GET(b->solo));
        run_fader(b, audible ? GET(b->gain) : 0, GET(b->pan), aux_l[a], aux_r[a], n);
        add_ramped(mix_l, mix_r, aux_l[a], aux_r[a], &b->cur_direct, 1, n);
        buses_add_levels(bus, aux_l[a], aux_r[a], n);
    }

    Bus *master = &buses[DAW_BUS_MASTER];
    run_rack(DAW_BUS_MASTER, &now, mix_l, mix_r, n);
    if (click) engine_add_click(pos, mix_l, mix_r, n); // after the rack, so it never pumps the compressor
    run_fader(master, GET(master->gain), GET(master->pan), mix_l, mix_r, n);
    buses_add_levels(DAW_BUS_MASTER, mix_l, mix_r, n);
}

int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats) {
    if (params_bytes > sizeof buses[0].params || params_bytes % 4 != 0) {
        daw_log("error", "buses.init", DAW_ERR_LIMIT, "rack settings do not fit MAX_PARAM_WORDS");
        return DAW_ERR_LIMIT;
    }
    param_words = (uint32_t)(params_bytes / 4);
    space_len = space_floats;
    for (int i = 0; i < DAW_BUSES; i++) {
        atomic_store(&buses[i].gain, 1.0f);
        buses[i].state = calloc(1, state_bytes);
        if (!buses[i].state) {
            daw_log("error", "buses.init", DAW_ERR_NO_MEMORY, "no room for rack state");
            buses_free();
            return DAW_ERR_NO_MEMORY;
        }
    }
    return 0;
}

void buses_free(void) {
    for (int i = 0; i < DAW_BUSES; i++) {
        free(buses[i].state);
        buses[i].state = NULL;
        free(atomic_exchange(&buses[i].space, NULL));
    }
}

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
    for (uint32_t i = 0; i < param_words; i++) atomic_store_explicit(&buses[bus].params[i], words[i], memory_order_relaxed);
}

int32_t daw_audio_prepare_space(uint32_t bus) {
    if (!valid("fx.space", bus, DAW_BUSES)) return DAW_ERR_LIMIT;
    if (atomic_load(&buses[bus].space)) return 0;
    float *fresh = malloc(space_len * sizeof(float));
    if (!fresh) {
        daw_log("error", "fx.space", DAW_ERR_NO_MEMORY, "no room for delay and reverb lines");
        return DAW_ERR_NO_MEMORY;
    }
    memset(fresh, 0, space_len * sizeof(float)); // written, not calloc'd: the audio thread must not page-fault
    atomic_store_explicit(&buses[bus].space, fresh, memory_order_release);
    return 0;
}

void daw_audio_take_levels(uint32_t meter, DawLevels *out) {
    *out = (DawLevels){0};
    if (!valid("levels.take", meter, DAW_BUSES + 1)) return;
    Meter *m = &meters[meter];
    out->peak_l = atomic_exchange(&m->peak[0], 0.0f);
    out->peak_r = atomic_exchange(&m->peak[1], 0.0f);
    out->rms_l = GET(m->rms[0]);
    out->rms_r = GET(m->rms[1]);
    out->reduction_db = atomic_exchange(&m->reduction, 0.0f);
}
