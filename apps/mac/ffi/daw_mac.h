// Public C ABI of what only the Mac app has: its window and menus, plugins, inputs, MIDI devices and the
// remote control. Mirrored by `extern service daw.Audio` in src/engine/audio.blood, like the engine's in
// packages/engine/ffi/daw_audio.h, whose rules hold here too.
#pragma once
#include "../../../packages/engine/ffi/daw_audio.h"

enum {
    DAW_ERR_ASK_MISSING = -20040, // the program is not installed
    DAW_ERR_ASK_START = -20041,   // it could not be started or reached, or was ended
    DAW_ERR_ASK_TIME = -20042,    // no answer in time, or far too much of one
    DAW_ERR_ASK_URL = -20043,     // not an https address, or http on this Mac
    DAW_ERR_SPEECH_DENIED = -20050, // speech recognition is not allowed
    DAW_ERR_SPEECH_MODEL = -20051,  // this Mac cannot recognize speech by itself, or not now
    DAW_ERR_SPEECH_BUNDLE = -20052, // only the bundled app may ask to
    DAW_ERR_SPEECH_CUT = -20053,    // it could not go on listening. What was heard until then is kept
    DAW_ERR_SPEECH_FETCH = -20054,  // the model for speech could not be downloaded
    DAW_ERR_SPEECH_FETCHED = -20055, // no mistake: the model is there now, and the person has to talk again
    DAW_ERR_GATE_FOLDER = -20060, // the MCP socket's folder is not the user's own, or something else is in its place
    DAW_ERR_GATE_PATH = -20061,   // a socket's path has at most 103 bytes
    DAW_ERR_GATE_TAKEN = -20062,  // another CrimSound has it
};

// A parameter moved in a plugin's own editor.
enum { DAW_EDIT_BEGIN, DAW_EDIT_CHANGE, DAW_EDIT_END };
typedef struct {
    uint32_t bus, slot, param, phase;
    float value;
} DawPluginEdit;

// Names the app and gives it its icon, looked for in ./assets and beside the program.
void daw_app_setup(void);
// Shows the system's folder chooser. daw_app_chosen_folder hands the choice over once there is one.
enum { DAW_FOLDER_EXPORT = 0, DAW_FOLDER_SOUNDS = 1 }; // what it is for
void daw_app_choose_folder(uint32_t what);
int64_t daw_app_chosen_folder(uint32_t what, uint8_t *out, size_t cap);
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
// From now on the views of the window hear of right clicks, and of clicks with Control as if they were right ones.
void daw_app_take_control_clicks(uint64_t window);
// From now on a control says what it is when the pointer rests on it.
void daw_app_show_tips(void);
void daw_app_lyric_open(const uint8_t *data, size_t len);
int64_t daw_app_lyric_result(uint8_t *out, size_t cap);
// Makes a copy of a file of exactly `frames` frames at the engine's rate that lasts `stretch` times as long, sounds higher by
// `semitones`, is `gain` times as loud and with `reversed` plays backwards, in the background, one at a time. Its name has no file until it is whole. The poll says once how it ended:
// DAW_SHAPE_DONE, or a status below 0.
// With `bends`, pairs of a frame of the original as it is played and one of the copy, from 0 to both ends, it is stretched
// evenly only between them, and `stretch` does not count. At `anchors`, frames of the original in order, sounds begin that
// stay as they are. `sharp` puts beats together from pieces of the original; otherwise tones stay smooth.
enum { DAW_SHAPE_IDLE, DAW_SHAPE_RUNNING, DAW_SHAPE_DONE };
int32_t daw_shape_start(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len, uint64_t frames, double stretch, double semitones, double gain, uint32_t reversed, const uint64_t *bends, size_t bend_count, const uint64_t *anchors, size_t anchor_count, uint32_t sharp);
int32_t daw_shape_poll(void);
// Sing on this Mac, in the background. `job` is the caller's number for what comes of it.
void daw_app_sing_phrases(uint64_t job, const uint8_t *data, size_t len);
// Gives the recording `wav`, a path, another voice. `part` is "FIRST COUNT", which frames of it. Without a path it asks for
// a file.
void daw_app_vocal(uint64_t job, const uint8_t *part, size_t len, const uint8_t *wav, size_t wav_len);
// The path of the next WAV that was sung, and its length, which is 0 if there is none. `part` counts the job's phrases
// from 0. All parts of a job come at once.
int64_t daw_app_next_vocal(uint64_t *job, uint64_t *part, uint8_t *out, size_t cap);
// Whether what local vocals need is installed.
enum { DAW_LOCAL_MISSING = 0, DAW_LOCAL_INSTALLING = 1, DAW_LOCAL_READY = 2 };
uint32_t daw_app_vocals_state(void);
// Asks the user whether to install it, or shows how far that is. Does nothing if it is there.
void daw_app_vocals_setup(void);
// Splits a WAV into stems on this Mac, in the background, one at a time. `job` is the caller's number for it. While one is
// under way it asks whether to stop it.
void daw_app_split(uint64_t job, const uint8_t *path, size_t len);
// The folder with the stems of the next job that is done, and the length of its path, which is 0 if there is none. It is
// the caller's to remove. `percent` is how far the job under way is, or -1 if there is none.
int64_t daw_app_next_split(uint64_t *job, int32_t *percent, uint8_t *out, size_t cap);
// As those for vocals.
uint32_t daw_app_stems_state(void);
void daw_app_stems_setup(void);
// Looks into an audio file, in the background, one at a time. `listen` is for its key and its peaks, of the first 30 seconds.
enum { DAW_LOOK_IDLE, DAW_LOOK_RUNNING, DAW_LOOK_DONE };
typedef struct {
    uint64_t frames;   // at DAW_SAMPLE_RATE, whatever the project's
    int32_t status;
    uint32_t channels, once; // `once`: it says that it is no loop
    uint32_t beats;    // that it says it has, or 0
    float bpm;         // that it says, or 0
    int32_t root;      // of the key that is heard in it, from 0 for C, or -1
    uint32_t scale;    // MAJOR or MINOR of packages/dsp/tune.blood
    uint8_t key[32];   // that it says, as a text that ends in a NUL
} DawSoundFacts;
int32_t daw_app_look_start(const uint8_t *path, size_t len, uint32_t listen);
int32_t daw_app_look_state(void);
// Once it is done: what was found, and how many peaks, one for every DAW_PEAK_FRAMES frames.
uint64_t daw_app_look_take(DawSoundFacts *out, float *peaks, size_t cap);
// Plays a file through the master, in place of the one before, as soon as it is read: `stretch` times as long and then with
// exactly `frames` frames, or with 1 and 0 as it is, up to a minute of it.
int32_t daw_app_try_sound(const uint8_t *path, size_t len, double stretch, uint64_t frames, uint32_t loops);
void daw_app_hush_sound(void);
int32_t daw_app_tried(void); // to be asked often: DAW_PLUGIN_LOADING while it is read, 0, or once why it cannot be played
void daw_app_choose_audio(void);
// The same for one song that is to be split into stems.
void daw_app_choose_song(void);
void daw_app_choose_sets(void); // any number of Ableton Live Sets
// The path of the next file that was dropped or chosen, and its length, which is 0 if there is none.
int64_t daw_app_next_file(DawPlace *place, uint8_t *out, size_t cap);
// Lets the mouse button that is held drag a file of this name and content out of the window. 0, or why it cannot.
int32_t daw_app_drag_file(const uint8_t *name, size_t name_len, const uint8_t *data, size_t len);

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
void daw_app_ask_live(void); // for an Ableton Live Set, which is answered as a project to open
void daw_app_ask_save(const uint8_t *dir, size_t dir_len, const uint8_t *name, size_t name_len);
int64_t daw_app_next_answer(uint32_t *kind, uint8_t *out, size_t cap);

// The window's mark for unsaved changes, and its place on the screen, which only this side understands.
typedef struct {
    float x, y, w, h;
} DawFrame;
void daw_app_mark(uint32_t edited);
uint32_t daw_app_frame(DawFrame *out);
void daw_app_set_frame(const DawFrame *frame);
// Bounces the icon in the Dock once, unless the app is in front.
void daw_app_attention(void);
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
// Writes pages of sheet music as a PDF, from the text that `page_text_of` in packages/notation makes of them.
int32_t daw_app_write_pdf(const uint8_t *path, size_t path_len, const uint8_t *pages, size_t len);
void daw_app_copy(const uint8_t *text, size_t len); // UTF-8, to the clipboard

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

// The MCP server's socket (gate.m), for programs of the same user on this Mac. Nothing is there until daw_gate_start.
// Messages are lines, of at most 262144 bytes. What arrives wakes the UI and waits for daw_gate_next.
enum { DAW_GATE_OFF, DAW_GATE_ON };
// Makes the socket's folder if need be. Fails with a DAW_ERR_GATE_* or errno.
int32_t daw_gate_start(const uint8_t *path, size_t path_len);
void daw_gate_stop(void); // closes every connection and removes the socket
int32_t daw_gate_state(uint32_t *clients); // DAW_GATE_*, and how many have said something
// The next line's length, or 0. `first` tells that it is its connection's first. -1 once a connection has ended.
int64_t daw_gate_next(uint32_t *link, uint32_t *first, uint8_t *out, size_t cap);
void daw_gate_send(uint32_t link, const uint8_t *text, size_t text_len);
void daw_gate_close(uint32_t link); // once what was sent has gone out
int64_t daw_gate_helper(uint8_t *out, size_t cap); // the path of crimsound-mcp beside this program, there or not, or 0

// Asking a program or a web service for text (ask.m): one question in each of two slots at a time. Lists are texts that
// each end in a NUL. The end of a question wakes the UI, and the answer waits until the next one.
enum { DAW_ASK_IDLE, DAW_ASK_RUNNING, DAW_ASK_DONE };
int32_t daw_ask_find(const uint8_t *name, size_t len); // 1 if there is a program of that name, or at that whole path
int64_t daw_ask_where(const uint8_t *name, size_t len, uint8_t *out, size_t cap); // its whole path's length, 0 if there is none; more than `cap` leaves `out` as it was
// `env` has NAME=value to add to the app's own environment, `unset` names to take out of it.
int32_t daw_ask_run(uint32_t slot, const uint8_t *name, size_t name_len, const uint8_t *args, size_t args_len, const uint8_t *env, size_t env_len, const uint8_t *unset, size_t unset_len, const uint8_t *input, size_t input_len, double seconds);
// In `headers`, each "Name: value", {key} stands for the key called `key` in the keychain.
int32_t daw_ask_post(uint32_t slot, const uint8_t *url, size_t url_len, const uint8_t *headers, size_t headers_len, const uint8_t *key, size_t key_len, const uint8_t *input, size_t input_len, double seconds);
// DAW_ASK_*. `status` of one that is done is what the program ended with, the service's HTTP status unless it is 2xx, or a DAW_ERR_*.
int32_t daw_ask_state(uint32_t slot, int32_t *status);
// The answer, or with `which` 1 what went wrong. Its length, even if that is more than `cap`; then `out` stays as it was.
int64_t daw_ask_read(uint32_t slot, uint32_t which, uint8_t *out, size_t cap);
void daw_ask_cancel(uint32_t slot);
int32_t daw_ask_token(uint8_t *out, size_t cap); // fills it with random letters and digits: 0, or why it could not
int32_t daw_ask_key_set(const uint8_t *name, size_t name_len, const uint8_t *key, size_t key_len); // an empty key deletes it
int32_t daw_ask_key_has(const uint8_t *name, size_t name_len);

// Speech to text on this Mac (speech.m). `terms` are words to expect, one to a line. With `dictation` it is the system's
// Dictation that listens, which has to be turned on, and not crimsound-listener. It does too where that cannot run.
enum { DAW_SPEECH_IDLE, DAW_SPEECH_ASKING, DAW_SPEECH_LISTENING, DAW_SPEECH_ENDING, DAW_SPEECH_DONE };
int32_t daw_speech_start(const uint8_t *terms, size_t len, uint32_t dictation);
int32_t daw_speech_fetching(void); // how much of the model is downloaded, in percent, or -1 if none is
// It listens until it is told to stop, however long the person pauses.
void daw_speech_stop(void);   // the last words are still understood, then it is done
void daw_speech_cancel(void); // and forgets them
int32_t daw_speech_hold(void); // stops when the key that is down now is let go, unless that is at once. 0 if the key only repeats
// Opens the page of System Settings where what `why` says is put right: DAW_ERR_SPEECH_MODEL, _SPEECH_DENIED or _MIC_DENIED.
void daw_speech_settings(int32_t why);
int32_t daw_speech_state(int32_t *status, float *level);
int64_t daw_speech_text(uint8_t *out, size_t cap); // understood so far. The length, as above
// Reads a text out, in place of the last one. Not during a take, nor while an input or the recognizer listens: it stops
// by itself when one begins.
void daw_speech_say(const uint8_t *text, size_t len);
void daw_speech_hush(void);
uint32_t daw_speech_saying(void);
// The recording of a phrase of the guide track's voice. The length of its path, or 0 if it is not there.
int64_t daw_guide_path(const uint8_t *phrase, size_t len, uint8_t *out, size_t cap);

// Text fields of a catalog entry.
// DAW_PLUGIN_ROLE is "effect", "instrument" or, for one that can be either, "both". DAW_PLUGIN_PLACE is an Audio Unit's id
// or the path of a VST3 bundle, which has no id, maker or kind of its own yet: only loading it tells what is in it.
// DAW_PLUGIN_STAMP is another one once the plugin is.
enum { DAW_PLUGIN_ID, DAW_PLUGIN_NAME, DAW_PLUGIN_MAKER, DAW_PLUGIN_KIND, DAW_PLUGIN_ROLE, DAW_PLUGIN_PLACE, DAW_PLUGIN_STAMP };

// Finds the installed Audio Unit effects and instruments and the VST3 bundles, and returns how many there are. It loads
// none of them.
uint32_t daw_plugin_scan(void);
// Tries what is at a place in a process of its own (plugin_check.m), several at once. Returns a ticket, 0 if no more can be
// tried now, or -1 if none can be: the checker is missing, or it was started too often since the launch.
int32_t daw_plugin_check(const uint8_t *place, size_t len);
// The next one that is over: how it ended, and its report, whose length is returned. If that is more than `cap`, ask
// again with more room. `ticket` is 0 if none is over. A report has lines of JSON: {"plugins":[...]} once it is loaded,
// and {"status":N} once all was tried.
enum { DAW_CHECK_DONE, DAW_CHECK_CRASHED, DAW_CHECK_HUNG };
int64_t daw_plugin_checked(uint32_t *ticket, int32_t *verdict, uint8_t *out, size_t cap);
// What daw_plugin_insert has to know of a plugin: the bundle that it is in, if it is a VST3, and why it may not be used, or
// 0. One it was never told of is looked for among the Audio Units.
void daw_plugin_know(const uint8_t *id, size_t id_len, const uint8_t *path, size_t path_len, int32_t status);
void daw_plugin_know_none(void);
// Keeps a file in this folder that says, after a crash, which plugin was at work: "loading ID" or "running ID". It is
// locked while the app runs, and goes when the app ends as it should.
int32_t daw_plugin_note(const uint8_t *folder, size_t len);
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
// The presets that a running plugin comes with: their names, one to a line. Returns the text's length, having written it only if it fits.
int64_t daw_plugin_presets(uint32_t bus, uint32_t slot, uint8_t *out, size_t cap);
// Loads one by its place. What that did is a change by the user: daw_plugin_settled tells once it has settled.
int32_t daw_plugin_load_preset(uint32_t bus, uint32_t slot, uint32_t ix);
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

// The output devices, by index, and a number that changes whenever one comes or goes or another one is in use. Names are
// given as daw_plugin_text gives texts, or -1. DAW_LIVE asks for the name of the one in use.
uint32_t daw_audio_output_setup(void);
int64_t daw_audio_output_name(uint32_t ix, uint8_t *out, size_t cap);
uint32_t daw_audio_output_channels(uint32_t ix);
// Plays to a device by name, the left side on its channel `left` from 0 and the right on the next, or with an empty
// name to the system's default. That is also used while the device is not connected.
int32_t daw_audio_output_choose(const uint8_t *name, size_t len, uint32_t left);

// How the output device in use runs, all 0 without one.
typedef struct {
    float rate;       // Hz
    uint32_t frames;  // that it asks for at a time, at its rate
    uint32_t least, most; // that it could
    float latency_ms; // from when a block begins to be rendered until it is heard
} DawOutputTiming;
void daw_audio_output_timing(DawOutputTiming *out);
// Asks for so many frames at a time, as near as the device can, or with 0 for as many as it had before. Opens it again.
int32_t daw_audio_output_frames(uint32_t frames);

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

// What of CoreMIDI a track listens to: sources with this name, or all if it is empty, and a channel from
// 1, or all if that is 0. Musical typing always gets through.
void daw_midi_set_filter(uint32_t track, const uint8_t *source, size_t source_len, uint32_t channel);
// The name of a connected source, by its place among them, as daw_plugin_text gives texts, or -1.
int64_t daw_midi_source_name(uint32_t ix, uint8_t *out, size_t cap);
uint32_t daw_midi_setup(void); // changes whenever a source comes or goes
// The same by the place that a source keeps while it is connected, below DAW_MIDI_PLACES. Empty if there is none.
#define DAW_MIDI_PLACES 64
int64_t daw_midi_place_name(uint32_t place, uint8_t *out, size_t cap);
// What a track with DAW_HARDWARE_INSTRUMENT plays: the destination of this name, on a channel from 1. Nothing while it is not
// connected, or with an empty name.
void daw_midi_set_out(uint32_t track, const uint8_t *to, size_t len, uint32_t channel);
// The switches of the ports, as names, one to a line. Sources that no track hears, and those whose controls work nothing here,
// so that all they send is played. Destinations that no track plays, and those that get the clock with start and stop.
void daw_midi_set_inputs(const uint8_t *not_played, size_t not_played_len, const uint8_t *not_learned, size_t not_learned_len);
void daw_midi_set_outputs(const uint8_t *not_played, size_t not_played_len, const uint8_t *clock, size_t clock_len);
// A number for a destination's name, from 1, which it keeps whether it is connected or not: that of `DawLane.port`. 0 if there
// are too many. And a message to it at once, not from a track but from the app itself. 0 if it did not go.
uint32_t daw_midi_port(const uint8_t *name, size_t len);
uint32_t daw_midi_tell(uint32_t port, uint32_t status, uint32_t a, uint32_t b);
// The sources whose clock may be followed, as names, one to a line, and how many ms later than each of them the song is to be.
void daw_midi_set_clocks(const uint8_t *names, size_t len, const float *ms, size_t count);
// Whether the clock (follow.c) works the transport: not at all, or its start, stop and place do. With DAW_FOLLOW_STARTS it is let
// go of until it starts or goes on the next time.
enum { DAW_FOLLOW_OFF, DAW_FOLLOW_ON, DAW_FOLLOW_STARTS };
void daw_midi_follow(uint32_t how);
// Puts the playhead at a beat while the clock does not play either, or where the clock has said meanwhile. False if it plays.
uint32_t daw_midi_follow_rest(double beat);
// Has the song play as if `beat` had been heard at `host`, if the clock plays.
void daw_midi_follow_join(double beat, uint64_t host);
// What the clock says that is followed. `beat` counts quarter notes from its last start or jump until what is to be heard at
// `host`; `from` is where the song was then, or below 0 for where the playhead stood. `losses` counts how often it fell
// silent while it played, which stops the song, and `starts` its starts and jumps.
typedef struct {
    double beat, from, bpm;
    uint64_t host;
    uint32_t place; // of the source, or DAW_MIDI_PLACES for none
    uint32_t ticks, known, rolling; // `known`: there were enough of them for a tempo
    uint32_t starts, losses;
} DawFollow;
void daw_midi_follow_state(uint64_t host, uint64_t now, DawFollow *out); // 0 stands for the present
// For tests: makes a time the present, in seconds, and gives it as the host's. 0 ends that.
uint64_t daw_midi_follow_test(double seconds);
// Audio MIDI Setup, the only place where macOS lets network sessions be set up.
void daw_midi_open_setup(void);
int64_t daw_midi_out_name(uint32_t ix, uint8_t *out, size_t cap); // as daw_midi_source_name; daw_midi_setup tells of these too
// For tests, without CoreMIDI: there are destinations "Device 0" and on, a message is pushed as the engine does, 0 as its
// status letting go, and what was sent since the last call is given.
typedef struct {
    uint64_t at;
    uint32_t place;
    uint8_t status, a, b, spare;
} DawSent;
void daw_midi_out_test(uint32_t devices);
void daw_midi_out_push(uint32_t track, uint32_t status, uint32_t a, uint32_t b);
uint64_t daw_midi_out_sent(DawSent *out, size_t cap);
// After `daw_midi_set_routes`: what gets to CrimSound Bus by way of other tracks must not come from there.
void daw_midi_in_follow_routes(void);
// For tests: the sources are CrimSound Bus and then "Device 1" and on, and which places a track hears, a bit for each.
void daw_midi_in_test(uint32_t devices);
uint64_t daw_midi_in_heard(uint32_t track);
// What the source at a place no longer plays, but gives to daw_surface_take: for each of 16 channels two words with a bit
// per controller, two with a bit per key, and one for the bend.
#define DAW_CLAIM_WORDS 80
void daw_surface_claim(uint32_t place, const uint64_t *words, size_t count);
// While something is learned, whatever is moved or struck goes there.
enum { DAW_LEARN_NOTHING, DAW_LEARN_ANY };
void daw_surface_learn(uint32_t what);
// A control that was moved, from 0 to 1, a key that was struck, or with a value of 0 let go, or a command of MMC as `number`.
enum { DAW_SURFACE_CONTROL, DAW_SURFACE_KEY, DAW_SURFACE_BEND, DAW_SURFACE_MACHINE };
typedef struct {
    uint32_t source, kind, channel, number;
    float value;
} DawSurfaceEvent;
uint64_t daw_surface_take(DawSurfaceEvent *out, size_t cap);
// Plays a key of the computer keyboard until it is let go.
void daw_midi_type(uint32_t ch, uint32_t pitch, uint32_t velocity);
void daw_midi_type_stop(void);
