// Public C ABI of the CoreAudio shim, mirrored by `extern service daw.Audio` in src/engine/audio.blood.
// Every call is made from the UI thread. A non-zero int32_t result is an OSStatus or a DAW_ERR_*.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define DAW_SAMPLE_RATE 48000
#define DAW_MAX_TRACKS 64
#define DAW_MAX_AUX 4
// A bus is a track, an aux return or the master. Meters use the same numbers.
#define DAW_BUS_AUX DAW_MAX_TRACKS
#define DAW_BUS_MASTER (DAW_BUS_AUX + DAW_MAX_AUX)
#define DAW_BUSES (DAW_BUS_MASTER + 1)
#define DAW_INSERTS 4 // effect plugin slots per bus
#define DAW_INSTRUMENT_SLOT DAW_INSERTS // one more slot, for the plugin instrument of a MIDI track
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
    DAW_ERR_NO_INPUT = -20030,   // the chosen input device is not connected, or there is none
    DAW_ERR_NO_CHANNEL = -20031, // a track listens to a channel that the device does not have
    DAW_ERR_INPUT_LOST = -20032, // the device went away or fell silent
    DAW_ERR_ASK_MISSING = -20040, // the program is not installed
    DAW_ERR_ASK_START = -20041,   // it could not be started or reached, or was ended
    DAW_ERR_ASK_TIME = -20042,    // no answer in time, or far too much of one
    DAW_ERR_ASK_URL = -20043,     // not an https address, or http on this Mac
    DAW_ERR_SPEECH_DENIED = -20050, // speech recognition is not allowed
    DAW_ERR_SPEECH_MODEL = -20051,  // this Mac cannot recognize speech by itself, or not now
    DAW_ERR_SPEECH_BUNDLE = -20052, // only the bundled app may ask to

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
    float momentary, short_term, integrated, true_peak, sample_peak, limiter_db;
} DawMaster;

typedef struct {
    float peak_l, peak_r, rms_l, rms_r;
    float reduction_db; // most compressor gain reduction since the previous call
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
enum { DAW_AUTO_VOLUME, DAW_AUTO_PAN, DAW_AUTO_SEND, DAW_AUTO_FX, DAW_AUTO_SYNTH, DAW_AUTO_PLUGIN, DAW_AUTO_LIMITER };

// `param` is a return, a word of the rack's or synth's settings, or a plugin's own parameter id.
typedef struct {
    uint32_t kind, slot, param;
    uint32_t first, count; // its points
} DawLane;

// `value` is 0 to 1 across the target's range, `curve` bends the way to the next point.
typedef struct {
    uint64_t at;
    float value, curve;
} DawPoint;

// A parameter moved in a plugin's own editor.
enum { DAW_EDIT_BEGIN, DAW_EDIT_CHANGE, DAW_EDIT_END };
typedef struct {
    uint32_t bus, slot, param, phase;
    float value;
} DawPluginEdit;

// What sounds on a track besides its audio clips.
enum { DAW_NO_INSTRUMENT, DAW_SYNTH_INSTRUMENT, DAW_PLUGIN_INSTRUMENT };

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
// loop. `source` tells players apart; a status of 0xff says that one was unplugged.
typedef struct {
    uint64_t frame;
    uint8_t status, a, b, source;
} DawTakeEvent;

// Sizes from the Blood sources, which alone know what is in these: the state and settings of a strip
// (with the floats its delay and reverb lines take), of a synth and of the limiter, and the two
// halves of the loudness meter.
typedef struct {
    uint64_t strip, strip_params, space_floats;
    uint64_t synth, synth_params;
    uint64_t limiter, limiter_params;
    uint64_t loudness_tap, loudness_stats;
    uint64_t tracks, returns; // what it takes bus numbers to mean, checked against the defines above
} DawSizes;

int32_t daw_audio_init(const DawSizes *sizes);
void daw_audio_shutdown(void);
void daw_audio_poll(DawStatus *out);
void daw_audio_diag(DawDiag *out);
void daw_audio_diag_reset(void);

void daw_audio_play(void);
void daw_audio_stop(void);
void daw_audio_seek(uint64_t frame);
// Where the tempo changes, in order, the first at frame 0: from `frame` on, `beat` beats into the music, it is `bpm`.
typedef struct {
    uint64_t frame;
    double beat, bpm;
} DawTempo;
int32_t daw_audio_set_tempos(const DawTempo *tempos, size_t count);
void daw_audio_set_metronome(uint32_t on);
void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end);
// A bar of clicks before a take that starts from a standstill. The playhead waits meanwhile.
void daw_audio_set_count_in(uint32_t on);
void daw_audio_set_bus(uint32_t bus, float gain, float pan, uint32_t mute, uint32_t solo);
void daw_audio_set_send(uint32_t track, uint32_t aux, float gain, uint32_t pre);
void daw_audio_set_fx(uint32_t bus, const void *params);
// Gives a bus the memory its delay and reverb need. Call it before switching either on.
int32_t daw_audio_prepare_space(uint32_t bus);
// Peaks are the maximum since the previous call for the same meter.
void daw_audio_take_levels(uint32_t meter, DawLevels *out);

void daw_audio_set_limiter(const void *params);
void daw_audio_take_master(DawMaster *out);
void daw_audio_reset_loudness(void);

// Bouncing: add the files to write, then start. The graph is taken from the device while a worker
// thread renders it as fast as it can, so nothing else may change the engine until it has ended.
enum { DAW_WAV, DAW_FLAC, DAW_MP3 };
enum { DAW_TAIL_NONE, DAW_TAIL_AUTO, DAW_TAIL_FIXED };
enum { DAW_KEEP_LEVEL, DAW_NORMALIZE_PEAK, DAW_NORMALIZE_TRUE_PEAK };
enum { DAW_BOUNCE_IDLE, DAW_BOUNCE_RUNNING, DAW_BOUNCE_DONE, DAW_BOUNCE_CANCELLED, DAW_BOUNCE_FAILED };

typedef struct {
    uint64_t from, to; // timeline frames
    uint32_t format;
    uint32_t bits;     // 16, 24, or 32 for float
    uint32_t kbps;     // MP3 only; 0 and 2 for the variable bit rates V0 and V2
    uint32_t dither;
    uint32_t tail;
    float tail_seconds;
    uint32_t normalize;
    float target_db;   // the highest peak of all files together
    float gap_seconds; // the longest silence the racks' delays may leave between two echoes
    uint32_t live_plugins; // for plugins that misbehave offline: they are told it is real time
} DawBounceSpec;

typedef struct {
    uint32_t state;
    int32_t status;
    float progress;    // 0 to 1
    uint32_t files;
    uint64_t frames;   // the length of each file
    float speed;       // seconds of audio per second of work
    float gain_db;     // what normalizing added
    float momentary, short_term, integrated, true_peak, sample_peak; // of the first file, as written
} DawBounce;

// Also forgets files added earlier but never started. `bus` DAW_BUS_MASTER is the full mix; a track or
// return is taken after its fader, before the master.
void daw_bounce_clear(void);
int32_t daw_bounce_add(uint32_t bus, const uint8_t *path, size_t path_len);
int32_t daw_bounce_start(const DawBounceSpec *spec);
void daw_bounce_cancel(void);
void daw_bounce_status(DawBounce *out);
uint32_t daw_bounce_has_mp3(void);

// Names the app and gives it its icon, looked for in ./assets and beside the program.
void daw_app_setup(void);
// Shows the system's folder chooser. daw_app_chosen_folder hands the choice over once there is one.
void daw_app_choose_folder(void);
int64_t daw_app_chosen_folder(uint8_t *out, size_t cap);
void daw_app_reveal(const uint8_t *path, size_t path_len);

// In points from the top left of the window; `dropped` is 0 for a file from the chooser.
typedef struct {
    float x, y;
    uint32_t dropped;
} DawPlace;
typedef struct {
    float x, y, scale;
} DawPinch;
// Readable when the two functions below have something new, or -1.
int32_t daw_app_wake_fd(void);
// How far fingers were spread since the last call, and where. False if they were not.
uint32_t daw_app_take_pinch(DawPinch *out);
void daw_app_choose_audio(void);
// The path of the next file that was dropped or chosen, and its length, which is 0 if there is none.
int64_t daw_app_next_file(DawPlace *place, uint8_t *out, size_t cap);

// Folders: CrimSound's own in Application Support and in Music, the app bundle if there is one, and what
// the command line names. They return the path's length, 0 if there is none.
enum { DAW_PLACE_SUPPORT, DAW_PLACE_MUSIC, DAW_PLACE_BUNDLE, DAW_PLACE_ARGUMENT };
int64_t daw_app_place(uint32_t which, uint8_t *out, size_t cap);
// Whether a path is a folder, 1, or lies in it, 2, whatever way it is written. It need not exist.
uint32_t daw_app_within(const uint8_t *path, size_t path_len, const uint8_t *folder, size_t folder_len);
int32_t daw_app_trash(const uint8_t *path, size_t path_len);
int32_t daw_app_lock(const uint8_t *path, size_t path_len); // -1 if another process has it
void daw_app_unlock(int32_t lock);

// Panels for a project to open or a place to save one at. daw_app_next_answer hands over what was chosen,
// or that nothing was, and projects opened from the Finder. For an existing item the save panel has asked.
enum { DAW_ANSWER_NONE, DAW_ANSWER_CANCEL, DAW_ANSWER_OPEN, DAW_ANSWER_SAVE, DAW_ANSWER_FINDER };
void daw_app_ask_open(const uint8_t *dir, size_t dir_len);
void daw_app_ask_save(const uint8_t *dir, size_t dir_len, const uint8_t *name, size_t name_len);
int64_t daw_app_next_answer(uint32_t *kind, uint8_t *out, size_t cap);

// The window's mark for unsaved changes, and its place on the screen, which only this side understands.
typedef struct {
    float x, y, w, h;
} DawFrame;
void daw_app_mark(uint32_t edited);
uint32_t daw_app_frame(DawFrame *out);
void daw_app_set_frame(const DawFrame *frame);
// The pointer's shape, in the UI package's numbers: 0 the arrow, 3 and 4 the ones for sizing.
void daw_app_cursor(uint64_t window, uint32_t kind);
// The empty title bar was pressed: moves the window with the pointer or, the second time, does what
// the Mac's settings say of a double click there.
void daw_app_title_bar(uint32_t twice);
// Wakes the UI for every frame of the display until it is switched off. 0 if this macOS cannot.
uint32_t daw_app_animate(uint32_t on);

// The menu bar as lines of fields between tabs: M title begins a menu, S title a submenu, E ends it, - is
// a separator, and I number title key flags edit an item (see shell.m). Call it again when any changed.
int32_t daw_app_set_menus(const uint8_t *spec, size_t spec_len);
int32_t daw_app_next_command(void); // the number of an item that was chosen, or -1
void daw_app_about(void);

// Remote control over the local network (remote.m), off until daw_remote_start. Its connections and the keychain have
// queues of their own; these calls only hand over and never wait for either. What arrives wakes the UI and waits for
// daw_remote_next.
#define DAW_REMOTE_ALL 0 // as a connection: every device that is connected
enum { DAW_REMOTE_OFF, DAW_REMOTE_STARTING, DAW_REMOTE_UNPAIRED, DAW_REMOTE_READY, DAW_REMOTE_FAILED };
// What a message is. An answer waits its turn; a newer state or newer meters take the place of what was not sent yet.
enum { DAW_REMOTE_ANSWER, DAW_REMOTE_STATE, DAW_REMOTE_METERS };
typedef struct {
    uint32_t state;
    int32_t status;   // why it failed, or why a device's key could not be kept
    uint32_t clients; // devices connected
    uint32_t joined;  // counts those that ever were
    uint32_t devices; // devices paired
    uint32_t changes; // counts how often that list changed
    uint32_t pairing; // a code is valid
    uint32_t tries;   // connections it still allows
    uint32_t left_ms; // how long it still does
} DawRemoteStatus;
// Loads the keys and lets paired devices connect. Messages from them are at most `most` bytes long.
void daw_remote_start(uint32_t most);
void daw_remote_stop(void);
void daw_remote_status(DawRemoteStatus *out);
// Makes a pairing code of `letters`, 32 of them, fills `out` with it and accepts a device that knows it, for a while.
int32_t daw_remote_pair(const uint8_t *letters, size_t letters_len, uint8_t *out, size_t cap);
void daw_remote_pair_cancel(void);
// Keeps a key for the device that asked to be paired and then sends it `reply`, or hangs up.
void daw_remote_admit(uint32_t link, const uint8_t *name, size_t name_len, const uint8_t *reply, size_t reply_len);
// The id, or with `field` 1 the name, of a paired device. 0 if there is none.
int64_t daw_remote_device(uint32_t ix, uint32_t field, uint8_t *out, size_t cap);
// Deletes a device's key. Every connection is closed, as it is not known whose is whose; the other devices may come back.
void daw_remote_forget(const uint8_t *id, size_t id_len);
// The next message, from connection `link`, or 0. `pairing` tells that it came from a device that is not paired yet.
int64_t daw_remote_next(uint32_t *link, uint32_t *pairing, uint8_t *out, size_t cap);
void daw_remote_send(uint32_t link, uint32_t kind, const uint8_t *text, size_t text_len);

// Asking a program or a web service for text (ask.m): one question in each of two slots at a time. Lists are texts that
// each end in a NUL. The end of a question wakes the UI, and the answer waits until the next one.
enum { DAW_ASK_IDLE, DAW_ASK_RUNNING, DAW_ASK_DONE };
int32_t daw_ask_find(const uint8_t *name, size_t len); // 1 if there is a program of that name
// `env` has NAME=value to add to the app's own environment, `unset` names to take out of it.
int32_t daw_ask_run(uint32_t slot, const uint8_t *name, size_t name_len, const uint8_t *args, size_t args_len, const uint8_t *env, size_t env_len, const uint8_t *unset, size_t unset_len, const uint8_t *input, size_t input_len, double seconds);
// In `headers`, each "Name: value", {key} stands for the key called `key` in the keychain.
int32_t daw_ask_post(uint32_t slot, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, const uint8_t *key, size_t key_len, const uint8_t *input, size_t input_len, double seconds);
// DAW_ASK_*. `status` of one that is done is what the program ended with, the service's HTTP status unless it is 2xx, or a DAW_ERR_*.
int32_t daw_ask_state(uint32_t slot, int32_t *status);
// The answer, or with `which` 1 what went wrong. Its length, even if that is more than `cap`; then `out` stays as it was.
int64_t daw_ask_read(uint32_t slot, uint32_t which, uint8_t *out, size_t cap);
void daw_ask_cancel(uint32_t slot);
int32_t daw_ask_key_set(const uint8_t *name, size_t name_len, const uint8_t *key, size_t key_len); // an empty key deletes it
int32_t daw_ask_key_has(const uint8_t *name, size_t name_len);

// Speech to text on this Mac (speech.m). `terms` are words to expect, one to a line.
enum { DAW_SPEECH_IDLE, DAW_SPEECH_ASKING, DAW_SPEECH_LISTENING, DAW_SPEECH_ENDING, DAW_SPEECH_DONE };
int32_t daw_speech_start(const uint8_t *terms, size_t len);
void daw_speech_stop(void);   // the last words are still understood, then it is done
void daw_speech_cancel(void); // and forgets them
int32_t daw_speech_hold(void); // stops when the key that is down now is let go, unless that is at once. 0 if the key only repeats
int32_t daw_speech_state(int32_t *status, float *level);
int64_t daw_speech_text(uint8_t *out, size_t cap); // understood so far. The length, as above

// Text fields of a catalog entry.
// DAW_PLUGIN_ROLE is "effect", "instrument" or, for one that can be either, "both".
enum { DAW_PLUGIN_ID, DAW_PLUGIN_NAME, DAW_PLUGIN_MAKER, DAW_PLUGIN_KIND, DAW_PLUGIN_ROLE };

// Finds the installed Audio Unit and VST3 effects and instruments, and returns how many there are. Call it once.
uint32_t daw_plugin_scan(void);
// Returns the text's length, having written it only if it fits in `cap`.
int64_t daw_plugin_text(uint32_t ix, uint32_t field, uint8_t *out, size_t cap);
// Puts a plugin into the slot. What is there runs on until the new one is ready, and stays if that
// fails. Returns 0, an error, or DAW_PLUGIN_LOADING until daw_plugin_status says otherwise. `state` is
// what daw_plugin_state gave, or empty. A new plugin follows only automation that is set after it.
int32_t daw_plugin_insert(uint32_t bus, uint32_t slot, const uint8_t *id, size_t id_len, const uint8_t *state, size_t state_len);
int32_t daw_plugin_status(uint32_t bus, uint32_t slot);
void daw_plugin_remove(uint32_t bus, uint32_t slot);
// Forgets a plugin that is still loading. What it was to replace stays.
void daw_plugin_cancel(uint32_t bus, uint32_t slot);
// Moves a running plugin, editor and all, to another slot of its kind, whose plugin takes its place. With
// `shift`, on one bus, the plugins between move up instead. It fades out and in again over a chunk.
int32_t daw_plugin_move(uint32_t bus, uint32_t slot, uint32_t to_bus, uint32_t to_slot, uint32_t shift);
// Puts the plugins of all tracks in a new order: track `i` gets those of track `from[i]`, or none if
// that is UINT32_MAX. Plugins of tracks that are not in `from` are removed. One that was still loading
// is given up and has to be inserted again.
void daw_plugin_order(const uint32_t *from, size_t count);
void daw_plugin_set_bypass(uint32_t bus, uint32_t slot, uint32_t on);
// The state as text. Returns its length, having written it only if it fits in `cap`, or an error.
int64_t daw_plugin_state(uint32_t bus, uint32_t slot, uint8_t *out, size_t cap);
// Gives a running plugin a state that daw_plugin_state returned earlier.
int32_t daw_plugin_restore(uint32_t bus, uint32_t slot, const uint8_t *state, size_t state_len);
// Not 0 once after something may have changed the plugin's state and is over: 1 if only the plugin says
// so, 2 if the user did something in its editor. With `now`, without waiting for the end.
uint32_t daw_plugin_settled(uint32_t bus, uint32_t slot, uint32_t now);
// Whether its state is another one than daw_plugin_state returned last.
uint32_t daw_plugin_changed(uint32_t bus, uint32_t slot);
// Opens the plugin's own editor in a floating window, or brings it to the front.
int32_t daw_plugin_edit(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len);
uint32_t daw_plugin_editing(uint32_t bus, uint32_t slot); // whether that window is open
void daw_plugin_retitle(uint32_t bus, uint32_t slot, const uint8_t *title, size_t title_len);

// The parameters automation can drive, by index, and their values from 0 to 1 by id.
uint32_t daw_plugin_param_count(uint32_t bus, uint32_t slot);
int64_t daw_plugin_param_text(uint32_t bus, uint32_t slot, uint32_t ix, uint32_t *id, uint8_t *out, size_t cap);
float daw_plugin_param_get(uint32_t bus, uint32_t slot, uint32_t id);
void daw_plugin_param_set(uint32_t bus, uint32_t slot, uint32_t id, float value);
// Hands over what was moved in plugin editors since the previous call.
uint64_t daw_plugin_take_edits(DawPluginEdit *out, size_t cap);

// Replaces a bus's automation. Each lane's points must be sorted.
int32_t daw_audio_set_autos(uint32_t bus, const DawLane *lanes, size_t lane_count, const DawPoint *points, size_t point_count);

// The input devices, by index, and a number that changes whenever one comes or goes. Names are given as
// daw_plugin_text gives texts, or -1. DAW_LIVE asks for the name and the channels of the one that is
// chosen, -1 and 0 if it is not connected.
uint32_t daw_audio_input_setup(void);
int64_t daw_audio_input_name(uint32_t ix, uint8_t *out, size_t cap);
uint32_t daw_audio_input_channels(uint32_t ix);
// Chooses one by name, or with an empty name the system's default. An open input is opened anew.
int32_t daw_audio_input_choose(const uint8_t *name, size_t len);
// Until it is closed, daw_audio_poll opens the input again whenever it was lost, or could not be opened.
int32_t daw_audio_input_open(void);
void daw_audio_input_close(void);
// What a track listens to: a channel from 0, or that and the next, and whether it lets them be heard:
// never, while it is armed and nothing is played back, or always.
enum { DAW_MONITOR_OFF, DAW_MONITOR_AUTO, DAW_MONITOR_ON };
void daw_audio_set_track_input(uint32_t track, uint32_t channel, uint32_t stereo, uint32_t armed, uint32_t monitor);
// Peaks are the highest between the last two calls of daw_audio_poll.
void daw_audio_input_levels(uint32_t channel, uint32_t stereo, DawLevels *out);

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

int32_t daw_audio_source_load(const uint8_t *path, size_t path_len, DawClip *out);
// Forgets every source, and with them every track's regions.
void daw_audio_sources_clear(void);
// Replaces what a track plays.
int32_t daw_audio_set_regions(uint32_t track, const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count);
// Both write a bin per DAW_PEAK_FRAMES frames, which is an absolute peak for each channel in turn, and
// return how many bins were written. `cap` counts the floats.
uint64_t daw_audio_source_peaks(int32_t id, float *out, size_t cap);
uint64_t daw_audio_take_peaks(uint32_t ix, uint64_t first_bin, float *out, size_t cap); // of a file of the take
// Copies any audio file that the system can read into a 48 kHz float WAV.
int32_t daw_audio_file_copy(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len);

int32_t daw_midi_set_instrument(uint32_t track, uint32_t instrument);
void daw_midi_set_synth(uint32_t track, const void *params);
// Replaces a track's notes and controllers, each sorted by time.
int32_t daw_midi_set_notes(uint32_t track, const DawNote *notes, size_t count, const DawControl *controls, size_t control_count);
// Chooses the track that hears CoreMIDI and musical typing.
void daw_midi_set_live(uint32_t track);
// What of CoreMIDI a track listens to: sources with this name, or all if it is empty, and a channel from
// 1, or all if that is 0. Musical typing always gets through.
void daw_midi_set_filter(uint32_t track, const uint8_t *source, size_t source_len, uint32_t channel);
// The name of a connected source, by its place among them, as daw_plugin_text gives texts, or -1.
int64_t daw_midi_source_name(uint32_t ix, uint8_t *out, size_t cap);
uint32_t daw_midi_setup(void); // changes whenever a source comes or goes
// Ends every note, puts controllers to rest and stops what rings in the racks.
void daw_midi_panic(void);
// Sends one event to a track, or with DAW_LIVE as if it came from a keyboard.
void daw_midi_send(uint32_t track, uint32_t status, uint32_t a, uint32_t b);
// Plays a key of the computer keyboard until it is let go.
void daw_midi_type(uint32_t ch, uint32_t pitch, uint32_t velocity);
void daw_midi_type_stop(void);
// Hands over the events played since the previous call and returns how many there are.
uint64_t daw_midi_take_events(DawTakeEvent *out, size_t cap);
