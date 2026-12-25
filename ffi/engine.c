// Transport, mixer, metronome and meters. `engine_render` runs on the audio thread: it takes no
// locks, allocates nothing and only exchanges atomics with the UI thread.
#include "internal.h"
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHUNK 512
#define CHANNELS (DAW_MAX_TRACKS + 2)

typedef struct {
    _Atomic float gain, pan;
    _Atomic uint32_t mute, solo;
    float cur_l, cur_r; // audio thread only: gains being ramped
} Track;

typedef struct {
    _Atomic float peak[2], rms[2];
    float mean_sq[2]; // writer thread only
} Meter;

static Track tracks[DAW_MAX_TRACKS];
static Meter meters[CHANNELS];
static _Atomic float master_gain = 1.0f;
static float master_cur = 1.0f;

static _Atomic bool playing, metronome, loop_on, recording;
static _Atomic float tempo = 120.0f;
static _Atomic uint64_t position, loop_start, loop_end, epoch, roll_host, roll_frame;
static _Atomic int64_t seek_to = -1;

void daw_log(const char *level, const char *op, int32_t status, const char *detail) {
    uint32_t u = (uint32_t)status;
    char cc[5] = {(char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0};
    bool printable = true;
    for (int i = 0; i < 4; i++) printable = printable && cc[i] >= 32 && cc[i] < 127;
    fprintf(stderr, "[daw-audio] %s op=%s status=%d%s%s%s %s\n", level, op, status,
            printable ? " '" : "", printable ? cc : "", printable ? "'" : "", detail);
}

static void raise_peak(_Atomic float *slot, float v) {
    float seen = atomic_load_explicit(slot, memory_order_relaxed);
    while (v > seen && !atomic_compare_exchange_weak_explicit(slot, &seen, v, memory_order_relaxed, memory_order_relaxed)) {}
}

void engine_add_levels(uint32_t channel, const float *l, const float *r, uint32_t frames) {
    Meter *m = &meters[channel];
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

// A click is a pure function of the playhead, so seeking and looping need no extra state.
static void add_metronome(uint64_t pos, float *l, float *r, uint32_t frames) {
    double per_beat = DAW_SAMPLE_RATE * 60.0 / atomic_load_explicit(&tempo, memory_order_relaxed);
    for (uint32_t i = 0; i < frames; i++) {
        double at = (double)(pos + i);
        double beat = floor(at / per_beat);
        float t = (float)((at - beat * per_beat) / DAW_SAMPLE_RATE);
        if (t > 0.04f) continue;
        float hz = fmod(beat, 4.0) == 0.0 ? 1760.0f : 1175.0f;
        float v = 0.35f * sinf(2.0f * (float)M_PI * hz * t) * expf(-t * 110.0f);
        l[i] += v;
        r[i] += v;
    }
}

static void render_chunk(uint64_t pos, float *out, uint32_t n, bool rolling) {
    float mix_l[CHUNK] = {0}, mix_r[CHUNK] = {0}, l[CHUNK], r[CHUNK];
    bool any_solo = false;
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++)
        any_solo = any_solo || atomic_load_explicit(&tracks[t].solo, memory_order_relaxed);

    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        Track *tr = &tracks[t];
        memset(l, 0, n * sizeof *l);
        memset(r, 0, n * sizeof *r);
        if (rolling) clips_mix(t, pos, l, r, n);
        bool audible = !atomic_load_explicit(&tr->mute, memory_order_relaxed)
            && (!any_solo || atomic_load_explicit(&tr->solo, memory_order_relaxed));
        float gain = audible ? atomic_load_explicit(&tr->gain, memory_order_relaxed) : 0.0f;
        float pan = atomic_load_explicit(&tr->pan, memory_order_relaxed);
        // Balance law: unity in the centre, so a panned take never gets louder than it was.
        float step_l = (gain * fminf(1, 1 - pan) - tr->cur_l) / (float)n;
        float step_r = (gain * fminf(1, 1 + pan) - tr->cur_r) / (float)n;
        for (uint32_t i = 0; i < n; i++) {
            l[i] *= tr->cur_l += step_l;
            r[i] *= tr->cur_r += step_r;
            mix_l[i] += l[i];
            mix_r[i] += r[i];
        }
        engine_add_levels(t, l, r, n);
    }

    if (rolling && atomic_load_explicit(&metronome, memory_order_relaxed)) add_metronome(pos, mix_l, mix_r, n);
    float step = (atomic_load_explicit(&master_gain, memory_order_relaxed) - master_cur) / (float)n;
    for (uint32_t i = 0; i < n; i++) {
        master_cur += step;
        mix_l[i] *= master_cur;
        mix_r[i] *= master_cur;
    }
    engine_add_levels(DAW_METER_MASTER, mix_l, mix_r, n);
    if (!out) return;
    for (uint32_t i = 0; i < n; i++) {
        out[2 * i] = fmaxf(-1, fminf(1, mix_l[i]));
        out[2 * i + 1] = fmaxf(-1, fminf(1, mix_r[i]));
    }
}

void engine_render(float *stereo, uint32_t frames, uint64_t host_time) {
    int64_t seek = atomic_exchange(&seek_to, -1);
    uint64_t pos = seek >= 0 ? (uint64_t)seek : atomic_load(&position);
    bool rolling = atomic_load(&playing);
    bool rec = atomic_load(&recording);
    if (rolling && rec && atomic_load(&roll_host) == 0) {
        atomic_store(&roll_frame, pos);
        atomic_store(&roll_host, host_time);
    }
    uint64_t from = atomic_load(&loop_start), to = atomic_load(&loop_end);
    bool looping = rolling && !rec && atomic_load(&loop_on) && to > from;
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = frames - done < CHUNK ? frames - done : CHUNK;
        if (looping && pos < to && to - pos < n) n = (uint32_t)(to - pos);
        render_chunk(pos, stereo ? stereo + 2 * done : NULL, n, rolling);
        done += n;
        if (rolling) pos += n;
        if (looping && pos == to) pos = from;
    }
    atomic_store(&position, pos);
    atomic_fetch_add(&epoch, 1);
}

uint64_t engine_epoch(void) { return atomic_load(&epoch); }

void engine_wait_quiescent(void) {
    uint64_t start = engine_epoch();
    for (int i = 0; i < 500; i++) {
        if (engine_epoch() >= start + 2) return;
        usleep(1000);
    }
    daw_log("warn", "render.quiesce", 0, "renderer made no progress for 500 ms");
}

bool engine_recording(void) { return atomic_load(&recording); }
uint64_t engine_roll_host_time(void) { return atomic_load(&roll_host); }
uint64_t engine_roll_frame(void) { return atomic_load(&roll_frame); }

void engine_begin_take(void) {
    atomic_store(&roll_host, 0);
    atomic_store(&recording, true);
    atomic_store(&playing, true);
}

void engine_end_take(void) {
    atomic_store(&playing, false);
    atomic_store(&recording, false);
}

int32_t daw_audio_init(void) {
    for (int t = 0; t < DAW_MAX_TRACKS; t++) atomic_store(&tracks[t].gain, 1.0f);
    return output_start();
}

void daw_audio_shutdown(void) {
    atomic_store(&playing, false);
    daw_audio_input_close();
    output_stop();
    clips_clear();
}

void daw_audio_poll(DawStatus *out) {
    output_watch();
    int64_t seek = atomic_load(&seek_to);
    *out = (DawStatus){
        .position = seek >= 0 ? (uint64_t)seek : atomic_load(&position),
        .rec_start = atomic_load(&roll_frame),
        .rec_frames = input_take_frames(),
        .output_status = output_status(),
        .playing = atomic_load(&playing),
        .recording = atomic_load(&recording),
        .input_open = input_is_open(),
    };
}

void daw_audio_play(void) { atomic_store(&playing, true); }
void daw_audio_stop(void) { atomic_store(&playing, false); }
void daw_audio_seek(uint64_t frame) { if (!engine_recording()) atomic_store(&seek_to, (int64_t)frame); }
void daw_audio_set_tempo(float bpm) { atomic_store(&tempo, fmaxf(20, fminf(400, bpm))); }
void daw_audio_set_metronome(uint32_t on) { atomic_store(&metronome, on != 0); }
void daw_audio_set_master(float gain) { atomic_store(&master_gain, gain); }

void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end) {
    atomic_store(&loop_on, false);
    atomic_store(&loop_start, start);
    atomic_store(&loop_end, end);
    atomic_store(&loop_on, on != 0);
}

void daw_audio_set_track(uint32_t track, float gain, float pan, uint32_t mute, uint32_t solo) {
    if (track >= DAW_MAX_TRACKS) return daw_log("warn", "track.set", DAW_ERR_LIMIT, "no such track");
    atomic_store(&tracks[track].gain, gain);
    atomic_store(&tracks[track].pan, fmaxf(-1, fminf(1, pan)));
    atomic_store(&tracks[track].mute, mute);
    atomic_store(&tracks[track].solo, solo);
}

void daw_audio_take_levels(uint32_t channel, DawLevels *out) {
    *out = (DawLevels){0};
    if (channel >= CHANNELS) return daw_log("warn", "levels.take", DAW_ERR_LIMIT, "no such meter");
    Meter *m = &meters[channel];
    out->peak_l = atomic_exchange(&m->peak[0], 0.0f);
    out->peak_r = atomic_exchange(&m->peak[1], 0.0f);
    out->rms_l = atomic_load(&m->rms[0]);
    out->rms_r = atomic_load(&m->rms[1]);
}
