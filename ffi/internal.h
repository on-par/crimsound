// Shared between the shim's own files only.
#pragma once
#include "daw_audio.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdbool.h>

// One stderr line per event: operation, then the status as a number and, if printable, a FourCC.
// Main thread, or any other that may block.
void daw_log(const char *level, const char *op, int32_t status, const char *detail);

// The same line from a thread that may not: it is queued, and written by the next daw_audio_poll.
// Each thread has a queue of its own. The texts must be literals.
typedef enum { NOTE_RENDER, NOTE_INPUT, NOTE_THREADS } NoteThread;
void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail);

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

// src/params.blood, called on the audio thread: a lane's height at a frame, from 0 to 1 (just before
// that frame if `before`), and what such a height means to its target.
float daw_auto_at(const DawPoint *points, size_t count, uint64_t at, uint32_t before);
float daw_auto_value(uint32_t kind, uint32_t param, float height);

// src/limiter.blood, called on the audio thread, and the delay its settings cause.
float daw_limiter(void *state, const void *params, float *l, size_t l_len, float *r, size_t r_len);
uint32_t daw_limiter_latency(const void *params);

// src/loudness.blood. The tap runs on the audio thread; it is true when a block of 100 ms is in `out`.
typedef struct {
    double left, right;
    float true_peak, sample_peak;
} LoudnessBlock;
typedef struct {
    float momentary, short_term, integrated, true_peak, sample_peak;
} Loudness;
bool daw_loudness_tap(void *tap, const float *l, size_t l_len, const float *r, size_t r_len, LoudnessBlock *out);
void daw_loudness_add(void *stats, const LoudnessBlock *block);
void daw_loudness_end(void *tap, void *stats); // the peaks of what never filled a block
void daw_loudness_read(const void *stats, Loudness *out);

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
#define AUTO_STEP 64 // automated settings are renewed at least this often, and at every point
#define MAX_LANES 64
typedef struct Autos {
    struct Autos *next_retired;
    uint64_t retired_at;
    uint32_t kinds;   // a bit per DAW_AUTO_* that some lane drives
    uint32_t slots;   // a bit per plugin slot that some lane drives
    uint32_t count;
    DawLane lanes[MAX_LANES];
    DawPoint points[];
} Autos;
const Autos *autos_of(uint32_t track); // valid until the end of the block, or NULL
// The end of the stretch that begins `from` frames into a chunk of `n` at `pos`.
uint32_t autos_step(const Autos *a, uint64_t pos, bool rolling, uint32_t from, uint32_t n);
static inline float lane_height(const Autos *a, const DawLane *lane, uint64_t at, bool before) {
    return daw_auto_at(a->points + lane->first, lane->count, at, before);
}
void autos_poll(void);
void autos_free(void);

// buses.c: strips, sends and meters
int32_t buses_init(uint64_t state_bytes, uint64_t params_bytes, uint64_t space_floats);
void buses_free(void);           // once nothing renders any more
void buses_reset(void);          // to silence, while nothing renders
void buses_hush(void);           // to silence, while it renders: the racks forget what still rings
void buses_report_faults(void);
// Where a bounce wants tracks and returns copied to, as they leave their faders. NULL for the others.
typedef struct {
    float *l[DAW_BUSES], *r[DAW_BUSES];
} Taps;
// Mixes `n` <= CHUNK frames of every track, return and the master into `l` and `r`. Real-time safe.
void buses_render(const Clock *c, bool click, const Taps *taps, float *l, float *r, uint32_t n);
void buses_add_levels(uint32_t meter, const float *l, const float *r, uint32_t frames);

// delays.c: delay compensation. Whatever a plugin or the limiter delays, the paths beside it are
// delayed as well, so that everything meets in time: tracks before their faders, and the direct sound
// and the returns before the master.
#define SLOTS (DAW_INSTRUMENT_SLOT + 1)
#define MAX_DELAY 65024 // a line's 65536 frames less a chunk
typedef struct Plan {
    struct Plan *next_retired;
    uint64_t retired_at;
    uint32_t slots[DAW_BUSES][SLOTS]; // what each plugin delays
    uint32_t pads[DAW_BUS_MASTER];    // what a track or return waits after its rack and plugins
    uint32_t direct;                  // what the tracks' direct sound waits for the returns
    // How late the signal is at the faders of tracks, returns and the master, and at the output.
    uint32_t tracks, returns, master, total;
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
extern Line pad_lines[DAW_BUS_MASTER], direct_line, dry_lines[DAW_BUSES][DAW_INSERTS];
bool line_prepare(Line *line);
// Delays `n` <= CHUNK frames in place, crossfading if the delay has changed. A line that was never
// prepared passes them on.
void line_run(Line *line, uint32_t delay, float *l, float *r, uint32_t n);

// master.c: the limiter and the loudness meter behind the master's fader
int32_t master_init(const DawSizes *sizes);
void master_free(void);
void master_reset(void);     // to silence, while nothing renders
void master_limit(float *l, float *r, uint32_t n);
void master_listen(const float *l, const float *r, uint32_t n);
uint32_t master_latency(void);
void master_poll(void);
uint64_t master_tap_bytes(void);
uint64_t master_stats_bytes(void);

// bounce.c
void bounce_poll(void);
void bounce_stop(void);      // cancels and waits, for shutdown

// app.m
void app_keep_awake(bool on);

// plugins.m
typedef struct {
    uint64_t pos;
    bool rolling, offline;
    double tempo;
    const Autos *autos; // of the plugin's track, or NULL
} PluginTime;
// The time of audio that is `lag` frames late.
static inline PluginTime time_behind(const Clock *c, uint32_t lag, double tempo, const Autos *autos) {
    Clock then = clock_behind(c, lag);
    return (PluginTime){then.pos, then.rolling, c->offline, tempo, autos};
}
// Runs a bus's inserts in place on audio that is `lag` frames late. Real-time safe as far as the
// plugins are.
void plugins_run(uint32_t bus, const Clock *c, uint32_t lag, double tempo, const Autos *autos, float *l, float *r, uint32_t n);
uint32_t plugins_latency(uint32_t bus, uint32_t slot);
// Both while nothing renders: puts every plugin back to silence, and says for what it renders next.
void plugins_reset(bool offline);
double plugins_tail(void);   // the longest that any plugin rings on, in seconds
// Plays a track's Audio Unit instrument, adding to `l` and `r`.
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n);
// Which plugin that is now, to tell one from the next, or NULL while there is none. Audio thread.
const void *plugins_instrument(uint32_t track);
void plugins_poll(void); // destroys plugins the renderer has let go of, and logs render failures
void plugins_free(void); // once nothing renders any more

// midi.c
int32_t midi_init(uint64_t state_bytes, uint64_t params_bytes);
void midi_poll(void); // frees note lists the renderer has let go of, and logs faults
void midi_free(void); // once nothing renders any more
// Audio thread: first the block, then each chunk of it, then each track. In a take, `pos` counts on
// through the passes of the loop.
void midi_begin_block(uint64_t pos, uint32_t frames, uint64_t output_time);
void midi_begin_offline(void); // instead of the two above: live events are ignored
void midi_reset(void);         // to silence, while nothing renders
void midi_begin_chunk(uint32_t from);
void midi_render(uint32_t track, const PluginTime *now, bool muted, float *l, float *r, uint32_t n);
#define DAW_MIDI_DEVICES 64 // CoreMIDI sources that can be connected at once, numbered from 0
void midi_device_event(uint32_t source, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b); // CoreMIDI's thread only
// Main thread: a source was unplugged, so what it holds is let go.
void midi_device_gone(uint32_t source);
// Which sources, a bit each, and which channel, from 1 or 0 for all, a track listens to. `release` lets
// go of what it has been hearing.
void midi_accept(uint32_t track, uint64_t sources, uint32_t channel, bool release);

// midi_input.m
void midi_input_start(void);
void midi_input_stop(void);
uint32_t midi_input_sources(void);

// engine.c
#define CHUNK 512
double engine_tempo(void);
void engine_add_click(uint64_t pos, float gain, float *l, float *r, uint32_t frames);
void engine_render(float *stereo, uint32_t frames, uint64_t host_time);
// Takes the graph from the device, which plays silence until it gets it back. False if it is stuck.
bool engine_detach(void);
void engine_attach(void);
bool engine_detached(void);
// Renders a chunk of a detached graph and moves the clock on.
void engine_render_offline(Clock *c, const Taps *taps, float *l, float *r, uint32_t n);
uint64_t engine_callbacks(void); // how often the device has called, detached or not
uint64_t engine_epoch(void);     // how many blocks of the graph were rendered
// Returns once no render can still see state unpublished before the call. False if the renderer is
// stuck: that state must then be left alone.
bool engine_wait_quiescent(void);
uint64_t engine_position(void);
bool engine_recording(void);
uint64_t engine_roll_host_time(void); // host time at which the take's first frame is heard, 0 until then
uint64_t engine_roll_frame(void);
uint64_t engine_take_length(void); // every pass of the loop counted
void engine_begin_take(bool cycle); // repeats the loop, if `cycle` and it is on
void engine_end_take(void);

// clips.c
// Adds what a track plays to `l` and `r`. Real-time safe; call it for every chunk, rolling or not.
void clips_reset(void); // forgets what was heard last, while nothing renders
void clips_mix(uint32_t track, uint64_t pos, bool rolling, float *l, float *r, uint32_t frames);
// Takes ownership of `samples` on success.
int32_t clips_add(uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out);
void clips_poll(void); // frees region lists the renderer has let go of
void clips_free(void); // once nothing renders any more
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
