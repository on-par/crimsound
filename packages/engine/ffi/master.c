// Behind the master's fader: the limiter, then the loudness meter, both in Blood. The meter's audio
// half fills blocks of 100 ms, which reach the UI thread through a ring.
#include "internal.h"
#include <math.h>
#include <pthread.h>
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

static struct {
    _Atomic bool on;
    _Atomic float gain;
    float blend, level; // audio thread only: how much of it is heard, and how loud
} reference = {.gain = 1};
#define COMPARE_GLIDE 0.004f // at 48 kHz: about 5 ms

static struct {
    pthread_t worker;
    bool begun;
    _Atomic int32_t state;
    char path[1024];
    Loudness found;
} measured = {.state = -1};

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

uint64_t master_limiter_bytes(void) { return sizes.limiter; }
uint64_t master_tap_bytes(void) { return sizes.loudness_tap; }
uint64_t master_stats_bytes(void) { return sizes.loudness_stats; }
uint64_t master_ear_bytes(void) { return sizes.sound_ear; }
uint64_t master_block_bytes(void) { return sizes.sound_block; }

static void read_settings(uint32_t *words) {
    for (uint32_t i = 0; i < sizes.limiter_params / 4; i++) words[i] = atomic_load_explicit(&settings[i], memory_order_relaxed);
}

uint32_t master_latency(void) {
    uint32_t words[MAX_LIMITER_WORDS] = {0}; // off, as long as the engine has not been told how many there are
    read_settings(words);
    return daw_limiter_latency(words, engine_rate());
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
        float cut = daw_limiter(limiter, words, engine_rate(), l + from, to - from, r + from, to - from);
        if (isnan(cut)) atomic_fetch_add_explicit(&faults, 1, memory_order_relaxed);
        else db = fmaxf(db, cut);
    }
    float seen = atomic_load_explicit(&reduction, memory_order_relaxed);
    while (db > seen && !atomic_compare_exchange_weak_explicit(&reduction, &seen, db, memory_order_relaxed, memory_order_relaxed)) {}
}

// Audio thread.
void master_listen(const float *l, const float *r, uint32_t n) {
    LoudnessBlock block;
    if (!daw_loudness_tap(tap, engine_rate(), l, n, r, n, &block)) return;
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
    *out = (DawMaster){now.momentary, now.short_term, now.integrated, now.true_peak, now.sample_peak, now.correlation, atomic_exchange(&reduction, 0.0f)};
}

void daw_audio_reset_loudness(void) {
    read_ring(false);
    memset(stats, 0, sizes.loudness_stats);
}

void daw_audio_set_reference(uint32_t on, float gain) {
    atomic_store(&reference.gain, gain);
    atomic_store(&reference.on, on != 0);
}

// Audio thread. The mix goes on beside it, and its meters with it.
void master_compare(const Clock *c, float *l, float *r, uint32_t n) {
    bool on = atomic_load_explicit(&reference.on, memory_order_relaxed);
    if (!on && reference.blend == 0) return;
    float gain = atomic_load_explicit(&reference.gain, memory_order_relaxed), other_l[CHUNK] = {0}, other_r[CHUNK] = {0};
    const float glide = share_at(COMPARE_GLIDE);
    if (reference.blend == 0) reference.level = gain;
    clips_mix(DAW_REFERENCE, c->pos, c->rolling, false, other_l, other_r, n);
    for (uint32_t i = 0; i < n; i++) {
        reference.blend += ((on ? 1 : 0) - reference.blend) * glide;
        reference.level += (gain - reference.level) * glide;
        l[i] += (other_l[i] * reference.level - l[i]) * reference.blend;
        r[i] += (other_r[i] * reference.level - r[i]) * reference.blend;
    }
    if (!on && reference.blend < 1e-4f) reference.blend = 0;
    if (on && reference.blend > 0.9999f) reference.blend = 1;
}

// At one rate, whatever the engine's, which may change meanwhile.
static int32_t measure_file(const char *path, Loudness *out) {
    enum { PIECE = 4096 };
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const uint8_t *)path, (CFIndex)strlen(path), false);
    ExtAudioFileRef file = NULL;
    OSStatus st = url ? ExtAudioFileOpenURL(url, &file) : kAudio_ParamError;
    if (url) CFRelease(url);
    AudioStreamBasicDescription src = {0};
    UInt32 size = sizeof src;
    if (st == noErr) st = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &src);
    uint32_t channels = src.mChannelsPerFrame > 1 ? 2 : 1;
    AudioStreamBasicDescription fmt = {
        .mSampleRate = DAW_SAMPLE_RATE, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4 * channels, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * channels, .mChannelsPerFrame = channels, .mBitsPerChannel = 32,
    };
    if (st == noErr) st = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
    void *ear = calloc(1, sizes.loudness_tap), *all = calloc(1, sizes.loudness_stats);
    if (st == noErr && (!ear || !all)) st = DAW_ERR_NO_MEMORY;
    while (st == noErr) {
        float samples[2 * PIECE], l[PIECE], r[PIECE];
        UInt32 n = PIECE;
        AudioBufferList list = {1, {{channels, n * 4 * channels, samples}}};
        st = ExtAudioFileRead(file, &n, &list);
        if (st != noErr || n == 0) break;
        for (uint32_t i = 0; i < n; i++) l[i] = samples[i * channels], r[i] = samples[i * channels + channels - 1];
        LoudnessBlock block;
        if (daw_loudness_tap(ear, DAW_SAMPLE_RATE, l, n, r, n, &block)) daw_loudness_add(all, &block);
    }
    if (st == noErr) {
        daw_loudness_end(ear, all, DAW_SAMPLE_RATE);
        daw_loudness_read(all, out);
    }
    free(ear);
    free(all);
    if (file) ExtAudioFileDispose(file);
    if (st != noErr) daw_log("error", "loudness.measure", st, path);
    return st;
}

static void *measure_work(void *ctx) {
    (void)ctx;
    atomic_store(&measured.state, measure_file(measured.path, &measured.found) == 0 ? 1 : -1);
    return NULL;
}

void master_wait_measured(void) {
    if (measured.begun) pthread_join(measured.worker, NULL);
    measured.begun = false;
}

int32_t daw_audio_measure_file(const uint8_t *path, size_t path_len) {
    master_wait_measured();
    if (path_len == 0 || path_len >= sizeof measured.path) return DAW_ERR_LIMIT;
    memcpy(measured.path, path, path_len);
    measured.path[path_len] = 0;
    atomic_store(&measured.state, 0);
    int err = pthread_create(&measured.worker, NULL, measure_work, NULL);
    measured.begun = err == 0;
    if (!err) return 0;
    atomic_store(&measured.state, -1);
    daw_log("error", "loudness.measure", err, "no thread to measure on");
    return err;
}

int32_t daw_audio_file_measured(DawMaster *out) {
    int32_t state = atomic_load(&measured.state);
    if (state == 1) *out = (DawMaster){measured.found.momentary, measured.found.short_term, measured.found.integrated, measured.found.true_peak, measured.found.sample_peak, measured.found.correlation, 0};
    return state;
}
