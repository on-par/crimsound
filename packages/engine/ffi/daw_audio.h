// Public C ABI of the engine: its types are mirrored in ../engine.blood, its functions by a service of each program,
// such as `daw.Audio` in apps/mac/src/engine/audio.blood.
// Every call is made from the UI thread. A non-zero int32_t result is an OSStatus or a DAW_ERR_*.
#pragma once
#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

#define DAW_SAMPLE_RATE 48000 // of the engine until daw_audio_set_rate is called
#define DAW_MAX_TRACKS 256
#define DAW_MAX_AUX 4
#define DAW_MAX_GROUPS 16
// A bus is a track, an aux return, a group of tracks or the master. Meters use the same numbers.
#define DAW_BUS_AUX DAW_MAX_TRACKS
#define DAW_BUS_GROUP (DAW_BUS_AUX + DAW_MAX_AUX)
#define DAW_BUS_MASTER (DAW_BUS_GROUP + DAW_MAX_GROUPS)
#define DAW_BUSES (DAW_BUS_MASTER + 1)
#define DAW_INSERTS 16 // effect plugin slots per bus
#define DAW_INSTRUMENT_SLOT DAW_INSERTS // one more slot, for the plugin instrument of a MIDI track
#define DAW_NO_GROUP UINT32_MAX
#define DAW_OUTS 256 // the most channels of an output device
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
    DAW_ERR_CANCELLED = -20012,
    DAW_ERR_NO_ENCODER = -20013, // libmp3lame is not installed
    DAW_ERR_TOO_LONG = -20014,   // more than a WAV file can hold
    DAW_ERR_PLUGIN_OFF = -20015, // it crashed or hung, and is not used until the user says so
    DAW_ERR_UNCHECKED = -20016,  // a plugin that is still being tried in a process of its own
    DAW_ERR_NO_INPUT = -20030,   // the chosen input device is not connected, or there is none
    DAW_ERR_NO_CHANNEL = -20031, // a track listens to a channel that the device does not have
    DAW_ERR_INPUT_LOST = -20032, // the device went away or fell silent

    DAW_PLUGIN_LOADING = 1,
};

typedef struct {
    uint64_t position;   // what is being heard: the playhead less the engine's own delay, in frames
    uint64_t rec_start;  // timeline frame where the current take began
    uint64_t rec_frames; // how much of it has been played, every pass counted
    int32_t output_status; // 0 while a device is playing, otherwise the software transport runs
    uint32_t playing;
    uint32_t recording;
    uint32_t input_open;
    uint32_t midi_sources; // connected CoreMIDI sources
    uint32_t mouse_down;   // the left button is held, anywhere on screen
    uint64_t cycle_from, cycle_to; // what the current take repeats, or 0 and 0
    uint64_t now_ms;       // a clock for the UI, from no particular beginning
    uint32_t latency;      // frames by which plugins and the limiter delay the output
    uint32_t block;        // frames the device asks for at a time
    float load;            // share of its time the renderer has needed lately
    uint32_t count_in;     // beats left until the take that `recording` announces begins, or 0
    uint32_t interrupted;  // since the previous call the computer went to sleep, which stops the transport
    int32_t input_status;  // why the input that was asked for is not open, or 0
    int32_t take_status;   // why the current take cannot go on, or 0
} DawStatus;

// Since the last reset.
typedef struct {
    uint64_t callbacks, elapsed_ms;
    float longest_ms;      // a callback has taken
    float most_load;       // the largest share of its time a callback has needed
    uint32_t overloads;    // the system says the device was not served in time
    uint32_t underruns;    // gaps because a long file had not been read
    uint32_t allocations;  // and frees, on the audio thread
    uint32_t lost_notes, lost_midi, lost_loudness; // log lines, MIDI events and 100 ms blocks that found their ring full
    uint32_t restarts;     // how often the output was opened again
    float streamed_mb;     // memory that long files take up now
    uint32_t lost_input;   // blocks from the input device that never got into its ring
} DawDiag;

// Loudness of the master in LUFS, its highest true peak in dBTP and sample peak in dBFS since the
// last reset, and the limiter's most gain reduction since the previous call.
typedef struct {
    float momentary, short_term, integrated, true_peak, sample_peak;
    float correlation; // of both sides over the last 400 ms: 1 for the same, 0 for unrelated, -1 for opposite
    float limiter_db;
} DawMaster;

typedef struct {
    float peak_l, peak_r, rms_l, rms_r;
    float reduction_db; // most compressor gain reduction since the previous call
    float pitch, note;  // what the tuning heard last since then and moves it to, as MIDI notes, or 0
    float gate_db, ess_db; // most that the gate and the de-esser took away since then
    float bands_db[4];  // and the multiband compressor in each band
} DawLevels;

// A take as captured, or audio that was loaded. `id` names the source that holds its samples.
typedef struct {
    uint64_t start;
    uint64_t frames;
    int32_t id;
    uint32_t channels; // of the source, 1 or 2
} DawClip;

enum { DAW_LINEAR, DAW_EQUAL_POWER };

// A gain that rises from 0 at `from` to 1 at `to` if `up`, else falls from 1 to 0. Timeline frames.
typedef struct {
    uint64_t from, to;
    uint32_t up, curve;
} DawRamp;

// Part of a source on the timeline: `src` is the source's frame heard at `start`. Its gain is
// `gain` times every ramp in `ramps[first..first + count]`.
typedef struct {
    uint64_t start, end, src;
    int32_t source;
    float gain;
    uint32_t first, count;
} DawRegion;

// What an automation lane drives. The numbers are those of `Target` in packages/dsp/params.blood.
enum { DAW_AUTO_VOLUME, DAW_AUTO_PAN, DAW_AUTO_SEND, DAW_AUTO_FX, DAW_AUTO_SYNTH, DAW_AUTO_PLUGIN, DAW_AUTO_LIMITER, DAW_AUTO_NOTES, DAW_AUTO_NOTHING };

// `param` is a return, a word of the rack's or synth's settings, or a plugin's own parameter id. With a `port`, a number that
// the program has for it, the lane goes out as MIDI too: `control` is the controller's number, and from bit 8 on its channel.
typedef struct {
    uint32_t kind, slot, param;
    uint32_t first, count; // its points
    uint32_t port, control;
} DawLane;

// `value` is 0 to 1 across the target's range, `curve` bends the way to the next point.
typedef struct {
    uint64_t at;
    float value, curve;
} DawPoint;

// What sounds on a track besides its audio clips.
// Hardware is played over MIDI, and the strip itself is silent. So it is with the instrument of another track.
enum { DAW_NO_INSTRUMENT, DAW_SYNTH_INSTRUMENT, DAW_PLUGIN_INSTRUMENT, DAW_HARDWARE_INSTRUMENT, DAW_TRACK_INSTRUMENT };

// What a track hears besides its clips, and whose instrument it plays. Both are tracks, or DAW_LIVE for none. One that is
// `deaf` hears nothing that is played live, neither devices nor typing.
typedef struct {
    uint32_t hears, into, deaf;
} DawMidiRoute;

typedef struct {
    uint64_t start, end; // timeline frames, end exclusive
    uint32_t pitch, velocity, channel, spare;
} DawNote;

// A controller, pitch bend or channel pressure on a track, as its MIDI message.
typedef struct {
    uint64_t frame;
    uint8_t status, a, b, spare;
} DawControl;

// What was played into a take. `frame` counts on from the take's first frame through every pass of the
// loop. `source` tells players apart; a status of 0xff says that one was unplugged. From DAW_FROM_TRACK on it is another
// track that is heard, whose events are at the frame they belong to.
#define DAW_FROM_TRACK 66
typedef struct {
    uint64_t frame;
    uint8_t status, a, b, spare;
    uint32_t source;
} DawTakeEvent;

// Sizes from the Blood sources, which alone know what is in these: the state and settings of a strip
// (with the floats its delay and reverb lines take), of a synth and of the limiter, and the two
// halves of the loudness meter.
typedef struct {
    uint64_t strip, strip_params;
    uint64_t synth, synth_params;
    uint64_t note_fx, note_fx_params; // a track's MIDI effects
    uint64_t limiter, limiter_params;
    uint64_t loudness_tap, loudness_stats;
    uint64_t sound_ear, sound_block; // what a measuring bounce listens with, and what it makes of 100 ms
    uint64_t tracks, returns, groups; // what it takes bus numbers to mean, checked against the defines above
} DawSizes;

int32_t daw_audio_init(const DawSizes *sizes);
// The part of it that opens no device and listens to nothing, for tests: everything can be set, and nothing renders.
int32_t daw_audio_prepare(const DawSizes *sizes);
void daw_audio_shutdown(void);
void daw_audio_poll(DawStatus *out);
void daw_audio_diag(DawDiag *out);
// How many threads the tracks of a block are spread over, the audio thread included: as many as asked for, or with 0 as many
// as there are fast cores. An export then takes all cores.
void daw_audio_set_cores(uint32_t cores);
uint32_t daw_audio_own_cores(void);  // what 0 comes to
uint32_t daw_audio_most_cores(void);
// How many threads there are, and the largest share of a block's time each has worked since the last call.
uint32_t daw_audio_take_loads(float *out, size_t cap);
void daw_audio_diag_reset(void);

void daw_audio_play(void);
void daw_audio_stop(void);
void daw_audio_seek(uint64_t frame);
// The next take is held at its first frame until engine_cue lets it go. Playing or stopping ends that.
void daw_audio_hold(void);
// The frame that the latest block began with and the host's time at which that is heard, or 0 for the time while the playhead
// stands still. `cued` is where the last cue began to roll, and `pending` says that a newer one has not been seen to.
typedef struct {
    uint64_t frame, host, cued;
    uint32_t block, pending;
} DawWhere;
void daw_audio_where(DawWhere *out);
// Where the tempo changes, in order, the first at frame 0: from `frame` on, `beat` beats into the music, it is `bpm`.
// It gets to `to` by the next one, evenly in time; in the last, `to` is `bpm`.
typedef struct {
    uint64_t frame;
    double beat, bpm, to;
} DawTempo;
// The time signatures, in order, the first at beat 0: from `beat` on, bars have `beats` beats of a `unit`th note. `beat`
// counts quarter notes, as in `DawTempo`, and is where a bar begins.
typedef struct {
    double beat;
    uint32_t beats, unit;
} DawSignature;
int32_t daw_audio_set_tempos(const DawTempo *tempos, size_t count, const DawSignature *signatures, size_t signature_count);
void daw_audio_set_metronome(uint32_t on);
void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end);
// Once, when playback comes to frame `at`, it goes on at `to` without a gap, or stops there. It comes before a loop that
// ends at the same place, and waits as long as that takes: until it is replaced or taken back with DAW_LEAP_NONE. A take
// does not leap. With `fade`, the clips at the old place go on for as many frames and fade out while those at the new one fade
// in. Notes change over at once, and so do the clips of tracks that are told not to fade, such as a click.
enum { DAW_LEAP_NONE, DAW_LEAP_GO, DAW_LEAP_STOP };
void daw_audio_set_leap(uint32_t what, uint64_t at, uint64_t to, uint32_t fade);
void daw_audio_set_fading(uint32_t track, uint32_t on);
uint32_t daw_audio_leap_waits(void); // whether the last one has yet to be taken
// A bar of clicks before a take that starts from a standstill. The playhead waits meanwhile.
void daw_audio_set_count_in(uint32_t on);
void daw_audio_set_bus(uint32_t bus, float gain, float pan, uint32_t mute, uint32_t solo);
// How many tracks there are, none until it is told. More count at once. Those that are gone cost nothing once it has stood
// still for ten seconds, by when what they left ringing is over.
void daw_audio_set_tracks(uint32_t count);
// The sends of a track or a group.
void daw_audio_set_send(uint32_t bus, uint32_t aux, float gain, uint32_t pre);
// The group a track is in, or DAW_NO_GROUP, and whether it is heard through that group's bus or goes straight to the
// master. Either way it is heard when the group is soloed. While it plays, a change of route crossfades.
void daw_audio_set_route(uint32_t track, uint32_t group, uint32_t through);
// Sends a track, a return or a group to outputs of the device instead of the master: to `channel`, counted from 1, in mono, or
// with `stereo` to it and the next. 0 is the master again. A track that goes there is not to be heard through its group. What the
// device lacks is silent, and so is all of it in the master's bounce.
void daw_audio_set_output(uint32_t bus, uint32_t channel, uint32_t stereo);
void daw_audio_set_fx(uint32_t bus, const void *params);
// The order in which a bus's sound goes through its devices: the rack's effects, by their numbers in packages/dsp/chain.blood,
// and DAW_RACK_DEVICES and its slot for a plugin. What is not named comes last. Until it is set, the rack comes before the plugins.
#define DAW_RACK_DEVICES 12
#define DAW_CHAIN (DAW_RACK_DEVICES + DAW_INSERTS)
void daw_audio_set_chain(uint32_t bus, const uint32_t *devices, size_t count);
// What a bus's compressor or gate listens to instead of its own sound: a track or a group, before or after its fader, or
// DAW_NO_KEY. Sources are rendered first. One that waits for its own listener cannot be: it is logged and left out.
#define DAW_KEY_COMP 0
#define DAW_KEY_GATE 1
#define DAW_KEYS 2
#define DAW_NO_KEY UINT32_MAX
void daw_audio_set_key(uint32_t bus, uint32_t key, uint32_t source, uint32_t pre);
// Gives a bus the memory its delay and reverb need. Call it before switching either on.
int32_t daw_audio_prepare_space(uint32_t bus);
// Peaks are the maximum since the previous call for the same meter.
void daw_audio_take_levels(uint32_t meter, DawLevels *out);
// Chooses the one bus whose EQ is looked at, or DAW_NO_BUS. It is one until another is chosen.
#define DAW_NO_BUS UINT32_MAX
void daw_audio_set_scope(uint32_t bus);
// The newest audio before and after that EQ, in mono and with silence in front if there is less, up to 8192 frames.
// Returns how many frames went through since the bus was chosen: as many as before means that nothing plays.
uint64_t daw_audio_take_scope(float *before, size_t before_len, float *after, size_t after_len);

void daw_audio_set_limiter(const void *params);
void daw_audio_take_master(DawMaster *out);
void daw_audio_reset_loudness(void);

// A take: add an audio file for every track that records the input, then start, with `midi` if notes are
// recorded as well. It follows the loop, if that is on: one long take, whose first pass ends at the
// loop's end. If it does not start, its files are gone again.
int32_t daw_audio_record_add(uint32_t channel, uint32_t stereo, const uint8_t *path, size_t path_len);
int32_t daw_audio_record_start(uint32_t midi);
// Stops the transport and waits for the sound of the last frame. `out` gets the take's span; its events
// and files are still to be collected, and then it is to be cleared.
void daw_audio_record_stop(DawClip *out);
// Keeps the file added as number `ix` as a source. `id` is negative if there is nothing in it. The
// result says what went wrong with it, which may be only its end.
int32_t daw_audio_record_take(uint32_t ix, DawClip *out);
void daw_audio_record_clear(void);
// Ends a take and forgets it.
void daw_audio_record_cancel(void);
// The waveform of a file of the take, as daw_audio_source_peaks gives one, from a bin on.
uint64_t daw_audio_take_peaks(uint32_t ix, uint64_t first_bin, float *out, size_t cap);

// A finished song to compare the mix with. It plays beside the timeline to the output in place of the master, past the
// master's rack and limiter, and is in no bounce. Its regions are set with daw_audio_set_regions, as those of this track.
#define DAW_REFERENCE DAW_MAX_TRACKS
void daw_audio_set_reference(uint32_t on, float gain);
// What the browser plays to try a sound out, through the master and into no bounce. While the transport rolls it begins with the
// next bar, and a loop goes on until it is stopped. What the program brings gives it its sound, with preview_give.
enum { DAW_PREVIEW_NONE, DAW_PREVIEW_WAITS, DAW_PREVIEW_PLAYS };
void daw_audio_preview_stop(void);
void daw_audio_preview_level(float gain);
uint32_t daw_audio_preview_state(float *at); // `at` is how far through the sound it is, from 0 to 1
// Measures the loudness of an audio file on a thread of its own. One at a time: a new one waits until the last is done.
// The state is 0 while it runs, 1 once `out` has the result, and negative if there is none.
int32_t daw_audio_measure_file(const uint8_t *path, size_t path_len);
int32_t daw_audio_file_measured(DawMaster *out);

// Bouncing: add the files to write, then start. The graph is taken from the device while a worker
// thread renders it as fast as it can, so nothing else may change the engine until it has ended.
// DAW_MEASURE writes no file: it measures what a file would have in it, for daw_bounce_blocks.
enum { DAW_WAV, DAW_FLAC, DAW_MP3, DAW_MEASURE };
enum { DAW_TAIL_NONE, DAW_TAIL_AUTO, DAW_TAIL_FIXED };
enum { DAW_KEEP_LEVEL, DAW_NORMALIZE_PEAK, DAW_NORMALIZE_TRUE_PEAK, DAW_NORMALIZE_LOUDNESS };
enum { DAW_NO_DITHER, DAW_DITHER, DAW_DITHER_SHAPED };
enum { DAW_BOUNCE_IDLE, DAW_BOUNCE_RUNNING, DAW_BOUNCE_DONE, DAW_BOUNCE_CANCELLED, DAW_BOUNCE_FAILED };

typedef struct {
    uint64_t from, to; // timeline frames
    uint32_t format;
    uint32_t bits;     // 16, 24, or 32 for float
    uint32_t kbps;     // MP3 only; 0 and 2 for the variable bit rates V0 and V2
    uint32_t dither;   // for whole numbers: TPDF noise, or the same with its spectrum moved to where it is heard least
    uint32_t tail;
    float tail_seconds;
    uint32_t normalize;
    float target_db;   // the highest peak of all files together
    float gap_seconds; // the longest silence the racks' delays may leave between two echoes
    uint32_t live_plugins; // for plugins that misbehave offline: they are told it is real time
    float target_lufs; // for DAW_NORMALIZE_LOUDNESS, which needs the full mix first: a limiter keeps it under target_db
    uint32_t rate;     // of the files: 44100, 48000, 88200 or 96000, for MP3 one of the first two
} DawBounceSpec;

typedef struct {
    uint32_t state;
    int32_t status;
    float progress;    // 0 to 1
    uint32_t files;
    uint64_t frames;   // the length of each file, at the engine's rate
    float speed;       // seconds of audio per second of work
    float gain_db;     // what normalizing added
    float momentary, short_term, integrated, true_peak, sample_peak, correlation; // of the first file, as written
} DawBounce;

// Also forgets files added earlier but never started. `bus` DAW_BUS_MASTER is the full mix; a track, a group or
// return is taken after its fader, before the master. With DAW_BEFORE_FADER a track is taken before its mute, solo, fader
// and sends, so also if it is not heard.
#define DAW_BEFORE_FADER 0x10000u
void daw_bounce_clear(void);
int32_t daw_bounce_add(uint32_t bus, const uint8_t *path, size_t path_len);
int32_t daw_bounce_start(const DawBounceSpec *spec);
void daw_bounce_cancel(void);
void daw_bounce_status(DawBounce *out);
// Once a DAW_MEASURE has ended well: the blocks of 100 ms of what was added as number `index`, the size of each as in
// DawSizes. Returns how many there are, also if there is not room for all. They are kept until the next start.
uint64_t daw_bounce_blocks(uint32_t index, void *out, size_t cap);
uint32_t daw_bounce_has_mp3(void);

// Replaces a bus's automation. Each lane's points must be sorted.
int32_t daw_audio_set_autos(uint32_t bus, const DawLane *lanes, size_t lane_count, const DawPoint *points, size_t point_count);

int32_t daw_audio_source_load(const uint8_t *path, size_t path_len, DawClip *out);
// Forgets every source, and with them every track's regions.
void daw_audio_sources_clear(void);
// The rate at which everything is rendered: 44100, 48000, 88200 or 96000. Stops playback, clears the sources, and has the devices
// opened again and the plugins started anew. Everything else that was given in frames has to be given again. DAW_ERR_BUSY during a
// take or a bounce: then nothing has changed.
int32_t daw_audio_set_rate(uint32_t rate);
// Replaces what a track plays.
int32_t daw_audio_set_regions(uint32_t track, const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count);
// Writes a bin per DAW_PEAK_FRAMES frames, which is an absolute peak for each channel in turn, and
// returns how many bins were written. `cap` counts the floats.
uint64_t daw_audio_source_peaks(int32_t id, float *out, size_t cap);
// Measures `frames` frames of a source from `from` on, times `gain`, together with those of the calls since `first` was
// set: the highest sample, and with `loudness` its integrated loudness in LUFS, -120 if there is none. It takes a while.
int32_t daw_audio_source_measure(int32_t id, uint64_t from, uint64_t frames, float gain, uint32_t first, uint32_t loudness, float *peak, float *lufs);
// Writes the highest sample of every `step` frames of a source from `from` on, of all its channels, as often as `count` says.
// It may take a while.
int32_t daw_audio_source_outline(int32_t id, uint64_t from, uint32_t step, float *out, size_t count);
// The samples of a source from `from` on, its two channels as one, with silence after its end.
int32_t daw_audio_source_mono(int32_t id, uint64_t from, float *out, size_t count);
// Writes what regions sound like together from `from` to `to` as a float WAV with one or two channels. The transport
// goes on meanwhile. What was written of a file that failed is removed again.
int32_t daw_audio_regions_write(const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count, uint64_t from, uint64_t to, uint32_t channels, const uint8_t *path, size_t path_len);
// Copies any audio file that the system can read into a float WAV at the engine's rate.
int32_t daw_audio_file_copy(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len);

int32_t daw_midi_set_instrument(uint32_t track, uint32_t instrument);
void daw_midi_set_synth(uint32_t track, const void *params);
// How a track's synth plays a sound of your own: `OwnSound` in packages/dsp/sampler.blood, with the same fields.
typedef struct {
    uint32_t from, to;
    float left, right, send, tune;
    uint32_t choke;
} DawPadSound;
typedef struct {
    uint64_t from, to, loop_from, loop_to;
    float root;
    bool loops, reverse;
    uint64_t channels;
    bool shot;
    uint32_t slices, cuts[65];
    bool sends;
    uint32_t aux;
    DawPadSound pads[16];
} DawOwnSound;
// `source` is what daw_audio_source_load gave, or below 0 for none. The channels are those of the source.
int32_t daw_midi_set_own_sound(uint32_t track, const DawOwnSound *own, int32_t source);
// The same for 16 pads: `parts` says which part of which source each plays, ten seconds at most, and `own` all else.
typedef struct {
    int32_t source;
    uint32_t frames;
    uint64_t from;
} DawPadPart;
int32_t daw_midi_set_pads(uint32_t track, const DawOwnSound *own, const DawPadPart *parts, size_t count);
// What happens to a track's notes before its instrument. `scale` has a bit per note of the octave from C in the song's key.
void daw_midi_set_note_fx(uint32_t track, const void *params, uint32_t scale);
// How many frames after its message the hardware that a track plays is heard. Everything else waits for it.
void daw_midi_set_lateness(uint32_t track, uint32_t frames);
// Replaces a track's notes and controllers, each sorted by time.
int32_t daw_midi_set_notes(uint32_t track, const DawNote *notes, size_t count, const DawControl *controls, size_t control_count);
// Which tracks hear what others play, after the MIDI effects of those and before their instruments, for all tracks at once.
// Those past `count` hear none. A circle is cut open and logged.
int32_t daw_midi_set_routes(const DawMidiRoute *routes, size_t count);
// Chooses the track that hears CoreMIDI and musical typing.
void daw_midi_set_live(uint32_t track);
// Ends every note, puts controllers to rest and stops what rings in the racks.
void daw_midi_panic(void);
// Sends one event to a track, or with DAW_LIVE as if it came from a keyboard.
void daw_midi_send(uint32_t track, uint32_t status, uint32_t a, uint32_t b);
// The pack Plus, recorded instruments that are downloaded once. All of these belong to the main thread.
enum { DAW_PACK_NONE, DAW_PACK_COMING, DAW_PACK_READY };
// Why a download failed.
enum { DAW_PACK_UNREACHED = 1, DAW_PACK_DAMAGED, DAW_PACK_NO_ROOM };
typedef struct {
    uint32_t state, why;
    float share;        // of it that has arrived
    uint32_t megabytes; // that it has in all
    uint32_t heard;     // its sounds are there to play, also until the end after it was removed
} DawPack;
void daw_midi_pack_open(void); // once, when an app starts. Without it there are only the linked sounds, as in tests
void daw_midi_pack_fetch(void);
void daw_midi_pack_stop(void);
void daw_midi_pack_remove(void);
void daw_midi_pack_state(DawPack *out);
int32_t daw_midi_pack_use(const uint8_t *path, size_t len); // for tests: any file as the pack, whatever is in it
// Hands over the events played since the previous call and returns how many there are.
uint64_t daw_midi_take_events(DawTakeEvent *out, size_t cap);
