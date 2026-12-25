// Public C ABI of the CoreAudio shim, mirrored by `extern service daw.Audio` in src/audio.blood.
// Every call is made from the UI thread. A non-zero int32_t result is an OSStatus or a DAW_ERR_*.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define DAW_SAMPLE_RATE 48000
#define DAW_MAX_TRACKS 32
#define DAW_MAX_AUX 4
// A bus is a track, an aux return or the master. Meters use the same numbers, plus one for the input.
#define DAW_BUS_AUX DAW_MAX_TRACKS
#define DAW_BUS_MASTER (DAW_BUS_AUX + DAW_MAX_AUX)
#define DAW_BUSES (DAW_BUS_MASTER + 1)
#define DAW_METER_INPUT DAW_BUSES
#define DAW_PEAK_FRAMES 512 // frames summarised by one waveform bin

enum {
    DAW_ERR_MIC_DENIED = -20001,
    DAW_ERR_MIC_PENDING = -20002, // the permission dialog is on screen
    DAW_ERR_BUSY = -20003,
    DAW_ERR_NO_MEMORY = -20004,
    DAW_ERR_LIMIT = -20005,
    DAW_ERR_EMPTY_TAKE = -20006,
};

typedef struct {
    uint64_t position;   // playhead, in frames
    uint64_t rec_start;  // timeline frame where the current take began
    uint64_t rec_frames; // frames captured so far
    int32_t output_status; // 0 while a device is playing, otherwise the software transport runs
    uint32_t playing;
    uint32_t recording;
    uint32_t input_open;
} DawStatus;

typedef struct {
    float peak_l, peak_r, rms_l, rms_r;
    float reduction_db; // most compressor gain reduction since the previous call
} DawLevels;

typedef struct {
    uint64_t start;
    uint64_t frames;
    int32_t id;
} DawClip;

// The sizes come from src/dsp.blood, which alone knows what is in a strip's state, settings and
// `space` (delay and reverb lines, in floats).
int32_t daw_audio_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats);
void daw_audio_shutdown(void);
void daw_audio_poll(DawStatus *out);

void daw_audio_play(void);
void daw_audio_stop(void);
void daw_audio_seek(uint64_t frame);
void daw_audio_set_tempo(float bpm);
void daw_audio_set_metronome(uint32_t on);
void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end);
void daw_audio_set_bus(uint32_t bus, float gain, float pan, uint32_t mute, uint32_t solo);
void daw_audio_set_send(uint32_t track, uint32_t aux, float gain, uint32_t pre);
void daw_audio_set_fx(uint32_t bus, const void *params);
// Gives a bus the memory its delay and reverb need. Call it before switching either on.
int32_t daw_audio_prepare_space(uint32_t bus);
// Peaks are the maximum since the previous call for the same meter.
void daw_audio_take_levels(uint32_t meter, DawLevels *out);

int32_t daw_audio_input_open(void);
void daw_audio_input_close(void);
int32_t daw_audio_record_start(void);
// Ends the take, writes it to `path` and places it on `track`.
int32_t daw_audio_record_stop(uint32_t track, const uint8_t *path, size_t path_len, DawClip *out);

int32_t daw_audio_clip_load(uint32_t track, uint64_t start, const uint8_t *path, size_t path_len, DawClip *out);
void daw_audio_clip_remove(int32_t id);
// Both write one absolute peak per DAW_PEAK_FRAMES frames and return how many were written.
uint64_t daw_audio_clip_peaks(int32_t id, float *out, size_t cap);
uint64_t daw_audio_take_peaks(uint64_t first_bin, float *out, size_t cap);
