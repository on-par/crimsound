// Shared between the shim's own files only.
#pragma once
#include "daw_audio.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdbool.h>

// One stderr line per event: operation, then the status as a number and, if printable, a FourCC.
void daw_log(const char *level, const char *op, int32_t status, const char *detail);

// engine.c
void engine_render(float *stereo, uint32_t frames, uint64_t host_time);
uint64_t engine_epoch(void);
void engine_wait_quiescent(void); // returns once no render can still see state unpublished before the call
bool engine_recording(void);
uint64_t engine_roll_host_time(void); // host time at which the take's first frame is heard, 0 until then
uint64_t engine_roll_frame(void);
void engine_begin_take(void);
void engine_end_take(void);
void engine_add_levels(uint32_t channel, const float *l, const float *r, uint32_t frames);

// clips.c
void clips_mix(uint32_t track, uint64_t pos, float *l, float *r, uint32_t frames); // real-time safe
// Takes ownership of `samples` on success.
int32_t clips_add(uint32_t track, uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out);
void clips_clear(void);
float clips_abs_peak(const float *samples, uint64_t count);
int32_t wav_write(const uint8_t *path, size_t path_len, const float *samples, uint64_t frames, uint32_t channels);

// output.c
int32_t output_start(void);
void output_stop(void);
void output_watch(void); // falls back to the software transport if the device stops calling us
int32_t output_status(void);

// input.m
bool input_is_open(void);
uint64_t input_take_frames(void);
