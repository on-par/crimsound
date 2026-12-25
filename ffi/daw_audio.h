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
#define DAW_INSERTS 4 // effect plugin slots per bus
#define DAW_INSTRUMENT_SLOT DAW_INSERTS // one more slot, for the Audio Unit instrument of a MIDI track
#define DAW_LIVE UINT32_MAX // as a track number: the one live input goes to, or none
#define DAW_PEAK_FRAMES 512 // frames summarised by one waveform bin

enum {
    DAW_ERR_MIC_DENIED = -20001,
    DAW_ERR_MIC_PENDING = -20002, // the permission dialog is on screen
    DAW_ERR_BUSY = -20003,
    DAW_ERR_NO_MEMORY = -20004,
    DAW_ERR_LIMIT = -20005,
    DAW_ERR_EMPTY_TAKE = -20006,
    DAW_ERR_NO_PLUGIN = -20007,  // not installed, or not an effect this host can run
    DAW_ERR_STATE = -20008,      // saved plugin state is unusable
    DAW_ERR_NOT_FINITE = -20009, // a plugin returned NaN or infinity
    DAW_ERR_LAYOUT = -20010,     // a plugin has no stereo in and out
    DAW_ERR_VST3 = -20011,       // a VST3 call failed; the log line before it has its result

    DAW_PLUGIN_LOADING = 1,
};

typedef struct {
    uint64_t position;   // playhead, in frames
    uint64_t rec_start;  // timeline frame where the current take began
    uint64_t rec_frames; // frames captured so far
    int32_t output_status; // 0 while a device is playing, otherwise the software transport runs
    uint32_t playing;
    uint32_t recording;
    uint32_t input_open;
    uint32_t midi_sources; // connected CoreMIDI sources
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

// What sounds on a track besides its audio clips.
enum { DAW_NO_INSTRUMENT, DAW_SYNTH_INSTRUMENT, DAW_PLUGIN_INSTRUMENT };

typedef struct {
    uint64_t start, end; // timeline frames, end exclusive
    uint32_t pitch, velocity;
} DawNote;

typedef struct {
    uint64_t frame;
    uint8_t status, a, b, spare;
} DawTakeEvent;

// The sizes come from src/dsp.blood and src/synth.blood, which alone know what is in a strip's or a
// synth's state and settings, and in a strip's `space` (delay and reverb lines, in floats).
int32_t daw_audio_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats, uint64_t synth_bytes, uint64_t synth_params_bytes);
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

// Text fields of a catalog entry.
enum { DAW_PLUGIN_ID, DAW_PLUGIN_NAME, DAW_PLUGIN_MAKER, DAW_PLUGIN_KIND };

// Finds the installed Audio Unit and VST3 effects and Audio Unit instruments, and returns how many there are. Call it once.
uint32_t daw_plugin_scan(void);
// Returns the text's length, having written it only if it fits in `cap`.
int64_t daw_plugin_text(uint32_t ix, uint32_t field, uint8_t *out, size_t cap);
// Replaces what is in the slot. Returns 0, an error, or DAW_PLUGIN_LOADING until daw_plugin_status
// says otherwise. `state` is what daw_plugin_state gave, or empty.
int32_t daw_plugin_insert(uint32_t bus, uint32_t slot, const uint8_t *id, size_t id_len, const uint8_t *state, size_t state_len);
int32_t daw_plugin_status(uint32_t bus, uint32_t slot);
void daw_plugin_remove(uint32_t bus, uint32_t slot);
void daw_plugin_set_bypass(uint32_t bus, uint32_t slot, uint32_t on);
// The state as text. Returns its length, having written it only if it fits in `cap`, or an error.
int64_t daw_plugin_state(uint32_t bus, uint32_t slot, uint8_t *out, size_t cap);
// Opens the plugin's own editor in a floating window, or brings it to the front.
int32_t daw_plugin_edit(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len);

int32_t daw_audio_input_open(void);
void daw_audio_input_close(void);
int32_t daw_audio_record_start(void);
// Ends the take, writes it to `path` and places it on `track`.
int32_t daw_audio_record_stop(uint32_t track, const uint8_t *path, size_t path_len, DawClip *out);

int32_t daw_audio_clip_load(uint32_t track, uint64_t start, const uint8_t *path, size_t path_len, DawClip *out);
void daw_audio_clip_remove(int32_t id);
// Moves a clip and shows only its first `frames`, which may not exceed what was loaded.
void daw_audio_clip_place(int32_t id, uint32_t track, uint64_t start, uint64_t frames);
// Both write one absolute peak per DAW_PEAK_FRAMES frames and return how many were written.
uint64_t daw_audio_clip_peaks(int32_t id, float *out, size_t cap);
uint64_t daw_audio_take_peaks(uint64_t first_bin, float *out, size_t cap);

int32_t daw_midi_set_instrument(uint32_t track, uint32_t instrument);
void daw_midi_set_synth(uint32_t track, const void *params);
// Replaces a track's notes, which must be sorted by start.
int32_t daw_midi_set_notes(uint32_t track, const DawNote *notes, size_t count);
// Chooses the track that hears CoreMIDI and musical typing.
void daw_midi_set_live(uint32_t track);
// Sends one event to a track, or with DAW_LIVE as if it came from a keyboard.
void daw_midi_send(uint32_t track, uint32_t status, uint32_t a, uint32_t b);
// Plays a key of the computer keyboard until it is let go.
void daw_midi_type(uint32_t ch, uint32_t pitch, uint32_t velocity);
void daw_midi_type_stop(void);
int32_t daw_midi_record_start(void);
// Stops the transport. `out` gets the take's span; its events are still to be collected.
void daw_midi_record_stop(DawClip *out);
// Hands over the notes played since the previous call and returns how many there are.
uint64_t daw_midi_take_events(DawTakeEvent *out, size_t cap);
