// Stands in for files.m, speech.m and player.m in `blood test`, which runs on the Mac, where there is no UIKit. Nothing is heard: the
// tests ask for the engine's sound themselves, and measure it.
#include "player.h"
#include "speech.h"
#include "../../../packages/engine/ffi/internal.h"
#include "../../../packages/engine/ffi/input.h"
#include "../../../packages/engine/ffi/host_time.h"
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

void crimsound_files_wish(uint32_t what, const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    (void)what; (void)a; (void)a_len; (void)b; (void)b_len;
}

void crimsound_speech_start(const uint8_t *terms, size_t len) { (void)terms; (void)len; }
void crimsound_speech_stop(void) {}
void crimsound_speech_cancel(void) {}
int32_t crimsound_speech_state(int32_t *why, float *peak) { *why = 0; *peak = 0; return SPEECH_IDLE; }
int64_t crimsound_speech_text(uint8_t *out, size_t cap) { (void)out; (void)cap; return 0; }
uint64_t crimsound_speech_clock(void) { return 0; }
uint32_t crimsound_speech_random(void) { return 0; }

// Only one thread may render at a time.
static pthread_mutex_t turn = PTHREAD_MUTEX_INITIALIZER;
static bool started;

// Without it the engine never lets go of anything. Like an open device, it renders on after a stop. While the
// transport runs, time only moves in crimsound_test_render.
static void *idle(void *ctx) {
    (void)ctx;
    buses_greet();
    for (;;) {
        pthread_mutex_lock(&turn);
        float out[1024];
        // A take in crimsound_test_take has a time of its own.
        if (!engine_take_open() || !engine_rolling()) engine_render(out, engine_rolling() ? 0 : 512, AudioGetCurrentHostTime());
        pthread_mutex_unlock(&turn);
        usleep(1000);
    }
    return NULL;
}

int32_t output_start(void) {
    pthread_t idler;
    int err = started ? 0 : pthread_create(&idler, NULL, idle, NULL);
    started = err == 0;
    return err;
}

void output_stop(void) {}
void output_watch(void) {}
void output_rate_changed(void) {}
int32_t output_status(void) { return 0; }
// Not while `idle` renders, which has seen the transport stand still and would move it on by a block.
int32_t crimsound_player_play(void) {
    pthread_mutex_lock(&turn);
    daw_audio_play();
    pthread_mutex_unlock(&turn);
    return 0;
}
uint32_t crimsound_player_aloud(void) { return 1; }
float crimsound_player_mic_peak(void) { return 0; }

// A microphone, for ../src/record/record_tests.blood: `refusal` is why it cannot be used.
static Input *mic;
static int32_t refusal;
static uint64_t mic_frames, mic_since;
static char takes[1024];

static uint64_t host_after(uint64_t since, uint64_t frames) { return since + AudioConvertNanosToHostTime(frames * 1000000000 / engine_rate()); }

// It hears 0.25 from its frame `from` on, and silence before.
static void mic_hear(uint64_t from) {
    float block[512];
    for (int i = 0; i < 512; i++) block[i] = mic_frames + i >= from ? 0.25f : 0;
    AudioBufferList list = {1, {{1, sizeof block, block}}};
    AudioTimeStamp ts = {.mSampleTime = (double)mic_frames, .mHostTime = host_after(mic_since, mic_frames), .mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid};
    input_deliver(mic, &list, &ts);
    mic_frames += 512;
}

Input *input_now(void) { return mic; }
int32_t input_ready(void) { return refusal; }
bool input_shares_clock(const Input *in) { (void)in; return true; }
void input_start(void) {}
void input_stop(void) {}
void input_poll(void) {}
bool input_is_open(void) { return mic != NULL; }
int32_t input_status(void) { return 0; }

void crimsound_test_mic(int32_t why, const uint8_t *folder, size_t len) {
    refusal = why;
    snprintf(takes, sizeof takes, "%.*s", (int)len, (const char *)folder);
}

int32_t crimsound_player_record(void) {
    if (refusal) return refusal;
    daw_audio_stop();
    mic = input_new(engine_rate(), 1, 512, 0);
    mic_since = AudioGetCurrentHostTime();
    mic_frames = 0;
    mic_hear(UINT64_MAX);
    return daw_audio_record_start(false);
}

void crimsound_player_record_end(void) { input_free(mic); mic = NULL; }

// How many frames of the microphone the recorder has not taken yet.
static uint64_t recorder_behind(void) {
    uint64_t kept = atomic_load(&mic->kept), head = atomic_load(&mic->head);
    return kept < head ? head - kept : 0;
}

// Renders `blocks` while the microphone listens. It hears its tone from `from` frames after the first of them on, by
// the clock. `lost` takes the microphone away at the end.
void crimsound_test_take(uint32_t blocks, uint64_t from, uint32_t lost) {
    const uint32_t ahead = 8;
    float out[1024];
    uint64_t first = mic_frames;
    // The renderer is behind by as much, so the end of the take is in the ring when it stops.
    for (uint32_t i = 0; i < ahead; i++) mic_hear(first + from);
    for (uint32_t i = 0; i < blocks; i++) {
        pthread_mutex_lock(&turn);
        engine_render(out, 512, host_after(mic_since, first + i * 512));
        pthread_mutex_unlock(&turn);
        mic_hear(first + from);
        usleep(2000);
        // On a busy machine the recorder may be further behind than its input can hold.
        for (int ms = 0; ms < 10000 && recorder_behind() > engine_rate() / 2; ms++) usleep(1000);
    }
    if (lost) {
        record_fail(DAW_ERR_INPUT_LOST);
        daw_audio_stop();
    }
}

int64_t crimsound_files_take_path(const uint8_t *track, size_t track_len, uint8_t *out, size_t cap) {
    static int number;
    int n = snprintf((char *)out, cap, "%s/%.*s %d.wav", takes, (int)track_len, (const char *)track, ++number);
    return n < (int)cap ? n : -1;
}
void crimsound_files_take_kept(void) {}
int64_t crimsound_files_guide_path(const uint8_t *phrase, size_t phrase_len, uint8_t *out, size_t cap) {
    int n = snprintf((char *)out, cap, "packages/session/voice/%.*s.wav", (int)phrase_len, (const char *)phrase);
    return n < (int)cap && access((const char *)out, R_OK) == 0 ? n : -1;
}
int64_t crimsound_files_guide_copy_path(const uint8_t *file, size_t file_len, uint8_t *out, size_t cap) {
    int n = snprintf((char *)out, cap, "%s/%.*s", takes, (int)file_len, (const char *)file);
    return n < (int)cap ? n : -1;
}
void crimsound_player_set_end(uint64_t frame) { (void)frame; }
void crimsound_player_poll(DawStatus *out) { daw_audio_poll(out); }
int64_t crimsound_player_folder(uint8_t *out, size_t cap) { (void)out, (void)cap; return 0; }
int64_t crimsound_player_mix_path(const uint8_t *name, size_t name_len, uint8_t *out, size_t cap) { (void)name, (void)name_len, (void)out, (void)cap; return 0; }
int64_t crimsound_player_export(uint8_t *out, size_t cap) { (void)out, (void)cap; return 0; }

// For the tests, in ../src/player/joins_tests.blood and groups_tests.blood.

uint32_t crimsound_test_started(void) { return started; }

// Renders `blocks` of 512 frames, and gives the peak of the last one.
float crimsound_test_render(uint32_t blocks) {
    float out[1024] = {0}, peak = 0;
    pthread_mutex_lock(&turn);
    while (blocks--) engine_render(out, 512, AudioGetCurrentHostTime());
    pthread_mutex_unlock(&turn);
    for (int i = 0; i < 1024; i++) peak = fmaxf(peak, fabsf(out[i]));
    return peak;
}

// Renders blocks until `out` is full, and gives what the left channel played: as crimsound_test_read does of a file.
void crimsound_test_heard(float *out, size_t cap) {
    float block[1024];
    pthread_mutex_lock(&turn);
    for (size_t at = 0; at + 512 <= cap; at += 512) {
        engine_render(block, 512, AudioGetCurrentHostTime());
        for (size_t i = 0; i < 512; i++) out[at + i] = block[2 * i];
    }
    pthread_mutex_unlock(&turn);
}

// The same, and gives the quietest sample of all of them.
float crimsound_test_quietest(uint32_t blocks) {
    float out[1024], least = 1;
    pthread_mutex_lock(&turn);
    while (blocks--) {
        engine_render(out, 512, AudioGetCurrentHostTime());
        for (int i = 0; i < 1024; i++) least = fminf(least, fabsf(out[i]));
    }
    pthread_mutex_unlock(&turn);
    return least;
}

// Renders blocks for a device with 6 channels, the master on the first two. Gives the peak of each in the last block, and the most
// that the first and the fifth differ in any of them.
float crimsound_test_wide(uint32_t blocks, float *peaks, size_t count) {
    float out[6 * 512], most = 0;
    pthread_mutex_lock(&turn);
    while (blocks--) {
        engine_render_wide(out, 6, 0, 1, 512, AudioGetCurrentHostTime());
        for (int i = 0; i < 512; i++) most = fmaxf(most, fabsf(out[6 * i] - out[6 * i + 4]));
    }
    pthread_mutex_unlock(&turn);
    for (size_t c = 0; c < count; c++) {
        peaks[c] = 0;
        for (int i = 0; c < 6 && i < 512; i++) peaks[c] = fmaxf(peaks[c], fabsf(out[6 * i + (int)c]));
    }
    return most;
}

// A plugin that is late, as real ones are, and changes the level. `frames` 0 and `gain` 1 take it away.
static _Atomic uint32_t late[DAW_BUSES][SLOTS];
static _Atomic float louder[DAW_BUSES][SLOTS]; // 0 means 1

void crimsound_test_plugin(uint32_t bus, uint32_t slot, uint32_t frames, float gain) {
    atomic_store(&late[bus][slot], frames);
    atomic_store(&louder[bus][slot], gain);
    plan_update();
}

uint32_t plugins_latency(uint32_t bus, uint32_t slot) { return atomic_load(&late[bus][slot]); }

void plugins_run(uint32_t bus, uint32_t slot, const Clock *c, uint32_t lag, const Autos *autos, float *l, float *r, uint32_t n) {
    (void)c, (void)lag, (void)autos;
    line_run(&dry_lines[bus][slot], plan_now()->slots[bus][slot], l, r, n);
    float gain = atomic_load(&louder[bus][slot]);
    for (uint32_t i = 0; gain != 0 && i < n; i++) l[i] *= gain, r[i] *= gain;
}

// Waits for a bounce to end. 0 if its files are there.
int32_t crimsound_test_bounced(void) {
    for (int i = 0; i < 100000; i++) {
        DawBounce now;
        bounce_poll();
        daw_bounce_status(&now);
        if (now.state != DAW_BOUNCE_RUNNING) return now.state == DAW_BOUNCE_DONE ? 0 : -1;
        usleep(1000);
    }
    return -1;
}

// What hardware would be sent, for ../src/player/hardware_tests.blood. `frame` counts from where crimsound_test_render_on began.
typedef struct { int64_t frame; uint32_t track; uint8_t status, a, b, spare; } Sent;
static Sent sent[8192];
static uint32_t sent_count;
static uint64_t sent_since;
static uint32_t sent_rendered;

static void note_sent(uint32_t track, uint64_t host, uint8_t status, uint8_t a, uint8_t b) {
    int64_t frame = host < sent_since ? -1 : (int64_t)((AudioConvertHostTimeToNanos(host - sent_since) * (uint64_t)engine_rate() + 500000000) / 1000000000);
    if (sent_count < sizeof sent / sizeof *sent) sent[sent_count++] = (Sent){frame, track, status, a, b, 0};
}
void midi_out_send(uint32_t track, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b) { note_sent(track, host_time, status, a, b); }
void midi_out_control(uint32_t port, uint64_t host_time, uint8_t status, uint8_t number, uint8_t value) { note_sent(DAW_MAX_TRACKS + port, host_time, status, number, value); }
void midi_out_rest(uint32_t track) { note_sent(track, sent_since, 0, 0, 0); }

// Renders `blocks` as a device would that never wavers.
void crimsound_test_render_on(uint32_t blocks, uint32_t afresh) {
    float out[1024];
    pthread_mutex_lock(&turn);
    if (afresh) sent_since = AudioGetCurrentHostTime(), sent_rendered = sent_count = 0;
    for (; blocks--; sent_rendered += 512) engine_render(out, 512, host_after(sent_since, sent_rendered));
    pthread_mutex_unlock(&turn);
}

uint64_t crimsound_test_sent(Sent *out, size_t cap) {
    pthread_mutex_lock(&turn);
    uint32_t n = sent_count < cap ? sent_count : (uint32_t)cap;
    memcpy(out, sent, n * sizeof *out);
    sent_count = 0;
    pthread_mutex_unlock(&turn);
    return n;
}

// The left side of a stereo file of 16 or 24 bits that a bounce wrote. Gives the number of frames read.
int64_t crimsound_test_read(const uint8_t *path, size_t path_len, float *out, size_t cap) {
    char name[1024];
    snprintf(name, sizeof name, "%.*s", (int)path_len, (const char *)path);
    FILE *f = fopen(name, "rb");
    if (!f) return -1;
    struct { char id[4]; uint32_t size; } chunk;
    int64_t n = -1;
    uint16_t fmt[8] = {0};
    if (fseek(f, 12, SEEK_SET) == 0)
        while (fread(&chunk, sizeof chunk, 1, f) == 1) {
            if (memcmp(chunk.id, "fmt ", 4) == 0 && chunk.size >= sizeof fmt) {
                if (fread(fmt, sizeof fmt, 1, f) != 1) break;
                chunk.size -= sizeof fmt;
            }
            if (memcmp(chunk.id, "data", 4) != 0) {
                if (fseek(f, chunk.size + (chunk.size & 1), SEEK_CUR) != 0) break;
                continue;
            }
            uint8_t frame[6];
            for (n = 0; fmt[7] == 16 && (size_t)n < cap && fread(frame, 4, 1, f) == 1; n++) out[n] = (float)(int16_t)(frame[0] | frame[1] << 8) / 32768;
            for (; fmt[7] == 24 && (size_t)n < cap && fread(frame, sizeof frame, 1, f) == 1; n++)
                out[n] = (float)((int32_t)((uint32_t)frame[0] << 8 | (uint32_t)frame[1] << 16 | (uint32_t)frame[2] << 24) >> 8) / 8388608;
            break;
        }
    fclose(f);
    return n;
}

static int32_t write_wav(const uint8_t *path, size_t path_len, uint32_t frames, int16_t (*next)(void *), void *ctx) {
    char name[1024];
    snprintf(name, sizeof name, "%.*s", (int)path_len, (const char *)path);
    FILE *f = fopen(name, "wb");
    if (!f) return -1;
    struct { char riff[4]; uint32_t size; char wave[8]; uint32_t fmt; uint16_t kind, channels; uint32_t rate, bytes; uint16_t frame, bits; char data[4]; uint32_t len; } head =
        {{'R', 'I', 'F', 'F'}, 36 + frames * 2, {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '}, 16, 1, 1, 48000, 96000, 2, 16, {'d', 'a', 't', 'a'}, frames * 2};
    bool good = fwrite(&head, sizeof head, 1, f) == 1;
    while (good && frames--) {
        int16_t sample = next(ctx);
        good = fwrite(&sample, sizeof sample, 1, f) == 1;
    }
    return fclose(f) == 0 && good ? 0 : -1;
}

static int16_t level_next(void *ctx) { return (int16_t)lrintf(*(float *)ctx * 32767); }

// A mono WAV file at 48 kHz whose every sample is `level`.
int32_t crimsound_test_tone(const uint8_t *path, size_t path_len, float level, uint32_t frames) { return write_wav(path, path_len, frames, level_next, &level); }

static int16_t sine_next(void *ctx) {
    double *turn = ctx; // where it is, and how far a frame takes it
    turn[0] += turn[1];
    return (int16_t)lrint(sin(2 * M_PI * turn[0]) * 0.5 * 32767);
}

int32_t crimsound_test_sine(const uint8_t *path, size_t path_len, float hz, uint32_t frames) {
    double turn[2] = {0, (double)hz / DAW_SAMPLE_RATE};
    return write_wav(path, path_len, frames, sine_next, turn);
}

static int16_t noise_next(void *ctx) {
    uint32_t *seed = ctx;
    *seed = *seed * 1664525u + 1013904223u;
    return (int16_t)((int32_t)*seed >> 19);
}

// The same, of noise that is an eighth of full scale at most.
int32_t crimsound_test_noise(const uint8_t *path, size_t path_len, uint32_t seed, uint32_t frames) { return write_wav(path, path_len, frames, noise_next, &seed); }

// What the metronome adds from `from` on, on the left.
void crimsound_test_clicks(uint64_t from, float *out, size_t cap) {
    float r[512];
    for (size_t i = 0; i < cap; i += 512) engine_add_click(from + i, 1, out + i, (memset(r, 0, sizeof r), r), (uint32_t)(cap - i < 512 ? cap - i : 512));
}

// Those on the audio thread and its helpers so far.
uint32_t crimsound_test_allocations(void) { return diag_total(DIAG_ALLOCATIONS); }

double crimsound_test_bpm(uint64_t frame) { return tempo_at(frame, NULL); }
double crimsound_test_beat(uint64_t frame) {
    double beat;
    tempo_at(frame, &beat);
    return beat;
}
