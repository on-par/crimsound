// Stands in for files.m, speech.m and player.m in `blood test`, which runs on the Mac, where there is no UIKit. Nothing is heard: the
// tests ask for the engine's sound themselves, and measure it.
#include "player.h"
#include "speech.h"
#include "../../../packages/engine/ffi/internal.h"
#include "../../../packages/engine/ffi/host_time.h"
#include <math.h>
#include <pthread.h>
#include <stdio.h>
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
int64_t crimsound_player_export(uint8_t *out, size_t cap) { (void)out, (void)cap; return 0; }

// For the tests, in ../src/player/joins_tests.blood.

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

// A mono WAV file at 48 kHz whose every sample is `level`.
int32_t crimsound_test_tone(const uint8_t *path, size_t path_len, float level, uint32_t frames) {
    char name[1024];
    snprintf(name, sizeof name, "%.*s", (int)path_len, (const char *)path);
    FILE *f = fopen(name, "wb");
    if (!f) return -1;
    struct { char riff[4]; uint32_t size; char wave[8]; uint32_t fmt; uint16_t kind, channels; uint32_t rate, bytes; uint16_t frame, bits; char data[4]; uint32_t len; } head =
        {{'R', 'I', 'F', 'F'}, 36 + frames * 2, {'W', 'A', 'V', 'E', 'f', 'm', 't', ' '}, 16, 1, 1, 48000, 96000, 2, 16, {'d', 'a', 't', 'a'}, frames * 2};
    int16_t sample = (int16_t)lrintf(level * 32767);
    bool good = fwrite(&head, sizeof head, 1, f) == 1;
    while (good && frames--) good = fwrite(&sample, sizeof sample, 1, f) == 1;
    return fclose(f) == 0 && good ? 0 : -1;
}
