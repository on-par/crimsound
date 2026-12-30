// The engine's inside: shared between its own files and those of the program around it. What the program has to bring
// is at the end.
#pragma once
#include "daw_audio.h"
#include <math.h>
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdbool.h>

// One stderr line per event: operation, then the status as a number and, if printable, a FourCC.
// Main thread, or any other that may block.
void daw_log(const char *level, const char *op, int32_t status, const char *detail);

// The same line from a thread that may not: it is queued, and written by the next daw_audio_poll.
// Each thread has a queue of its own. The texts must be literals.
// NOTE_RENDER is for whichever thread works on a block: its helpers get one each.
#define POOL_MOST 12 // threads for one block, the one that renders included
typedef enum { NOTE_RENDER, NOTE_INPUT, NOTE_HELPERS, NOTE_THREADS = NOTE_HELPERS + POOL_MOST - 1 } NoteThread;
void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail);

// diag.c: the counters behind the diagnostics panel. Any thread may add to one.
typedef enum { DIAG_OVERLOADS, DIAG_UNDERRUNS, DIAG_ALLOCATIONS, DIAG_NOTES, DIAG_MIDI, DIAG_LOUDNESS, DIAG_RESTARTS, DIAG_INPUT, DIAG_COUNTS } Diag;
void diag_add(Diag what, uint32_t n);
uint32_t diag_total(Diag what); // since the app started, whatever was reset
void diag_init(void);
void diag_free(void);
// Around each of the device's blocks: until its end, allocations on this thread are counted.
void diag_begin_render(void);
void diag_end_render(uint64_t ns, float load);
void diag_helper(uint32_t ix, bool on); // on a thread that helps with them, which must not allocate either

// Zeroed memory whose pages are all there already, for state the audio thread will write.
void *alloc_touched(size_t bytes);

// packages/dsp/dsp.blood, called on the audio thread. Whatever is in packages/dsp takes the rate its audio is at as `rate`, in frames per
// second. `space` may be NULL with `space_len` 0, else it has at least daw_dsp_space(rate) floats.
// `devices` are the effects to run, by their numbers in packages/dsp/chain.blood and in this order; the others stay as they are.
// So may `scope`, which else takes 2 * `l_len` floats: the audio before the EQ, then after it, in mono. And so may the keys, else as many
// interleaved floats: what the compressor and the gate listen to instead of the audio itself.
float daw_dsp_strip(void *state, const void *params, const uint32_t *devices, size_t device_count, float rate, float tempo, float *space, size_t space_len,
                    float *l, size_t l_len, float *r, size_t r_len, float *scope, size_t scope_len,
                    const float *comp_key, size_t comp_len, const float *gate_key, size_t gate_len);
// Those that the engine has to know of. The tuning is the only one that delays.
enum { TUNE_DEVICE = 0, GATE_DEVICE = 2, EQ_DEVICE = 3, ESS_DEVICE = 4, COMP_DEVICE = 5, MULTI_DEVICE = 6 };
// What the tuning in a rack hears and the note it moves that to, as MIDI notes, or 0. On the audio thread.
void daw_dsp_pitch(const void *state, float *pitch, float *note);
// The most that the gate, the de-esser and the four bands' compressor took away in the last call of daw_dsp_strip, in dB. On the audio thread.
void daw_dsp_dynamics(const void *state, float *gate, float *ess, float *bands, size_t count);
// packages/dsp/tune.blood: the delay a rack's settings cause, if it has its `space`.
uint32_t daw_dsp_latency(const void *params, float rate);
// How many floats the lines of a strip take.
uint64_t daw_dsp_space(float rate);

// One MIDI message, `offset` frames into the chunk being rendered.
typedef struct {
    uint32_t offset;
    uint8_t status, a, b, spare;
} DawMidi;

// packages/dsp/note_fx.blood, called on the audio thread: a track's MIDI effects. `beat` is below 0 while the transport
// stands still, and `let_go` says that it has stopped or jumped.
uint64_t daw_note_fx(void *state, const void *params, uint32_t scale, double beat, double per_beat, bool let_go, const DawMidi *events, size_t count, DawMidi *out, size_t cap, uint64_t n);

// packages/dsp/synth.blood, called on the audio thread. Adds to `l` and `r`. False if it had to be reset.
// `beat` is where the transport is at the first frame, or below 0 while it stands still. `sound` has the samples of a
// sampler's sound, `own` how they are played, `pack` the downloaded sounds, if they are there. What pads send is added to `send_l` and `send_r`, which are empty for none.
bool daw_synth_render(void *state, const void *params, const DawOwnSound *own, const float *sound, size_t sound_len, float rate, double tempo, double beat, const DawMidi *events, size_t count, const uint8_t *bank, size_t bytes, const uint8_t *pack, size_t pack_len, float *l, size_t l_len, float *r, size_t r_len, float *send_l, size_t send_l_len, float *send_r, size_t send_r_len);

// packages/dsp/params.blood, called on the audio thread: a lane's height at a frame, from 0 to 1 (just before
// that frame if `before`), and what such a height means to its target.
float daw_auto_at(const DawPoint *points, size_t count, uint64_t at, uint32_t before);
float daw_auto_value(uint32_t kind, uint32_t param, float height);

// packages/dsp/limiter.blood, called on the audio thread, and the delay its settings cause.
float daw_limiter(void *state, const void *params, float rate, float *l, size_t l_len, float *r, size_t r_len);
uint32_t daw_limiter_latency(const void *params, float rate);
// The same with settings of its own, to bring a mix to a loudness, never on the audio thread. The state begins as zeros.
void daw_limiter_to(void *state, float drive_db, float ceiling_db, float rate, float *l, size_t l_len, float *r, size_t r_len);
uint32_t daw_limiter_to_latency(float rate);

// packages/dsp/loudness.blood. The tap runs on the audio thread; it is true when a block of 100 ms is in `out`.
typedef struct {
    double left, right;
    float true_peak, sample_peak, correlation;
} LoudnessBlock;
typedef struct {
    float momentary, short_term, integrated, true_peak, sample_peak, correlation;
} Loudness;
bool daw_loudness_tap(void *tap, float rate, const float *l, size_t l_len, const float *r, size_t r_len, LoudnessBlock *out);
void daw_loudness_add(void *stats, const LoudnessBlock *block);
void daw_loudness_end(void *tap, void *stats, float rate); // the peaks of what never filled a block
void daw_loudness_read(const void *stats, Loudness *out);

// packages/dsp/analysis.blood, never on the audio thread. A block begins and ends with one of the loudness.
void daw_sound_tap(void *ear, float rate, const float *l, size_t l_len, const float *r, size_t r_len);
void daw_sound_take(void *ear, float rate, const LoudnessBlock *loud, void *out);

// Where the playhead is, and since when. Kept by whoever renders. A jump is any start, stop or seek.
typedef struct {
    uint64_t pos;
    bool rolling;
    uint64_t since; // frames rendered since the last jump
    uint64_t was_pos;
    bool was_rolling;
    bool offline;
} Clock;
void clock_set(Clock *c, uint64_t pos, bool rolling); // before each chunk
void clock_advance(Clock *c, uint32_t n);             // after it
// What the clock showed `lag` frames ago, so what audio that is late by as much belongs to.
Clock clock_behind(const Clock *c, uint32_t lag);

// automation.c
#define AUTO_STEP 32 // automated settings are renewed at least this often, and at every point
#define MAX_LANES 64
typedef struct Autos {
    struct Autos *next_retired;
    uint64_t retired_at;
    uint64_t serial;  // rises with every list
    uint32_t kinds;   // a bit per DAW_AUTO_* that some lane drives
    uint32_t slots;   // a bit per plugin slot that some lane drives
    uint32_t count;
    bool sent; // some lane goes out as MIDI
    DawLane lanes[MAX_LANES];
    DawPoint points[];
} Autos;
const Autos *autos_of(uint32_t bus); // valid until the end of the block, or NULL
uint64_t autos_serial(void); // main thread: that of the newest list
// The end of the stretch that begins `from` frames into a chunk of `n` at `pos`.
uint32_t autos_step(const Autos *a, uint64_t pos, bool rolling, uint32_t from, uint32_t n);
static inline float lane_height(const Autos *a, const DawLane *lane, uint64_t at, bool before) {
    return daw_auto_at(a->points + lane->first, lane->count, at, before);
}
// Sends the lanes that go out as MIDI, for a chunk that is heard: each a step of its controller at a time, wherever the
// playhead is, and where it stands whenever playing starts.
void autos_send(const Clock *c, uint32_t n);
void autos_tell(void); // any thread: once more from where they stand, as whoever listens may be new
void autos_poll(void);
void autos_free(void);

// engine.c: how many frames are a second. Any thread. It changes only while nothing renders and there are no sources; what may run
// beside that, such as a job on a file, reads it once.
int32_t engine_rate(void);
static inline uint64_t ns_of_frames(uint64_t frames) {
    const uint64_t rate = (uint64_t)engine_rate();
    return frames / rate * 1000000000 + frames % rate * 1000000000 / rate;
}

// As many frames as last as long as so many do at 48 kHz, and the share of its way that a glide goes per frame where that is `k` there.
static inline uint32_t frames_at(uint32_t frames) { return (uint32_t)(((uint64_t)frames * (uint32_t)engine_rate() + DAW_SAMPLE_RATE / 2) / DAW_SAMPLE_RATE); }
static inline float share_at(float k) { return engine_rate() == DAW_SAMPLE_RATE ? k : 1 - powf(1 - k, (float)DAW_SAMPLE_RATE / (float)engine_rate()); }

double tempo_at(uint64_t frame, double *beat); // below
DawSignature signature_at(double beat);        // below

// A place on the timeline as plugins and automation see it.
typedef struct {
    uint64_t pos;
    bool rolling, offline;
    double tempo, beat; // quarter notes per minute there, and how many of them into the music it is
    DawSignature bar;   // the bar it is in, from its own beginning
    const Autos *autos; // of the plugin's bus, or NULL
} PluginTime;
// The time of audio that is `lag` frames late.
static inline PluginTime time_behind(const Clock *c, uint32_t lag, const Autos *autos) {
    Clock then = clock_behind(c, lag);
    double beat, tempo = tempo_at(then.pos, &beat);
    return (PluginTime){then.pos, then.rolling, c->offline, tempo, beat, signature_at(beat), autos};
}

// pool.m: several threads for the work of a block
typedef struct Pool Pool;
typedef void PoolJob(void *ctx, uint32_t i);
// Audio thread: does jobs 0 to `count`, which must not depend on each other, and returns once all are done. With NULL it
// does them itself, one after the other.
void pool_run(Pool *p, PoolJob *job, void *ctx, uint32_t count);
Pool *pool_now(bool offline);                    // the one for this block, or NULL if it is not worth it
void pool_end_block(uint64_t ns, double block_ns); // how long the block took, and how long it lasts
uint32_t pool_here(void);                        // which of its threads this is, 0 for the one that renders
void pool_begin_offline(void);                   // around a bounce, on its thread
void pool_end_offline(void);
void pool_stop(void);                            // once nothing renders any more
// Main thread, when a device was opened: its workgroup (an os_workgroup_t), or NULL, and how long its blocks last.
void pool_set_group(void *workgroup, double block_seconds);

// buses.c: strips, sends and meters
int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes);
// Gives each rack that has lines of audio those that the engine's rate takes. Only while nothing renders.
void buses_respace(void);
void buses_free(void);           // once nothing renders any more
void buses_reset(void);          // to silence, while nothing renders
void buses_greet(void);          // on a thread that is about to render for the first time
void buses_hush(void);           // to silence, while it renders: the racks forget what still rings
void buses_report_faults(void);
// Where a bounce wants tracks, returns and groups copied to, as they leave their faders. NULL for the others.
typedef struct {
    float *l[DAW_BUSES], *r[DAW_BUSES];
    float *early_l[DAW_MAX_TRACKS], *early_r[DAW_MAX_TRACKS]; // tracks before their mute and fader
} Taps;
// Mixes `n` <= CHUNK frames of every track, return, group and the master into `l` and `r`. Real-time safe.
void buses_render(const Clock *c, bool click, const Taps *taps, float *l, float *r, uint32_t n);
float buses_master_gain(void);
// What the last chunk has for a channel of the device, from 0, beside the master: NULL if nothing goes there. Audio thread.
const float *buses_out(uint32_t channel);
bool buses_goes_out(uint32_t bus); // whether it goes to outputs of its own
uint32_t buses_latency(uint32_t bus); // what its rack delays, in frames
uint32_t buses_through(uint32_t track); // the group it is heard through, from 1, or 0
void buses_add_levels(uint32_t meter, const float *l, const float *r, uint32_t frames);

// delays.c: delay compensation, and the order the buses are rendered in. Whatever a rack, a plugin or the limiter delays,
// the paths beside it are delayed as well, so that everything meets in time: tracks before their faders, groups before
// theirs beside the tracks that go past them, and the direct sound and the returns before the master.
//
// Tracks and groups are rendered in stages: some tracks, then the groups that have all of theirs. Without sidechains there
// is one. A track whose compressor listens to a group is in a stage after that of the group, and all that the stages before
// have mixed waits for it.
#define SLOTS (DAW_INSTRUMENT_SLOT + 1)
#define MAX_DELAY 65024 // a line's 65536 frames less a chunk
#define STRIPS (DAW_MAX_TRACKS + DAW_MAX_GROUPS)
#define STAGES (DAW_MAX_GROUPS + 1)
#define TAP_PRE 1u
#define TAP_POST 2u
typedef struct {
    uint32_t tracks, groups;       // how many of each, as they follow in `order`
    uint32_t hop, gather;          // what the mix so far waits before its tracks, and before its groups
    uint32_t at_tracks, at_groups; // how late the signal is at the faders of each
} Stage;
typedef struct {
    uint32_t from, pre, wait; // the bus listened to, from 1, or 0 for none, and what it waits for its listener
} Key;
typedef struct Plan {
    struct Plan *next_retired;
    uint64_t retired_at;
    uint32_t racks[DAW_BUSES];        // what each rack delays, which is its tuning
    uint8_t chain[DAW_BUSES][DAW_CHAIN]; // the order of a bus's devices, counted from 1. 0 is before the first plan
    uint32_t leads[DAW_BUSES][DAW_KEYS]; // what the devices before its compressor and its gate delay
    uint32_t slots[DAW_BUSES][SLOTS]; // what each plugin delays
    uint32_t waits[DAW_BUSES];        // what a track or group waits before its rack for what it listens to
    uint32_t arrive[DAW_BUSES];       // how late the signal is as it comes into a rack
    uint32_t faders[DAW_BUSES];       // how late it leaves a bus. For tracks and groups that is at their faders
    uint32_t leave[DAW_BUSES];        // how late it is behind the plugins, before it waits for the others
    uint32_t pads[DAW_BUS_MASTER];    // what a track, return or group waits after its rack and plugins
    Key keys[DAW_BUSES][DAW_KEYS];
    uint32_t taps[DAW_BUSES];         // TAP_PRE and TAP_POST: how a bus is listened to
    uint32_t order[STRIPS];           // tracks and groups as they are rendered
    uint32_t stage_count;
    Stage stages[STAGES];
    uint32_t outs[DAW_BUS_MASTER];    // what a bus with outputs of its own waits for the master to come to its output
    uint32_t direct;                  // what the direct sound of tracks and groups waits for the returns
    // How late the signal is as the returns come in, at the master's fader, and at the output.
    uint32_t groups, returns, master, total;
} Plan;
const Plan *plan_now(void);  // valid until the end of the block
// Main thread: works out a new plan if a latency has changed, and puts it in place.
void plan_update(void);
void plan_poll(void);
void delays_reset(void);     // to silence, while nothing renders
void delays_free(void);      // once nothing renders any more

typedef struct {
    _Atomic(float *) frames; // interleaved; published once, freed at shutdown
    uint32_t at, delay;      // audio thread only
} Line;
// `past_lines` and `feed_lines` hold what goes to the master and the returns while it waits for a stage's tracks, and then for its
// groups; `hold_lines` what goes into a group that a later stage renders.
extern Line send_lines[DAW_MAX_TRACKS], out_lines[DAW_BUS_MASTER], pad_lines[DAW_BUS_MASTER], wait_lines[DAW_BUS_MASTER], key_lines[DAW_BUSES][DAW_KEYS], past_lines[STAGES][2],
    feed_lines[STAGES][2][DAW_MAX_AUX], hold_lines[STAGES][DAW_MAX_GROUPS], direct_line, dry_lines[DAW_BUSES][DAW_INSERTS];
bool line_prepare(Line *line);
// Delays `n` <= CHUNK frames in place, crossfading if the delay has changed. A line that was never
// prepared passes them on.
void line_run(Line *line, uint32_t delay, float *l, float *r, uint32_t n);

// master.c: the limiter and the loudness meter behind the master's fader
int32_t master_init(const DawSizes *sizes);
uint64_t master_ear_bytes(void); // of what daw_sound_tap takes, and of a block of daw_sound_take
uint64_t master_block_bytes(void);
void master_free(void);
void master_reset(void);     // to silence, while nothing renders
void master_limit(const PluginTime *now, float *l, float *r, uint32_t n); // follows the master's automation
void master_listen(const float *l, const float *r, uint32_t n);
uint32_t master_latency(void);
void master_poll(void);
// Audio thread: fades between the mix and the reference, whose place in time is `c`'s.
void master_compare(const Clock *c, float *l, float *r, uint32_t n);
void master_wait_measured(void); // only for shutdown
uint64_t master_limiter_bytes(void);
uint64_t master_tap_bytes(void);
uint64_t master_stats_bytes(void);

// preview.c: a sound that is tried out
void preview_mix(const Clock *c, float *l, float *r, uint32_t n); // audio thread: adds it to what goes into the master
int32_t preview_give(float *stereo, uint64_t frames, bool loops); // main thread: plays it in place of the last one, and owns it
void preview_poll(void); // frees what the renderer has let go of
void preview_free(void); // once nothing renders any more

// record.c: takes. What it reads the input from is in input.h
int32_t record_status(void); // why the take cannot go on, or 0
void record_quit(void);

// bounce.c
void bounce_poll(void);
void bounce_stop(void);      // cancels and waits, for shutdown
bool bounce_running(void);
void bounce_silence(bool offline); // puts all that sounds back to silence, while nothing renders. Plugins are told what they render for next

// midi.c
// Some of the tracks, a bit each.
typedef struct { uint64_t w[(DAW_MAX_TRACKS + 63) / 64]; } TrackSet;
#define TRACK_WORDS (sizeof(TrackSet) / sizeof(uint64_t))
static inline bool track_in(const TrackSet *s, uint32_t t) { return s->w[t / 64] >> (t % 64) & 1; }
static inline void track_add(TrackSet *s, uint32_t t) { s->w[t / 64] |= 1ull << (t % 64); }
static inline void track_drop(TrackSet *s, uint32_t t) { s->w[t / 64] &= ~(1ull << (t % 64)); }
// The first from `t` on, or DAW_MAX_TRACKS.
static inline uint32_t track_next(const TrackSet *s, uint32_t t) {
    for (uint32_t i = t / 64; i < TRACK_WORDS; i++) {
        uint64_t left = s->w[i] & (i == t / 64 ? ~0ull << (t % 64) : ~0ull);
        if (left) return i * 64 + (uint32_t)__builtin_ctzll(left);
    }
    return DAW_MAX_TRACKS;
}
static inline bool track_any(const TrackSet *s) { return track_next(s, 0) < DAW_MAX_TRACKS; }
static inline bool track_meets(const TrackSet *a, const TrackSet *b) {
    uint64_t both = 0;
    for (uint32_t i = 0; i < TRACK_WORDS; i++) both |= a->w[i] & b->w[i];
    return both != 0;
}
static inline bool track_within(const TrackSet *a, const TrackSet *b) {
    uint64_t beyond = 0;
    for (uint32_t i = 0; i < TRACK_WORDS; i++) beyond |= a->w[i] & ~b->w[i];
    return beyond == 0;
}
int32_t midi_init(const DawSizes *sizes);
void midi_poll(void); // frees note lists the renderer has let go of, and logs faults
void midi_free(void); // once nothing renders any more
void midi_drop_sounds(void); // no track plays a source any more, two blocks from now
// Audio thread: first the block, then each chunk of it, then each track. In a take, `pos` counts on
// through the passes of the loop.
// What the pads of a track sent in this chunk, and to which return. False if none does.
bool midi_sends(uint32_t track, float **l, float **r, uint32_t *aux);
void midi_begin_block(uint64_t pos, uint32_t frames, uint64_t output_time);
void midi_begin_offline(uint32_t n); // instead of the two above: live events are ignored
void midi_reset(void);         // to silence, while nothing renders
void midi_begin_chunk(uint32_t from);
// Sends the hardware's clock for a chunk that is heard, with start, stop and the place in the song.
void midi_clock(const Clock *c, uint32_t n);
// When what is `offset` frames into the chunk is heard, less how late in frames what plays it is.
uint64_t midi_heard_at(uint32_t offset, uint32_t lateness);
uint32_t midi_lateness(uint32_t track); // of the hardware it plays, in frames, or 0
// In two steps: what the track's instrument is to be sent, one track after the other, since live players share a list, and
// then its sound, which may be worked out beside that of other tracks. The first step takes tracks in the order of `midi_order`,
// all of them before the second: a track may hear what others play. One that is `shut` is not heard by them.
const uint32_t *midi_order(void);
void midi_collect(uint32_t track, const PluginTime *now, bool muted, bool shut, uint32_t n);
void midi_render(uint32_t track, const PluginTime *now, float *l, float *r, uint32_t n);
// Marks the tracks whose instruments those that are marked play.
void midi_carry_solo(bool solo[DAW_MAX_TRACKS]);
// Between these two a take collects what is played live.
void midi_begin_take(void);
void midi_end_take(void);
bool midi_take_open(void);
#define DAW_MIDI_DEVICES 64 // CoreMIDI sources that can be connected at once, numbered from 0
void midi_device_event(uint32_t source, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b); // CoreMIDI's thread only
// Main thread: a source was unplugged, so what it holds is let go.
void midi_device_gone(uint32_t source);
// Which sources, a bit each, and which channel, from 1 or 0 for all, a track listens to. `release` lets
// go of what it has been hearing.
void midi_accept(uint32_t track, uint64_t sources, uint32_t channel, bool release);
// Main thread: the tracks that get what this one plays, also by way of others, a bit each.
TrackSet midi_heard_by(uint32_t track);

// engine.c
#define CHUNK 512
void engine_flush_denormals(void); // on a thread that only ever renders
// tempo.c: the tempo at a frame, and the beat it is on. Real-time safe.
double tempo_at(uint64_t frame, double *beat);
uint64_t tempo_frame(double beat); // the other way round
// The bar that a beat is in: where it begins, and its signature. Real-time safe.
DawSignature signature_at(double beat);
void tempo_poll(void); // frees maps the renderer has let go of
void tempo_free(void); // once nothing renders any more
void engine_add_click(uint64_t pos, float gain, float *l, float *r, uint32_t frames);
void engine_render(float *stereo, uint32_t frames, uint64_t host_time);
// The same for a device with `channels` of them, interleaved, of which the master plays to `left` and `right`, from 0.
void engine_render_wide(float *out, uint32_t channels, uint32_t left, uint32_t right, uint32_t frames, uint64_t host_time);
// Takes the graph from the device, which plays silence until it gets it back. False if it is stuck.
bool engine_detach(void);
void engine_attach(void);
bool engine_detached(void);
// Renders a chunk of a detached graph and moves the clock on.
uint32_t engine_chunk(const Clock *c, uint32_t n); // how much of `n` <= CHUNK frames may be rendered in one go
void engine_render_offline(Clock *c, const Taps *taps, float *l, float *r, uint32_t n);
uint64_t engine_epoch(void);     // how many blocks of the graph were rendered
// Returns once no render can still see state unpublished before the call. False if the renderer is
// stuck: that state must then be left alone.
bool engine_wait_quiescent(void);
uint64_t engine_position(void);
bool engine_rolling(void);   // the playhead moves, or is about to
// Where the playhead is or will jump to next, and the loop it is in, or 0 and 0. Any thread.
void engine_ahead(uint64_t *pos, uint64_t *from, uint64_t *to);
bool engine_leap(uint64_t *at, uint64_t *to); // the leap that waits. False if none does. Any thread
// The transport as somebody else's clock has it, for the next block. Any thread, but only one at a time.
typedef enum {
    CUE_REST, // stands still at `beat`, unless a take holds
    CUE_ROLL, // rolls from `beat` on, so that it is heard at `host`, or from the next block on if that is over
    CUE_JOIN, // rolls as if `beat` had been heard at `host`
} Cue;
void engine_cue(Cue what, double beat, uint64_t host); // a `beat` below 0 is where the playhead is
void engine_halt(void); // stops, but for a take that holds. The UI finishes one that rolls
void engine_interrupt(void); // stops, and has the UI finish a take
bool engine_take_open(void); // a take is on, even if it is still being counted in
bool engine_recording(void); // the take's first frame has been rendered and it goes on
// Any thread: what playback repeats now. False if nothing.
bool engine_cycle(uint64_t *from, uint64_t *to);
uint64_t engine_roll_host_time(void); // host time at which the take's first frame is heard, 0 until then
uint64_t engine_roll_frame(void);
uint64_t engine_take_length(void); // every pass of the loop counted
// Which frame of the take the latest block began with, and when that is heard. False before the first,
// or if it just changes. Any thread.
bool engine_take_clock(uint64_t *frame, uint64_t *host_time);
// Repeats the loop, if `cycle` and it is on. Counts a bar in first, if that is on and nothing plays.
void engine_begin_take(bool cycle);
void engine_end_take(void);

typedef struct Stream Stream; // stream.c

// clips.c
// Adds what a track plays to `l` and `r`. Real-time safe; call it for every chunk, rolling or not.
void clips_reset(void); // forgets what was heard last, while nothing renders
void clips_mix(uint32_t track, uint64_t pos, bool rolling, bool offline, float *l, float *r, uint32_t frames);
// Takes ownership of `samples` on success.
// Audio thread: from the next chunk on what plays at `at` goes on for `length` frames and fades out, while the place that playback
// has leapt to fades in. Around each chunk `begin` and `end`; `cut` has the coming one be the last.
void clips_fade(uint64_t at, uint32_t length);
void clips_fade_cut(void);
void clips_fade_begin(uint32_t n);
void clips_fade_end(uint32_t n);
bool clips_fading(void);
int32_t clips_add(uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out);
// Adds a file that was just recorded, which `made` has been fed with. Takes `made` either way.
int32_t clips_adopt(const char *path, uint64_t start, uint64_t frames, uint32_t channels, Stream *made, DawClip *out);
// Reads what long files need at a place, before playback gets there. Does nothing without any.
void clips_prepare(uint64_t pos);
bool clips_clear(void); // daw_audio_sources_clear. False if the renderer may still read them
void clips_poll(void); // frees region lists the renderer has let go of
void clips_free(void); // once nothing renders any more
// All samples of a source, interleaved, for a sampler: valid until the sources are cleared. A long one is read into memory
// whole. NULL if it is unknown, too long or cannot be read, which has been logged.
// Adds up to `frames` of a source from `from` on to interleaved stereo. False if it could not be read, which has been logged.
bool clips_copy(int32_t id, uint64_t from, uint32_t frames, float *stereo);
const float *clips_whole(int32_t id, uint64_t *frames, uint32_t *channels);
float clips_abs_peak(const float *samples, uint64_t count);
// Raises `peaks`, one per channel, to those of interleaved samples.
void clips_raise_peaks(const float *samples, uint64_t frames, uint32_t channels, float *peaks);

// stream.c: files too long to keep in memory
typedef struct {
    uint64_t due; // in how many frames, roughly
    Stream *stream;
    uint32_t page;
} Want;
bool stream_any(void);
// Opening one: begin, feed it the whole file in order, end. Not `copied` it is read from `file` later,
// which it then owns; copied, from a temporary file with the samples it was fed.
int32_t stream_begin(Stream **out, uint32_t channels, bool copied);
int32_t stream_feed(Stream *s, const float *samples, uint32_t frames);
int32_t stream_end(Stream *s, ExtAudioFileRef file);
void stream_free(Stream *s); // once nothing plays or wants it any more
// Both like daw_audio_source_peaks.
uint64_t stream_peaks(const Stream *s, float *out, size_t cap);
uint64_t stream_new_peaks(const Stream *s, uint64_t from, float *out, size_t cap); // the finished bins from `from` on
// Real-time safe unless `offline`: at most `*n` frames from `at` on, and how many. NULL if they have
// not been read, which offline does not happen.
const float *stream_frames(Stream *s, uint64_t at, uint32_t *n, bool offline);
int32_t stream_offline_error(void); // the last failure to read for a bounce since the previous call
// Between these two the reader thread stands still, and clips.c may change what it wants.
void stream_hold(void);
void stream_release(void);
void stream_bring(Stream *s, uint64_t at, uint64_t frames); // reads what is missing; needs the hold
// Lists the pages a stretch lies in, and returns how many.
uint32_t stream_want(Stream *s, uint64_t at, uint64_t frames, uint64_t due, Want *out, uint32_t room);
uint32_t clips_want(Want *out, uint32_t room); // in clips.c, called by the reader with the hold
float stream_megabytes(void);
void stream_stop(void);      // ends the reader
void stream_forget(void);

// What the program around the engine brings, each app its own. An app without inputs or plugins still has these, and
// they do nothing.

// Any thread that may block. While any reason holds, the system neither slows the program down nor goes to sleep.
// Holding one twice is the same as once.
typedef enum { AWAKE_BOUNCE = 1, AWAKE_TRANSPORT = 2 } Awake;
void app_keep_awake(Awake why, bool on);
void app_watch_power(void); // from now on it tells the output when the computer goes to sleep and wakes up
bool app_mouse_down(void);  // the left button is held, anywhere on screen

// What drives engine_render. Without a device something else has to, or nothing is ever freed.
int32_t output_start(void);
void output_stop(void);
void output_watch(void); // main thread, often
void output_rate_changed(void); // while the graph is detached: opens again what was open at another rate, the input too
int32_t output_status(void);

// Plugins
void plugins_begin_chunk(void); // audio thread, before each chunk
// Runs the plugin of one slot in place on audio that is `lag` frames late, if there is one. Real-time safe as far as the
// plugin is.
void plugins_run(uint32_t bus, uint32_t slot, const Clock *c, uint32_t lag, const Autos *autos, float *l, float *r, uint32_t n);
uint32_t plugins_latency(uint32_t bus, uint32_t slot);
// Both while nothing renders: puts every plugin back to silence, and says for what it renders next, at the engine's rate.
void plugins_reset(bool offline);
double plugins_tail(void);   // the longest that any plugin rings on, in seconds
// Plays a track's plugin instrument, adding to `l` and `r`.
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n);
// Which plugin that is now, to tell one from the next, or NULL while there is none. Audio thread.
const void *plugins_instrument(uint32_t track);
void plugins_poll(void); // destroys plugins the renderer has let go of, and logs render failures
void plugins_free(void); // once nothing renders any more

// Inputs, to which input.h adds what recording needs of them, and what MIDI devices and the computer's keyboard play
void input_start(void);
void input_stop(void);
void input_poll(void); // main thread, often
bool input_is_open(void);
int32_t input_status(void);
void midi_input_start(void);
void midi_input_stop(void); // also lets go of the keys of the computer's keyboard
uint32_t midi_input_sources(void);
// On the audio thread, or while nothing renders: what hardware is to hear, and when. The channel of `status` means nothing.
// DAW_LIVE as the track sends what is for all that follow the clock. Never called for what is only rendered to a file.
void midi_out_send(uint32_t track, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b);
// The same for a controller that an automation lane is sent as, with its channel in `status`. `port` is the lane's.
void midi_out_control(uint32_t port, uint64_t host_time, uint8_t status, uint8_t number, uint8_t value);
// Ends whatever a track, or with DAW_LIVE every one of them, holds down there.
void midi_out_rest(uint32_t track);
// On the audio thread: reads the input for a chunk, then adds it to a track that wants it.
void monitor_begin_block(uint32_t frames, uint64_t host_time); // before the chunks of a block that is heard then
void monitor_begin(const Clock *c, uint32_t n);
void monitor_mix(uint32_t track, const Clock *c, float *l, float *r, uint32_t n);
