// Stands in for files.m, speech.m and player.m in `blood test`, which runs on the Mac, where there is no UIKit. Nothing is heard: the
// tests ask for the engine's sound themselves, and measure it.
#include "player.h"
#include "speech.h"
#include "../../../packages/engine/ffi/internal.h"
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
        engine_render(out, engine_rolling() ? 0 : 512, AudioGetCurrentHostTime());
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
int32_t output_status(void) { return 0; }
int32_t crimsound_player_play(void) { daw_audio_play(); return 0; }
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

// A plugin that is late, as real ones are, and changes the level. `frames` 0 and `gain` 1 take it away.
static _Atomic uint32_t late[DAW_BUSES][SLOTS];
static _Atomic float louder[DAW_BUSES][SLOTS]; // 0 means 1

void crimsound_test_plugin(uint32_t bus, uint32_t slot, uint32_t frames, float gain) {
    atomic_store(&late[bus][slot], frames);
    atomic_store(&louder[bus][slot], gain);
    plan_update();
}

uint32_t plugins_latency(uint32_t bus, uint32_t slot) { return atomic_load(&late[bus][slot]); }

void plugins_run(uint32_t bus, const Clock *c, uint32_t lag, const Autos *autos, float *l, float *r, uint32_t n) {
    (void)c, (void)lag, (void)autos;
    const Plan *plan = plan_now();
    for (uint32_t s = 0; s < DAW_INSERTS; s++) {
        line_run(&dry_lines[bus][s], plan->slots[bus][s], l, r, n);
        float gain = atomic_load(&louder[bus][s]);
        for (uint32_t i = 0; gain != 0 && i < n; i++) l[i] *= gain, r[i] *= gain;
    }
}

// Waits for a bounce to end. 0 if its files are there.
int32_t crimsound_test_bounced(void) {
    for (int i = 0; i < 20000; i++) {
        DawBounce now;
        bounce_poll();
        daw_bounce_status(&now);
        if (now.state != DAW_BOUNCE_RUNNING) return now.state == DAW_BOUNCE_DONE ? 0 : -1;
        usleep(1000);
    }
    return -1;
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
