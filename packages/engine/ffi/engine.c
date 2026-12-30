// Transport, metronome and diagnostics. `engine_render` runs on the audio thread: it takes no locks,
// allocates nothing, makes no system calls and only exchanges atomics with the UI thread.
//
// Only one thread renders at a time: the device's, or a bounce's while the graph is detached.
#include "internal.h"
#include "host_time.h"
#include "pack.h"
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static _Atomic bool playing, metronome, recording, count_in, interrupted;
static _Atomic uint64_t position, epoch, roll_host, roll_frame;
static _Atomic uint64_t cycle_start, cycle_end; // the loop as it was when the take began
static _Atomic uint64_t repeats_from, repeats_to; // what the last block repeated, for plugins
static _Atomic uint64_t take_rolled; // frames since the take began, every pass counted
static _Atomic uint32_t take_edits; // odd while the audio thread writes the next two
static _Atomic uint64_t take_frame, take_host; // where the take was as the latest block began, and when that is heard
static _Atomic int64_t seek_to = -1;
static _Atomic uint64_t heard; // the playhead less what the graph delays
static _Atomic bool detached, rendering;
static _Atomic uint32_t block_frames;
static _Atomic float load; // of the busiest block since the last poll
static Clock live; // audio thread only
static _Atomic int32_t rate = DAW_SAMPLE_RATE;

int32_t engine_rate(void) { return atomic_load_explicit(&rate, memory_order_relaxed); }

// The loop. The UI thread writes all of it or, as far as others can tell, nothing: `loop_edits` is odd
// while it does.
typedef struct {
    uint64_t from, to;
    bool on;
} Loop;
static _Atomic uint32_t loop_edits;
static _Atomic uint64_t loop_start, loop_end;
static _Atomic bool loop_on;

// False if it was changed meanwhile.
static bool read_loop(Loop *out) {
    uint32_t edits = atomic_load_explicit(&loop_edits, memory_order_acquire);
    Loop seen = {atomic_load_explicit(&loop_start, memory_order_relaxed), atomic_load_explicit(&loop_end, memory_order_relaxed), atomic_load_explicit(&loop_on, memory_order_relaxed)};
    atomic_thread_fence(memory_order_acquire);
    if (edits % 2 || edits != atomic_load_explicit(&loop_edits, memory_order_relaxed)) return false;
    *out = seen;
    return true;
}

// A leap, which is written as the loop is. `leap_done` is the `leap_edits` of the last one that the audio thread took, or
// that was taken back.
typedef struct {
    uint64_t at, to;
    uint32_t fade; // frames, or 0
    bool stops;
    uint32_t edits;
} Leap;
static _Atomic uint32_t leap_edits, leap_done;
static _Atomic uint64_t leap_at, leap_to;
static _Atomic uint32_t leap_fade;
static _Atomic bool leap_stops;

// False if there is none, or it was changed meanwhile.
static bool read_leap(Leap *out) {
    uint32_t edits = atomic_load_explicit(&leap_edits, memory_order_acquire);
    if (edits % 2 || edits == atomic_load_explicit(&leap_done, memory_order_relaxed)) return false;
    Leap seen = {atomic_load_explicit(&leap_at, memory_order_relaxed), atomic_load_explicit(&leap_to, memory_order_relaxed), atomic_load_explicit(&leap_fade, memory_order_relaxed), atomic_load_explicit(&leap_stops, memory_order_relaxed), edits};
    atomic_thread_fence(memory_order_acquire);
    if (edits != atomic_load_explicit(&leap_edits, memory_order_relaxed)) return false;
    *out = seen;
    return true;
}

// Counting in. The UI thread numbers its takes and says how long to count; `count_left` is for it to see.
static _Atomic uint32_t take_number;
static _Atomic uint64_t count_frames, count_left;
// Audio thread only: frames until the take begins, and the clicks before it, which are heard as late as
// everything else. They carry on the beat of the bar the take begins in.
static struct {
    uint32_t take;
    uint64_t left, click_at, click_wait, clicks;
    bool cued; // `left` is what a cue waits, take or not
} lead;

// Somebody else's clock. `cue_edits` is odd while a cue is written; it numbers them.
static struct {
    _Atomic uint32_t edits, seen, what;
    _Atomic double beat;
    _Atomic uint64_t host, began;
} cue;
static _Atomic bool held; // a take waits for it
// Where the latest block began and when that is heard: written as the clock of a take is.
static _Atomic uint32_t where_edits;
static _Atomic uint64_t where_frame, where_host;

// Each has one writer, its thread, and one reader, daw_audio_poll.
#define NOTES 64 // a power of two
static struct {
    _Atomic uint32_t head, tail, lost;
    struct { const char *level, *op, *detail; int32_t status; } items[NOTES];
} notes[NOTE_THREADS];

void daw_log(const char *level, const char *op, int32_t status, const char *detail) {
    uint32_t u = (uint32_t)status;
    char cc[5] = {(char)(u >> 24), (char)(u >> 16), (char)(u >> 8), (char)u, 0};
    bool printable = true;
    for (int i = 0; i < 4; i++) printable = printable && cc[i] >= 32 && cc[i] < 127;
    fprintf(stderr, "[daw-audio] %s op=%s status=%d%s%s%s %s\n", level, op, status,
            printable ? " '" : "", printable ? cc : "", printable ? "'" : "", detail);
}

void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail) {
    uint32_t here = thread == NOTE_RENDER ? pool_here() : 0;
    if (here) thread = NOTE_HELPERS + here - 1;
    uint32_t head = atomic_load_explicit(&notes[thread].head, memory_order_relaxed);
    if (head - atomic_load_explicit(&notes[thread].tail, memory_order_acquire) == NOTES) {
        atomic_fetch_add_explicit(&notes[thread].lost, 1, memory_order_relaxed);
        return;
    }
    notes[thread].items[head % NOTES].level = level;
    notes[thread].items[head % NOTES].op = op;
    notes[thread].items[head % NOTES].detail = detail;
    notes[thread].items[head % NOTES].status = status;
    atomic_store_explicit(&notes[thread].head, head + 1, memory_order_release);
}

static void write_notes(void) {
    for (int t = 0; t < NOTE_THREADS; t++) {
        uint32_t tail = atomic_load_explicit(&notes[t].tail, memory_order_relaxed), head = atomic_load_explicit(&notes[t].head, memory_order_acquire);
        for (; tail != head; tail++) daw_log(notes[t].items[tail % NOTES].level, notes[t].items[tail % NOTES].op, notes[t].items[tail % NOTES].status, notes[t].items[tail % NOTES].detail);
        atomic_store_explicit(&notes[t].tail, tail, memory_order_release);
        uint32_t lost = atomic_exchange(&notes[t].lost, 0);
        if (!lost) continue;
        diag_add(DIAG_NOTES, lost);
        daw_log("warn", "notes.write", (int32_t)lost, "this many lines from an audio thread were lost");
    }
}

void clock_set(Clock *c, uint64_t pos, bool rolling) {
    if (pos == c->pos && rolling == c->rolling) return;
    c->was_pos = c->pos;
    c->was_rolling = c->rolling;
    c->pos = pos;
    c->rolling = rolling;
    c->since = 0;
}

void clock_advance(Clock *c, uint32_t n) {
    if (c->rolling) c->pos += n;
    c->since += n;
}

Clock clock_behind(const Clock *c, uint32_t lag) {
    Clock then = *c;
    uint64_t back = lag;
    if (lag > c->since) { // from before the jump
        back = lag - c->since;
        then.pos = c->was_pos;
        then.rolling = c->was_rolling;
    }
    if (then.rolling) then.pos -= back < then.pos ? back : then.pos;
    return then;
}

// A chunk ends where a jump reaches the faders or the output, which are late, so that they follow it to
// the frame.
uint32_t engine_chunk(const Clock *c, uint32_t n) {
    const Plan *plan = plan_now();
    const uint32_t lags[] = {plan->returns, plan->master, plan->total};
    for (uint32_t i = 0; i < 3 + 2 * plan->stage_count; i++) {
        const Stage *s = &plan->stages[i < 3 ? 0 : (i - 3) / 2];
        uint32_t lag = i < 3 ? lags[i] : i % 2 ? s->at_tracks : s->at_groups;
        if (lag > c->since && lag - c->since < n) n = (uint32_t)(lag - c->since);
    }
    return n;
}

static uint32_t least(uint64_t a, uint32_t b) { return a < b ? (uint32_t)a : b; }

static void add_lead_clicks(float *l, float *r, uint32_t n) {
    uint32_t wait = least(lead.click_wait, n), m = least(lead.clicks, n - wait);
    if (m) engine_add_click(lead.click_at, buses_master_gain(), l + wait, r + wait, m);
    lead.click_wait -= wait;
    lead.click_at += m;
    lead.clicks -= m;
}

// Where the device gets its audio.
typedef struct {
    float *at; // interleaved, or NULL for nobody
    uint32_t channels, left, right;
} Wide;

static void render_chunk(const Wide *to, uint32_t from, uint32_t n) {
    float l[CHUNK], r[CHUNK];
    buses_render(&live, atomic_load_explicit(&metronome, memory_order_relaxed), NULL, l, r, n);
    if (lead.clicks) add_lead_clicks(l, r, n);
    Clock then = clock_behind(&live, plan_now()->total); // the frame the mix is at
    master_compare(&then, l, r, n);
    if (!to->at) return;
    for (uint32_t c = 0; c < to->channels; c++) {
        float *out = to->at + (size_t)from * to->channels + c;
        const float *mix = c == to->left ? l : c == to->right ? r : NULL, *own = buses_out(c);
        if (mix && own) for (uint32_t i = 0; i < n; i++) out[i * to->channels] = fmaxf(-1, fminf(1, mix[i] + own[i]));
        else if (mix || own) for (uint32_t i = 0; i < n; i++) out[i * to->channels] = fmaxf(-1, fminf(1, (mix ? mix : own)[i]));
        else for (uint32_t i = 0; i < n; i++) out[i * to->channels] = 0;
    }
}

// Decaying filters and tails reach denormals, which are slow enough to miss a deadline, so they count
// as zero while a block renders. The bits are the ARM64 FPCR's FZ, and FZ16 for half precision.
#define FLUSH_TO_ZERO ((1ull << 24) | (1ull << 19))

void engine_flush_denormals(void) { __builtin_arm_wsr64("fpcr", __builtin_arm_rsr64("fpcr") | FLUSH_TO_ZERO); }

static uint64_t frames_to_host(uint64_t frames) { return AudioConvertNanosToHostTime(ns_of_frames(frames)); }

static void tell_take_clock(uint64_t frame, uint64_t host) {
    uint32_t edits = atomic_load_explicit(&take_edits, memory_order_relaxed);
    atomic_store_explicit(&take_edits, edits + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&take_frame, frame, memory_order_relaxed);
    atomic_store_explicit(&take_host, host, memory_order_relaxed);
    atomic_store_explicit(&take_edits, edits + 2, memory_order_release);
}

static void tell_where(uint64_t frame, uint64_t host) {
    uint32_t edits = atomic_load_explicit(&where_edits, memory_order_relaxed);
    atomic_store_explicit(&where_edits, edits + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&where_frame, frame, memory_order_relaxed);
    atomic_store_explicit(&where_host, host, memory_order_relaxed);
    atomic_store_explicit(&where_edits, edits + 2, memory_order_release);
}

// Does what a new cue says, for a block whose first frame is heard at `host`.
static void take_cue(uint64_t *pos, bool *rolling, bool rec, uint64_t host) {
    uint32_t edits = atomic_load_explicit(&cue.edits, memory_order_acquire);
    if (edits == atomic_load_explicit(&cue.seen, memory_order_relaxed) || edits % 2) return;
    Cue what = (Cue)atomic_load_explicit(&cue.what, memory_order_relaxed);
    double beat = atomic_load_explicit(&cue.beat, memory_order_relaxed);
    uint64_t due = atomic_load_explicit(&cue.host, memory_order_relaxed);
    atomic_thread_fence(memory_order_acquire);
    if (edits != atomic_load_explicit(&cue.edits, memory_order_relaxed)) return; // a newer one, for the next block
    bool take_rolls = rec && atomic_load(&roll_host) != 0;
    if (take_rolls) { // it cannot jump, so it ends here
        *rolling = false;
        atomic_store(&playing, false);
    } else {
        if (what == CUE_JOIN && beat >= 0) {
            double late = host > due ? (double)AudioConvertHostTimeToNanos(host - due) : -(double)AudioConvertHostTimeToNanos(due - host);
            beat = fmax(beat + late / 6e10 * tempo_at(tempo_frame(beat), NULL), 0);
        }
        if (beat >= 0) *pos = tempo_frame(beat);
        if (what != CUE_REST) {
            uint64_t ns = what == CUE_ROLL && due > host ? AudioConvertHostTimeToNanos(due - host) : 0;
            lead.left = ns < 2000000000 ? (uint64_t)llround((double)ns * engine_rate() / 1e9) : 0;
            lead.clicks = 0;
            lead.take = atomic_load(&take_number); // which is not counted in
            lead.cued = *rolling = true;
            atomic_store(&held, false);
            atomic_store(&playing, true);
            atomic_store(&cue.began, *pos);
        } else if (*rolling) {
            *rolling = false;
            atomic_store(&playing, false);
        }
    }
    atomic_store_explicit(&cue.seen, edits, memory_order_release);
}

void engine_render(float *stereo, uint32_t frames, uint64_t host_time) { engine_render_wide(stereo, 2, 0, 1, frames, host_time); }

void engine_render_wide(float *out, uint32_t channels, uint32_t left, uint32_t right, uint32_t frames, uint64_t host_time) {
    const Wide device = {out, channels, left, right};
    atomic_store(&rendering, true); // announced first, so engine_detach can tell when it is alone
    if (atomic_load(&detached)) {
        atomic_store(&rendering, false);
        if (out) memset(out, 0, (size_t)frames * channels * sizeof *out);
        return;
    }
    diag_begin_render();
    uint64_t begun = AudioGetCurrentHostTime(); // reads a register, no system call
    uint64_t fpcr = __builtin_arm_rsr64("fpcr");
    __builtin_arm_wsr64("fpcr", fpcr | FLUSH_TO_ZERO);
    uint32_t latency = plan_now()->total;
    int64_t seek = atomic_exchange(&seek_to, -1);
    uint64_t pos = seek >= 0 ? (uint64_t)seek : atomic_load(&position);
    bool rec = atomic_load(&recording), rolling = atomic_load(&playing) && !atomic_load(&held);
    uint32_t take = atomic_load(&take_number);
    if (rec && rolling && take != lead.take) {
        lead.take = take;
        lead.left = lead.clicks = atomic_load(&count_frames);
        lead.click_at = pos;
        lead.click_wait = latency;
    }
    uint64_t heard_from = host_time + frames_to_host(latency);
    take_cue(&pos, &rolling, rec, heard_from);
    if (!rolling) lead.cued = false;
    if (!(rec || lead.cued) || !rolling) lead.left = lead.clicks = 0;
    // How far into the block the playhead stands still.
    uint32_t still = least(lead.left, frames);
    if (rolling && rec && still < frames && atomic_load(&roll_host) == 0) {
        atomic_store(&roll_frame, pos);
        atomic_store(&take_rolled, 0);
        // The player follows what they hear, which is late by the graph's delay.
        atomic_store(&roll_host, host_time + frames_to_host((uint64_t)still + latency));
    }
    tell_where(pos, rolling && still == 0 ? heard_from : 0);
    static Loop loop;
    Loop now;
    if (read_loop(&now)) loop = now; // else it changes with the next block
    uint64_t from = rec ? atomic_load(&cycle_start) : loop.from, to = rec ? atomic_load(&cycle_end) : loop.to;
    bool looping = rolling && (rec || loop.on) && to > from;
    atomic_store_explicit(&repeats_from, rec || loop.on ? from : 0, memory_order_relaxed);
    atomic_store_explicit(&repeats_to, rec || loop.on ? to : 0, memory_order_relaxed);
    bool taking = rec && rolling && atomic_load(&roll_host) != 0;
    if (taking) tell_take_clock(atomic_load(&take_rolled), host_time + frames_to_host((uint64_t)still + latency));
    midi_begin_block((taking ? atomic_load(&roll_frame) + atomic_load(&take_rolled) : pos) - still, frames, host_time); // the place this block's first frame would have
    monitor_begin_block(frames, host_time);
    // A crossfade ends with whatever takes playback elsewhere.
    static uint64_t next_pos;
    if (clips_fading() && pos != next_pos) clips_fade_cut();
    bool plays = rolling;
    Leap leap;
    bool leaps = rolling && !rec && read_leap(&leap);
    for (uint32_t done = 0; done < frames;) {
        uint32_t n = frames - done < CHUNK ? frames - done : CHUNK;
        if (lead.left) n = least(lead.left, n);
        rolling = plays && lead.left == 0;
        if (rolling && looping && pos < to && to - pos < n) n = (uint32_t)(to - pos);
        if (rolling && leaps && pos < leap.at && leap.at - pos < n) n = (uint32_t)(leap.at - pos);
        midi_begin_chunk(done);
        clock_set(&live, pos, rolling);
        n = engine_chunk(&live, n);
        midi_clock(&live, n);
        autos_send(&live, n);
        if (!rolling) clips_fade_cut();
        clips_fade_begin(n);
        render_chunk(&device, done, n);
        clips_fade_end(n);
        clock_advance(&live, n);
        done += n;
        if (rolling) pos += n;
        if (rolling && leaps && pos == leap.at) {
            pos = leap.to;
            leaps = false;
            clips_fade(leap.at, leap.fade);
            atomic_store_explicit(&leap_done, leap.edits, memory_order_release);
            if (leap.stops) {
                plays = false;
                atomic_store(&playing, false);
            }
        } else if (rolling && looping && pos == to) pos = from;
        lead.left -= least(lead.left, n);
    }
    next_pos = pos;
    atomic_store(&count_left, lead.left);
    if (taking) atomic_fetch_add(&take_rolled, frames - still);
    atomic_store(&position, pos);
    atomic_store(&heard, rolling ? clock_behind(&live, latency).pos : pos);
    atomic_fetch_add(&epoch, 1);
    __builtin_arm_wsr64("fpcr", fpcr);
    uint64_t ns = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime() - begun);
    float took = frames ? (float)ns * (engine_rate() / 1e9f) / (float)frames : 0;
    if (frames) {
        if (took > atomic_load_explicit(&load, memory_order_relaxed)) atomic_store_explicit(&load, took, memory_order_relaxed);
        atomic_store_explicit(&block_frames, frames, memory_order_relaxed);
    }
    pool_end_block(ns, frames * (1e9 / engine_rate()));
    diag_end_render(ns, took);
    atomic_store(&rendering, false);
}

bool engine_detach(void) {
    atomic_store(&detached, true);
    for (int i = 0; i < 500; i++) {
        if (!atomic_load(&rendering)) return true;
        usleep(1000);
    }
    atomic_store(&detached, false);
    daw_log("warn", "render.detach", DAW_ERR_BUSY, "the renderer did not finish its block for 500 ms");
    return false;
}

void engine_attach(void) { atomic_store(&detached, false); }
bool engine_detached(void) { return atomic_load(&detached); }

void engine_render_offline(Clock *c, const Taps *taps, float *l, float *r, uint32_t n) {
    uint64_t fpcr = __builtin_arm_rsr64("fpcr");
    __builtin_arm_wsr64("fpcr", fpcr | FLUSH_TO_ZERO);
    midi_begin_offline(n);
    buses_render(c, false, taps, l, r, n);
    clock_advance(c, n);
    atomic_fetch_add(&epoch, 1);
    __builtin_arm_wsr64("fpcr", fpcr);
}

uint64_t engine_epoch(void) { return atomic_load(&epoch); }

uint64_t engine_position(void) { return atomic_load(&position); }

bool engine_cycle(uint64_t *from, uint64_t *to) {
    *from = atomic_load_explicit(&repeats_from, memory_order_relaxed);
    *to = atomic_load_explicit(&repeats_to, memory_order_relaxed);
    return *to > *from;
}

bool engine_wait_quiescent(void) {
    uint64_t start = engine_epoch();
    for (int i = 0; i < 500; i++) {
        if (engine_epoch() >= start + 2) return true;
        usleep(1000);
    }
    daw_log("warn", "render.quiesce", 0, "renderer made no progress for 500 ms");
    return false;
}

bool engine_rolling(void) { return atomic_load(&playing); }

void engine_ahead(uint64_t *pos, uint64_t *from, uint64_t *to) {
    int64_t seek = atomic_load(&seek_to);
    *pos = seek >= 0 ? (uint64_t)seek : atomic_load(&position);
    Loop loop;
    while (!read_loop(&loop)) {}
    bool rec = atomic_load(&recording);
    *from = rec ? atomic_load(&cycle_start) : loop.on ? loop.from : 0;
    *to = rec ? atomic_load(&cycle_end) : loop.on ? loop.to : 0;
}

bool engine_leap(uint64_t *at, uint64_t *to) {
    Leap leap;
    if (!read_leap(&leap)) return false;
    *at = leap.at;
    *to = leap.to;
    return true;
}

bool engine_take_open(void) { return atomic_load(&recording); }
bool engine_recording(void) { return atomic_load(&recording) && atomic_load(&playing) && atomic_load(&roll_host) != 0; }
uint64_t engine_roll_host_time(void) { return atomic_load(&roll_host); }
uint64_t engine_roll_frame(void) { return atomic_load(&roll_frame); }

bool engine_take_clock(uint64_t *frame, uint64_t *host) {
    uint32_t edits = atomic_load_explicit(&take_edits, memory_order_acquire);
    *frame = atomic_load_explicit(&take_frame, memory_order_relaxed);
    *host = atomic_load_explicit(&take_host, memory_order_relaxed);
    atomic_thread_fence(memory_order_acquire);
    return edits % 2 == 0 && edits == atomic_load_explicit(&take_edits, memory_order_relaxed) && *host != 0;
}

uint64_t engine_take_length(void) { return engine_roll_host_time() != 0 ? atomic_load(&take_rolled) : 0; }

// The length of a beat at a place, and with `bar` how many of them a bar has there.
static double engine_beat(uint64_t pos, uint32_t *bar) {
    double at, bpm = tempo_at(pos, &at);
    DawSignature s = signature_at(at);
    if (bar) *bar = s.beats;
    return engine_rate() * 60.0 / bpm * 4 / s.unit;
}

static void stay_awake(void) { app_keep_awake(AWAKE_TRANSPORT, atomic_load(&playing) || atomic_load(&recording)); }

void engine_begin_take(bool cycle) {
    uint64_t from = atomic_load(&loop_start), to = atomic_load(&loop_end), pos;
    // A take that starts beyond the loop never reaches its end, so it runs on in one piece.
    engine_ahead(&pos, &(uint64_t){0}, &(uint64_t){0});
    cycle = cycle && atomic_load(&loop_on) && to > from && pos < to;
    uint32_t beats;
    double beat = engine_beat(pos, &beats);
    uint64_t bar = atomic_load(&count_in) && !atomic_load(&playing) ? (uint64_t)llround(beats * beat) : 0;
    clips_prepare(pos);
    atomic_store(&cycle_start, cycle ? from : 0);
    atomic_store(&cycle_end, cycle ? to : 0);
    atomic_store(&roll_frame, pos);
    atomic_store(&roll_host, 0);
    atomic_store(&take_rolled, 0);
    atomic_store(&take_host, 0); // the audio thread leaves it alone until the take rolls
    atomic_store(&count_frames, bar);
    atomic_store(&count_left, bar);
    atomic_fetch_add(&take_number, 1);
    atomic_store(&recording, true);
    atomic_store(&playing, true);
    stay_awake();
}

void engine_end_take(void) {
    atomic_store(&held, false);
    atomic_store(&playing, false);
    atomic_store(&recording, false);
    stay_awake();
}

void engine_cue(Cue what, double beat, uint64_t host) {
    uint32_t edits = atomic_load_explicit(&cue.edits, memory_order_relaxed);
    atomic_store_explicit(&cue.edits, edits + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&cue.what, what, memory_order_relaxed);
    atomic_store_explicit(&cue.beat, beat, memory_order_relaxed);
    atomic_store_explicit(&cue.host, host, memory_order_relaxed);
    atomic_store_explicit(&cue.edits, edits + 2, memory_order_release);
}

void engine_halt(void) {
    if (!atomic_load(&held)) atomic_store(&playing, false);
}

void daw_audio_hold(void) { atomic_store(&held, true); }

void daw_audio_where(DawWhere *out) {
    *out = (DawWhere){.block = atomic_load(&block_frames)};
    for (;;) {
        uint32_t edits = atomic_load_explicit(&where_edits, memory_order_acquire);
        out->frame = atomic_load_explicit(&where_frame, memory_order_relaxed);
        out->host = atomic_load_explicit(&where_host, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (edits % 2 == 0 && edits == atomic_load_explicit(&where_edits, memory_order_relaxed)) break;
    }
    out->pending = atomic_load_explicit(&cue.seen, memory_order_acquire) != atomic_load_explicit(&cue.edits, memory_order_relaxed);
    out->cued = atomic_load(&cue.began);
}

void engine_interrupt(void) {
    if (!atomic_exchange(&playing, false)) return;
    atomic_store(&interrupted, true);
    daw_log("info", "transport.stop", 0, "the computer goes to sleep");
}

int32_t daw_audio_prepare(const DawSizes *sizes) {
    if (sizes->tracks != DAW_MAX_TRACKS || sizes->returns != DAW_MAX_AUX || sizes->groups != DAW_MAX_GROUPS) {
        daw_log("error", "audio.init", DAW_ERR_LIMIT, "packages/engine/engine.blood and daw_audio.h disagree about bus numbers");
        return DAW_ERR_LIMIT;
    }
    diag_init();
    int32_t st = midi_init(sizes);
    if (st == 0) st = buses_init(sizes->strip, sizes->strip_params);
    if (st == 0) st = master_init(sizes);
    if (st == 0) plan_update();
    return st;
}

int32_t daw_audio_set_rate(uint32_t wanted) {
    if (wanted != 44100 && wanted != 48000 && wanted != 88200 && wanted != 96000) {
        daw_log("warn", "audio.rate", DAW_ERR_LIMIT, "not a sample rate that the engine has");
        return DAW_ERR_LIMIT;
    }
    if ((int32_t)wanted == engine_rate()) return 0;
    daw_audio_stop();
    int32_t st = engine_take_open() || bounce_running() ? DAW_ERR_BUSY : 0;
    if (st == 0) {
        daw_audio_preview_stop();
        if (!clips_clear() || !engine_detach()) st = DAW_ERR_BUSY;
    }
    if (st != 0) {
        daw_log("warn", "audio.rate", st, "it stays as it is");
        return st;
    }
    atomic_store(&rate, (int32_t)wanted);
    buses_respace();
    bounce_silence(false);
    plan_update(); // racks and plugins delay another number of frames now
    delays_reset();
    memset(&live, 0, sizeof live);
    atomic_store(&position, 0);
    atomic_store(&heard, 0);
    atomic_store(&seek_to, -1);
    output_rate_changed();
    engine_attach();
    char line[40];
    snprintf(line, sizeof line, "%u Hz", wanted);
    daw_log("info", "audio.rate", 0, line);
    return 0;
}

int32_t daw_audio_init(const DawSizes *sizes) {
    int32_t st = daw_audio_prepare(sizes);
    if (st != 0) return st;
    midi_input_start();
    input_start();
    app_watch_power();
    daw_audio_set_cores(0);
    return output_start();
}

void daw_audio_shutdown(void) {
    record_quit();
    atomic_store(&playing, false);
    bounce_stop();
    master_wait_measured();
    input_stop();
    midi_input_stop();
    output_stop();
    pool_stop();
    plugins_free();
    midi_free();
    autos_free();
    tempo_free();
    preview_free();
    clips_free();
    buses_free();
    delays_free();
    master_free();
    diag_free();
    stay_awake();
    write_notes();
}

void daw_audio_poll(DawStatus *out) {
    output_watch();
    input_poll();
    write_notes();
    clips_poll();
    autos_poll();
    tempo_poll();
    preview_poll();
    buses_report_faults();
    plugins_poll();
    plan_poll();
    midi_poll();
    master_poll();
    bounce_poll();
    stay_awake();
    bool taking = engine_take_open();
    uint64_t left = taking ? atomic_load(&count_left) : 0;
    int64_t seek = atomic_load(&seek_to);
    *out = (DawStatus){
        .position = seek >= 0 ? (uint64_t)seek : atomic_load(&heard),
        .rec_start = atomic_load(&roll_frame),
        .rec_frames = taking ? engine_take_length() : 0,
        .output_status = output_status(),
        .playing = atomic_load(&playing) && left == 0 && !atomic_load(&held),
        .recording = taking,
        .input_open = input_is_open(),
        .midi_sources = midi_input_sources(),
        .mouse_down = app_mouse_down(),
        .cycle_from = taking ? atomic_load(&cycle_start) : 0,
        .cycle_to = taking ? atomic_load(&cycle_end) : 0,
        .now_ms = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000,
        .latency = plan_now()->total,
        .block = atomic_load(&block_frames),
        .load = atomic_exchange(&load, 0.0f),
        .count_in = (uint32_t)ceil((double)left / engine_beat(atomic_load(&roll_frame), NULL)),
        .interrupted = atomic_exchange(&interrupted, false),
        .input_status = input_status(),
        .take_status = record_status(),
    };
}

void daw_audio_play(void) {
    uint64_t pos;
    atomic_store(&held, false);
    pack_warm();
    engine_ahead(&pos, &(uint64_t){0}, &(uint64_t){0});
    clips_prepare(pos);
    atomic_store(&playing, true);
    stay_awake();
}

void daw_audio_stop(void) {
    atomic_store(&held, false);
    atomic_store(&playing, false);
    stay_awake();
}

void daw_audio_seek(uint64_t frame) {
    if (engine_take_open()) return;
    // While it plays, the old place is heard until the new one has been read.
    if (engine_rolling()) clips_prepare(frame);
    atomic_store(&seek_to, (int64_t)frame);
}

void daw_audio_set_metronome(uint32_t on) { atomic_store(&metronome, on != 0); }
void daw_audio_set_count_in(uint32_t on) { atomic_store(&count_in, on != 0); }

void daw_audio_set_loop(uint32_t on, uint64_t start, uint64_t end) {
    if (on && engine_rolling()) clips_prepare(start);
    uint32_t edits = atomic_load(&loop_edits);
    atomic_store_explicit(&loop_edits, edits + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&loop_start, start, memory_order_relaxed);
    atomic_store_explicit(&loop_end, end, memory_order_relaxed);
    atomic_store_explicit(&loop_on, on != 0, memory_order_relaxed);
    atomic_store_explicit(&loop_edits, edits + 2, memory_order_release);
}

void daw_audio_set_leap(uint32_t what, uint64_t at, uint64_t to, uint32_t fade) {
    if (what != DAW_LEAP_NONE && engine_rolling()) clips_prepare(to);
    uint32_t edits = atomic_load(&leap_edits);
    atomic_store_explicit(&leap_edits, edits + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&leap_at, at, memory_order_relaxed);
    atomic_store_explicit(&leap_to, to, memory_order_relaxed);
    atomic_store_explicit(&leap_fade, what == DAW_LEAP_GO ? fade : 0, memory_order_relaxed);
    atomic_store_explicit(&leap_stops, what == DAW_LEAP_STOP, memory_order_relaxed);
    // None is one that is over already.
    if (what == DAW_LEAP_NONE) atomic_store_explicit(&leap_done, edits + 2, memory_order_relaxed);
    atomic_store_explicit(&leap_edits, edits + 2, memory_order_release);
}

uint32_t daw_audio_leap_waits(void) { return atomic_load(&leap_edits) != atomic_load(&leap_done); }
