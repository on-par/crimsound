// Shared between the shim's own files only.
#pragma once
#include "daw_audio.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdbool.h>

// One stderr line per event: operation, then the status as a number and, if printable, a FourCC.
void daw_log(const char *level, const char *op, int32_t status, const char *detail);

// src/dsp.blood, called on the audio thread. `space` may be NULL with `space_len` 0.
float daw_dsp_strip(void *state, const void *params, float *space, size_t space_len,
                    float *l, size_t l_len, float *r, size_t r_len);

// One MIDI message, `offset` frames into the chunk being rendered.
typedef struct {
    uint32_t offset;
    uint8_t status, a, b, spare;
} DawMidi;

// src/synth.blood, called on the audio thread. Adds to `l` and `r`. False if it had to be reset.
bool daw_synth_render(void *state, const void *params, const DawMidi *events, size_t count, float *l, size_t l_len, float *r, size_t r_len);

// buses.c: strips, sends and meters
int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats);
void buses_free(void);           // once nothing renders any more
void buses_report_faults(void);
// Mixes `n` <= CHUNK frames of every track, return and the master into `l` and `r`. Real-time safe.
void buses_render(uint64_t pos, bool rolling, bool click, float *l, float *r, uint32_t n);
void buses_add_levels(uint32_t meter, const float *l, const float *r, uint32_t frames);

// plugins.m
typedef struct {
    uint64_t pos;
    bool rolling;
    double tempo;
} PluginTime;
// Runs a bus's inserts in place. Real-time safe as far as the plugins are.
void plugins_run(uint32_t bus, const PluginTime *now, float *l, float *r, uint32_t n);
// Plays a track's Audio Unit instrument, adding to `l` and `r`.
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n);
void plugins_poll(void); // destroys plugins the renderer has let go of, and logs render failures
void plugins_free(void); // once nothing renders any more

// midi.c
int32_t midi_init(uint64_t state_bytes, uint64_t params_bytes);
void midi_poll(void); // frees note lists the renderer has let go of, and logs faults
void midi_free(void); // once nothing renders any more
// Audio thread: first the block, then each chunk of it, then each track.
void midi_begin_block(uint64_t pos, uint32_t frames, uint64_t output_time);
void midi_begin_chunk(uint32_t from);
void midi_render(uint32_t track, const PluginTime *now, float *l, float *r, uint32_t n);
void midi_device_event(uint64_t host_time, uint8_t status, uint8_t a, uint8_t b); // CoreMIDI's thread only

// midi_input.m
void midi_input_start(void);
void midi_input_stop(void);
uint32_t midi_input_sources(void);

// engine.c
#define CHUNK 512
double engine_tempo(void);
void engine_add_click(uint64_t pos, float *l, float *r, uint32_t frames);
void engine_render(float *stereo, uint32_t frames, uint64_t host_time);
uint64_t engine_epoch(void);
void engine_wait_quiescent(void); // returns once no render can still see state unpublished before the call
bool engine_recording(void);
uint64_t engine_roll_host_time(void); // host time at which the take's first frame is heard, 0 until then
uint64_t engine_roll_frame(void);
uint64_t engine_take_length(void);
void engine_begin_take(void);
void engine_end_take(void);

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
bool input_take_open(void); // true while a take records the microphone, not MIDI
