// Transport and metronome. `engine_render` runs on the audio thread: it takes no locks, allocates
// nothing and only exchanges atomics with the UI thread.
#include "internal.h"
#include <fenv.h>
#include <math.h>
#include <stdio.h>
#include <unistd.h>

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

// A click is a pure function of the playhead, so seeking and looping need no extra state.
void engine_add_click(uint64_t pos, float *l, float *r, uint32_t frames) {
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
    float l[CHUNK], r[CHUNK];
    buses_render(pos, rolling, rolling && atomic_load_explicit(&metronome, memory_order_relaxed), l, r, n);
    if (!out) return;
    for (uint32_t i = 0; i < n; i++) {
        out[2 * i] = fmaxf(-1, fminf(1, l[i]));
        out[2 * i + 1] = fmaxf(-1, fminf(1, r[i]));
    }
}

void engine_render(float *stereo, uint32_t frames, uint64_t host_time) {
    // Decaying filters and tails reach denormals, which are slow enough to miss a deadline.
    fenv_t before;
    fegetenv(&before);
    fesetenv(FE_DFL_DISABLE_DENORMS_ENV);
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
    midi_begin_block(pos, frames, host_time);
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = frames - done < CHUNK ? frames - done : CHUNK;
        if (looping && pos < to && to - pos < n) n = (uint32_t)(to - pos);
        midi_begin_chunk(done);
        render_chunk(pos, stereo ? stereo + 2 * done : NULL, n, rolling);
        done += n;
        if (rolling) pos += n;
        if (looping && pos == to) pos = from;
    }
    atomic_store(&position, pos);
    atomic_fetch_add(&epoch, 1);
    fesetenv(&before);
}

double engine_tempo(void) { return atomic_load_explicit(&tempo, memory_order_relaxed); }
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
uint64_t engine_take_length(void) {
    uint64_t from = engine_roll_frame(), to = atomic_load(&position);
    return engine_roll_host_time() != 0 && to > from ? to - from : 0;
}

void engine_begin_take(void) {
    atomic_store(&roll_host, 0);
    atomic_store(&recording, true);
    atomic_store(&playing, true);
}

void engine_end_take(void) {
    atomic_store(&playing, false);
    atomic_store(&recording, false);
}

int32_t daw_audio_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats, uint64_t synth_bytes, uint64_t synth_params_bytes) {
    int32_t st = midi_init(synth_bytes, synth_params_bytes);
    if (st == 0) st = buses_init(state_bytes, params_bytes, space_floats);
    if (st != 0) return st;
    midi_input_start();
    return output_start();
}

void daw_audio_shutdown(void) {
    atomic_store(&playing, false);
    daw_audio_input_close();
    daw_midi_type_stop();
    midi_input_stop();
    output_stop();
    plugins_free();
    midi_free();
    clips_clear();
    buses_free();
}

void daw_audio_poll(DawStatus *out) {
    output_watch();
    buses_report_faults();
    plugins_poll();
    midi_poll();
    int64_t seek = atomic_load(&seek_to);
    *out = (DawStatus){
        .position = seek >= 0 ? (uint64_t)seek : atomic_load(&position),
        .rec_start = atomic_load(&roll_frame),
        .rec_frames = input_take_open() ? input_take_frames() : engine_recording() ? engine_take_length() : 0,
        .output_status = output_status(),
        .playing = atomic_load(&playing),
        .recording = atomic_load(&recording),
        .input_open = input_is_open(),
        .midi_sources = midi_input_sources(),
    };
}

void daw_audio_play(void) { atomic_store(&playing, true); }
void daw_audio_stop(void) { atomic_store(&playing, false); }
void daw_audio_seek(uint64_t frame) { if (!engine_recording()) atomic_store(&seek_to, (int64_t)frame); }
void daw_audio_set_tempo(float bpm) { atomic_store(&tempo, fmaxf(20, fminf(400, bpm))); }
void daw_audio_set_metronome(uint32_t on) { atomic_store(&metronome, on != 0); }

void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end) {
    atomic_store(&loop_on, false);
    atomic_store(&loop_start, start);
    atomic_store(&loop_end, end);
    atomic_store(&loop_on, on != 0);
}
