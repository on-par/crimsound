// Transport, metronome and diagnostics. `engine_render` runs on the audio thread: it takes no locks,
// allocates nothing, makes no system calls and only exchanges atomics with the UI thread.
//
// Only one thread renders at a time: the device's, or a bounce's while the graph is detached.
#include "internal.h"
#include <CoreAudio/HostTime.h>
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static _Atomic bool playing, metronome, loop_on, recording;
static _Atomic float tempo = 120.0f;
static _Atomic uint64_t position, loop_start, loop_end, epoch, roll_host, roll_frame;
static _Atomic uint64_t cycle_start, cycle_end; // the loop as it was when the take began
static _Atomic int64_t seek_to = -1;
static _Atomic uint64_t heard; // the playhead less what the graph delays
static _Atomic uint64_t callbacks;
static _Atomic bool detached, rendering;
static _Atomic uint32_t block_frames;
static _Atomic float load; // of the busiest block since the last poll
static Clock live; // audio thread only

// One writer, its thread, and one reader, daw_audio_poll.
#define NOTES 64 // a power of two
static struct {
    _Atomic uint32_t head, tail, lost;
    struct { const char *level, *op, *detail; int32_t status; } items[NOTES];
} notes[NOTE_THREADS];

void daw_log(const char *level, const char *op, int32_t status, const char *detail) {
    uint32_t u = (uint32_t)status;
    char cc[5] = {(char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0};
    bool printable = true;
    for (int i = 0; i < 4; i++) printable = printable && cc[i] >= 32 && cc[i] < 127;
    fprintf(stderr, "[daw-audio] %s op=%s status=%d%s%s%s %s\n", level, op, status,
            printable ? " '" : "", printable ? cc : "", printable ? "'" : "", detail);
}

void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail) {
    uint32_t head = atomic_load_explicit(&notes[thread].head, memory_order_relaxed);
    if (head - atomic_load_explicit(&notes[thread].tail, memory_order_acquire) == NOTES) {
        atomic_fetch_add_explicit(&notes[thread].lost, 1, memory_order_relaxed);
        return;
    }
    notes[thread].items[head % NOTES].level = level;
    notes[thread].items[head % NOTES].op = op;
    notes[thread].items[head % NOTES].detail = detail;
    notes[thread].items[head % NOTES].status = status;
    atomic_store_explicit(&notes[thread].head, head + 1, memory_order_release);
}

static void write_notes(void) {
    for (int t = 0; t < NOTE_THREADS; t++) {
        uint32_t tail = atomic_load_explicit(&notes[t].tail, memory_order_relaxed), head = atomic_load_explicit(&notes[t].head, memory_order_acquire);
        for (; tail != head; tail++) daw_log(notes[t].items[tail % NOTES].level, notes[t].items[tail % NOTES].op, notes[t].items[tail % NOTES].status, notes[t].items[tail % NOTES].detail);
        atomic_store_explicit(&notes[t].tail, tail, memory_order_release);
        uint32_t lost = atomic_exchange(&notes[t].lost, 0);
        if (lost) daw_log("warn", "notes.write", (int32_t)lost, "this many lines from an audio thread were lost");
    }
}

// A click is a pure function of the playhead, so seeking and looping need no extra state.
void engine_add_click(uint64_t pos, float gain, float *l, float *r, uint32_t frames) {
    double per_beat = DAW_SAMPLE_RATE * 60.0 / atomic_load_explicit(&tempo, memory_order_relaxed);
    for (uint32_t i = 0; i < frames; i++) {
        double at = (double)(pos + i);
        double beat = floor(at / per_beat);
        float t = (float)((at - beat * per_beat) / DAW_SAMPLE_RATE);
        if (t > 0.04f) continue;
        float hz = fmod(beat, 4.0) == 0.0 ? 1760.0f : 1175.0f;
        float v = gain * 0.35f * sinf(2.0f * (float)M_PI * hz * t) * expf(-t * 110.0f);
        l[i] += v;
        r[i] += v;
    }
}

void clock_set(Clock *c, uint64_t pos, bool rolling) {
    if (pos == c->pos && rolling == c->rolling) return;
    c->was_pos = c->pos;
    c->was_rolling = c->rolling;
    c->pos = pos;
    c->rolling = rolling;
    c->since = 0;
}

void clock_advance(Clock *c, uint32_t n) {
    if (c->rolling) c->pos += n;
    c->since += n;
}

Clock clock_behind(const Clock *c, uint32_t lag) {
    Clock then = *c;
    uint64_t back = lag;
    if (lag > c->since) { // from before the jump
        back = lag - c->since;
        then.pos = c->was_pos;
        then.rolling = c->was_rolling;
    }
    if (then.rolling) then.pos -= back < then.pos ? back : then.pos;
    return then;
}

static void render_chunk(float *out, uint32_t n) {
    float l[CHUNK], r[CHUNK];
    buses_render(&live, atomic_load_explicit(&metronome, memory_order_relaxed), NULL, l, r, n);
    if (!out) return;
    for (uint32_t i = 0; i < n; i++) {
        out[2 * i] = fmaxf(-1, fminf(1, l[i]));
        out[2 * i + 1] = fmaxf(-1, fminf(1, r[i]));
    }
}

// Decaying filters and tails reach denormals, which are slow enough to miss a deadline, so they count
// as zero while a block renders. The bits are the ARM64 FPCR's FZ, and FZ16 for half precision.
#define FLUSH_TO_ZERO ((1ull << 24) | (1ull << 19))

void engine_render(float *stereo, uint32_t frames, uint64_t host_time) {
    atomic_fetch_add(&callbacks, 1);
    atomic_store(&rendering, true); // announced first, so engine_detach can tell when it is alone
    if (atomic_load(&detached)) {
        atomic_store(&rendering, false);
        if (stereo) memset(stereo, 0, frames * 2 * sizeof *stereo);
        return;
    }
    uint64_t begun = AudioGetCurrentHostTime(); // reads a register, no system call
    uint64_t fpcr = __builtin_arm_rsr64("fpcr");
    __builtin_arm_wsr64("fpcr", fpcr | FLUSH_TO_ZERO);
    uint32_t latency = plan_now()->total;
    int64_t seek = atomic_exchange(&seek_to, -1);
    uint64_t pos = seek >= 0 ? (uint64_t)seek : atomic_load(&position);
    bool rolling = atomic_load(&playing);
    bool rec = atomic_load(&recording);
    if (rolling && rec && atomic_load(&roll_host) == 0) {
        atomic_store(&roll_frame, pos);
        // The player follows what they hear, which is late by the graph's delay.
        atomic_store(&roll_host, host_time + AudioConvertNanosToHostTime((uint64_t)latency * 1000000 / (DAW_SAMPLE_RATE / 1000)));
    }
    uint64_t from = atomic_load(rec ? &cycle_start : &loop_start), to = atomic_load(rec ? &cycle_end : &loop_end);
    bool looping = rolling && (rec || atomic_load(&loop_on)) && to > from;
    midi_begin_block(pos, frames, host_time);
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = frames - done < CHUNK ? frames - done : CHUNK;
        if (looping && pos < to && to - pos < n) n = (uint32_t)(to - pos);
        midi_begin_chunk(done);
        clock_set(&live, pos, rolling);
        render_chunk(stereo ? stereo + 2 * done : NULL, n);
        clock_advance(&live, n);
        done += n;
        if (rolling) pos += n;
        if (looping && pos == to) pos = from;
    }
    atomic_store(&position, pos);
    atomic_store(&heard, rolling ? clock_behind(&live, latency).pos : pos);
    atomic_fetch_add(&epoch, 1);
    __builtin_arm_wsr64("fpcr", fpcr);
    if (frames) {
        float took = (float)AudioConvertHostTimeToNanos(AudioGetCurrentHostTime() - begun) * (DAW_SAMPLE_RATE / 1e9f) / (float)frames;
        if (took > atomic_load_explicit(&load, memory_order_relaxed)) atomic_store_explicit(&load, took, memory_order_relaxed);
        atomic_store_explicit(&block_frames, frames, memory_order_relaxed);
    }
    atomic_store(&rendering, false);
}

bool engine_detach(void) {
    atomic_store(&detached, true);
    for (int i = 0; i < 500; i++) {
        if (!atomic_load(&rendering)) return true;
        usleep(1000);
    }
    atomic_store(&detached, false);
    daw_log("warn", "render.detach", DAW_ERR_BUSY, "the renderer did not finish its block for 500 ms");
    return false;
}

void engine_attach(void) { atomic_store(&detached, false); }
bool engine_detached(void) { return atomic_load(&detached); }
uint64_t engine_callbacks(void) { return atomic_load(&callbacks); }

void engine_render_offline(Clock *c, const Taps *taps, float *l, float *r, uint32_t n) {
    uint64_t fpcr = __builtin_arm_rsr64("fpcr");
    __builtin_arm_wsr64("fpcr", fpcr | FLUSH_TO_ZERO);
    midi_begin_offline();
    buses_render(c, false, taps, l, r, n);
    clock_advance(c, n);
    atomic_fetch_add(&epoch, 1);
    __builtin_arm_wsr64("fpcr", fpcr);
}

double engine_tempo(void) { return atomic_load_explicit(&tempo, memory_order_relaxed); }
uint64_t engine_epoch(void) { return atomic_load(&epoch); }

uint64_t engine_position(void) { return atomic_load(&position); }

bool engine_cycle(uint64_t *from, uint64_t *to) {
    bool rec = atomic_load(&recording);
    *from = atomic_load(rec ? &cycle_start : &loop_start);
    *to = atomic_load(rec ? &cycle_end : &loop_end);
    return (rec || atomic_load(&loop_on)) && *to > *from;
}

bool engine_wait_quiescent(void) {
    uint64_t start = engine_epoch();
    for (int i = 0; i < 500; i++) {
        if (engine_epoch() >= start + 2) return true;
        usleep(1000);
    }
    daw_log("warn", "render.quiesce", 0, "renderer made no progress for 500 ms");
    return false;
}

bool engine_recording(void) { return atomic_load(&recording); }
uint64_t engine_roll_host_time(void) { return atomic_load(&roll_host); }
uint64_t engine_roll_frame(void) { return atomic_load(&roll_frame); }
uint64_t engine_take_length(void) {
    uint64_t from = engine_roll_frame(), to = atomic_load(&position);
    return engine_roll_host_time() != 0 && to > from ? to - from : 0;
}

void engine_begin_take(bool cycle) {
    uint64_t from = atomic_load(&loop_start), to = atomic_load(&loop_end);
    // A take that starts beyond the loop never reaches its end, so it runs on in one piece.
    int64_t seek = atomic_load(&seek_to);
    cycle = cycle && atomic_load(&loop_on) && to > from && (seek >= 0 ? (uint64_t)seek : atomic_load(&position)) < to;
    atomic_store(&cycle_start, cycle ? from : 0);
    atomic_store(&cycle_end, cycle ? to : 0);
    atomic_store(&roll_host, 0);
    atomic_store(&recording, true);
    atomic_store(&playing, true);
}

void engine_end_take(void) {
    atomic_store(&playing, false);
    atomic_store(&recording, false);
}

int32_t daw_audio_init(const DawSizes *sizes) {
    int32_t st = midi_init(sizes->synth, sizes->synth_params);
    if (st == 0) st = buses_init(sizes->strip, sizes->strip_params, sizes->space_floats);
    if (st == 0) st = master_init(sizes);
    if (st != 0) return st;
    midi_input_start();
    return output_start();
}

void daw_audio_shutdown(void) {
    atomic_store(&playing, false);
    bounce_stop();
    daw_audio_input_close();
    daw_midi_type_stop();
    midi_input_stop();
    output_stop();
    plugins_free();
    midi_free();
    autos_free();
    clips_free();
    buses_free();
    delays_free();
    master_free();
    write_notes();
}

void daw_audio_poll(DawStatus *out) {
    output_watch();
    write_notes();
    clips_poll();
    autos_poll();
    buses_report_faults();
    plugins_poll();
    plan_poll();
    midi_poll();
    master_poll();
    bounce_poll();
    int64_t seek = atomic_load(&seek_to);
    *out = (DawStatus){
        .position = seek >= 0 ? (uint64_t)seek : atomic_load(&heard),
        .rec_start = atomic_load(&roll_frame),
        .rec_frames = input_take_open() ? input_take_frames() : engine_recording() ? engine_take_length() : 0,
        .output_status = output_status(),
        .playing = atomic_load(&playing),
        .recording = atomic_load(&recording),
        .input_open = input_is_open(),
        .midi_sources = midi_input_sources(),
        .mouse_down = CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft),
        .cycle_from = engine_recording() ? atomic_load(&cycle_start) : 0,
        .cycle_to = engine_recording() ? atomic_load(&cycle_end) : 0,
        .now_ms = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000,
        .latency = plan_now()->total,
        .block = atomic_load(&block_frames),
        .load = atomic_exchange(&load, 0.0f),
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
