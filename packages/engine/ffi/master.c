// Behind the master's fader: the limiter, then the loudness meter, both in Blood. The meter's audio
// half fills blocks of 100 ms, which reach the UI thread through a ring.
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_LIMITER_WORDS 16
#define RING 256 // a power of two; blocks, so 25 seconds

static void *limiter, *tap; // audio thread only
static void *stats;         // UI thread only
static DawSizes sizes;
static _Atomic uint32_t settings[MAX_LIMITER_WORDS];
static _Atomic float reduction;
static _Atomic uint32_t faults;

static LoudnessBlock ring[RING];
static _Atomic uint32_t head, tail, lost;

int32_t master_init(const DawSizes *s) {
    if (s->limiter_params > sizeof settings || s->limiter_params % 4 != 0) {
        daw_log("error", "master.init", DAW_ERR_LIMIT, "limiter settings do not fit MAX_LIMITER_WORDS");
        return DAW_ERR_LIMIT;
    }
    sizes = *s;
    limiter = alloc_touched(s->limiter);
    tap = alloc_touched(s->loudness_tap);
    stats = calloc(1, s->loudness_stats);
    if (limiter && tap && stats) return 0;
    daw_log("error", "master.init", DAW_ERR_NO_MEMORY, "no room for the limiter and the loudness meter");
    master_free();
    return DAW_ERR_NO_MEMORY;
}

void master_free(void) {
    free(limiter);
    free(tap);
    free(stats);
    limiter = tap = stats = NULL;
}

void master_reset(void) {
    memset(limiter, 0, sizes.limiter);
    memset(tap, 0, sizes.loudness_tap);
}

uint64_t master_tap_bytes(void) { return sizes.loudness_tap; }
uint64_t master_stats_bytes(void) { return sizes.loudness_stats; }
uint64_t master_ear_bytes(void) { return sizes.sound_ear; }
uint64_t master_block_bytes(void) { return sizes.sound_block; }

static void read_settings(uint32_t *words) {
    for (uint32_t i = 0; i < sizes.limiter_params / 4; i++) words[i] = atomic_load_explicit(&settings[i], memory_order_relaxed);
}

uint32_t master_latency(void) {
    uint32_t words[MAX_LIMITER_WORDS];
    read_settings(words);
    return daw_limiter_latency(words);
}

void daw_audio_set_limiter(const void *params) {
    uint32_t words[MAX_LIMITER_WORDS];
    memcpy(words, params, sizes.limiter_params);
    for (uint32_t i = 0; i < sizes.limiter_params / 4; i++) atomic_store_explicit(&settings[i], words[i], memory_order_relaxed);
    plan_update();
}

// Audio thread.
void master_limit(const PluginTime *now, float *l, float *r, uint32_t n) {
    uint32_t words[MAX_LIMITER_WORDS];
    read_settings(words);
    const Autos *a = now->autos && now->autos->kinds & 1u << DAW_AUTO_LIMITER ? now->autos : NULL;
    float db = 0;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_LIMITER || lane->param >= sizes.limiter_params / 4) continue;
            float value = daw_auto_value(DAW_AUTO_LIMITER, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            memcpy(&words[lane->param], &value, sizeof value);
        }
        float cut = daw_limiter(limiter, words, l + from, to - from, r + from, to - from);
        if (isnan(cut)) atomic_fetch_add_explicit(&faults, 1, memory_order_relaxed);
        else db = fmaxf(db, cut);
    }
    float seen = atomic_load_explicit(&reduction, memory_order_relaxed);
    while (db > seen && !atomic_compare_exchange_weak_explicit(&reduction, &seen, db, memory_order_relaxed, memory_order_relaxed)) {}
}

// Audio thread.
void master_listen(const float *l, const float *r, uint32_t n) {
    LoudnessBlock block;
    if (!daw_loudness_tap(tap, l, n, r, n, &block)) return;
    uint32_t at = atomic_load_explicit(&head, memory_order_relaxed);
    if (at - atomic_load_explicit(&tail, memory_order_acquire) == RING) {
        atomic_fetch_add_explicit(&lost, 1, memory_order_relaxed);
        return;
    }
    ring[at % RING] = block;
    atomic_store_explicit(&head, at + 1, memory_order_release);
}

static void read_ring(bool count) {
    uint32_t at = atomic_load_explicit(&tail, memory_order_relaxed), end = atomic_load_explicit(&head, memory_order_acquire);
    for (; at != end; at++)
        if (count) daw_loudness_add(stats, &ring[at % RING]);
    atomic_store_explicit(&tail, at, memory_order_release);
}

void master_poll(void) {
    read_ring(true);
    uint32_t missed = atomic_exchange(&lost, 0);
    if (missed) diag_add(DIAG_LOUDNESS, missed);
    if (missed) daw_log("warn", "loudness.read", (int32_t)missed, "blocks of 100 ms were not measured: the UI fell behind");
    static bool logged;
    bool faulted = atomic_exchange(&faults, 0) != 0;
    if (faulted && !logged) daw_log("warn", "master.limit", DAW_ERR_NOT_FINITE, "the master carried non-finite audio: it was silenced and the limiter reset");
    logged = faulted;
}

void daw_audio_take_master(DawMaster *out) {
    Loudness now;
    daw_loudness_read(stats, &now);
    *out = (DawMaster){now.momentary, now.short_term, now.integrated, now.true_peak, now.sample_peak, atomic_exchange(&reduction, 0.0f)};
}

void daw_audio_reset_loudness(void) {
    read_ring(false);
    memset(stats, 0, sizes.loudness_stats);
}
