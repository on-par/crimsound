// MIDI on the audio thread: plays each track's notes and controllers, takes live events from CoreMIDI
// and the UI, and feeds the track's instrument, either the Blood synth or a hosted Audio Unit.
//
// What a track plays is an immutable list behind one atomic pointer. A key is down while the clips or
// any live player hold it, and the instrument hears its end only when nobody does. Everything a chunk
// has no room for stays where it is and comes with the next one: cursors do not advance, live events
// wait on, and a key that nobody holds stays marked as down until its note-off has been sent.
#include "internal.h"
#include "host_time.h"
#include "pack.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

// Linked read-only into both apps. Nothing opens a file or decodes a SoundFont at play time.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
static const uint8_t instruments[] = {
#embed "instruments.bin"
};
#pragma clang diagnostic pop

#define MAX_SYNTH_WORDS 96
#define MAX_FX_WORDS 24
#define MAX_EVENTS 768 // per track and chunk
#define RING 4096      // a power of two
#define TAKE_RING 8192 // as well
#define MAX_OPEN 2048  // keys and controllers that live players hold
#define SYNTH_STEP 16  // the synth renews its filters this often, counted from where a call or event begins
#define CHANNELS 16
#define NONE UINT64_MAX
#define TAKEN UINT32_MAX // the track of a waiting event that has been played

// Controllers by number, and behind them the two that have a message of their own.
enum { CC_WHEEL = 1, CC_EXPRESSION = 11, CC_PEDAL = 64, CC_SOSTENUTO = 66, CC_SOFT = 67, CC_MODES = 120, PRESSURE = 128, BEND, CONTROLS };
#define UNKNOWN UINT16_MAX // as a controller's value

// Those that a player lets go of. They go back to rest when whoever moved them stops or leaves; volume
// and the like stay where they were put. The pedals come first.
enum { PEDALS = 3, MOMENTARY = 6 };
static const uint8_t momentary[MOMENTARY] = {CC_PEDAL, CC_SOSTENUTO, CC_SOFT, CC_WHEEL, PRESSURE, BEND};

typedef struct {
    uint16_t key; // channel << 8 | controller
    uint32_t first, count; // in `order`
} Lane;

typedef struct Notes {
    struct Notes *next_retired;
    uint64_t retired_at, serial, count, control_count;
    uint32_t lane_count;
    const DawNote *notes;       // by start
    const uint64_t *reach;      // the latest end in the subtree whose middle this note is
    const DawControl *controls; // by frame
    const Lane *lanes;          // for each controller in use, where its events are
    const uint32_t *order;
} Notes;

typedef uint64_t Keys[CHANNELS][2]; // a bit per pitch

// The sounds of a track's pads, one after the other in stereo. Main thread: `users` are the `OwnSound`s that play them.
#define PADS 16
#define MOST_PAD (10u * (uint32_t)engine_rate())
typedef struct {
    uint32_t users;
    DawPadPart parts[PADS];
    uint32_t from[PADS], to[PADS];
    size_t count;
    float samples[];
} PadSounds;

// A sound of your own that a track's synth plays. The samples are the source's, or those of pads.
typedef struct OwnSound {
    struct OwnSound *next_retired;
    uint64_t retired_at;
    DawOwnSound how;
    const float *samples;
    size_t count;
    PadSounds *pads;
} OwnSound;

// Which track hears which. Another one takes its place, all of it at once, or tracks that trade places would hear the wrong ones.
typedef struct Routes {
    struct Routes *next_retired;
    uint64_t retired_at;
    TrackSet hears[DAW_MAX_TRACKS];
    uint32_t into[DAW_MAX_TRACKS];  // the track whose instrument it plays instead of its own, or DAW_LIVE
    uint32_t order[DAW_MAX_TRACKS]; // every track after those it hears
} Routes;

typedef struct {
    _Atomic uint32_t instrument;
    _Atomic uint32_t lateness; // of its hardware
    _Atomic(Notes *) notes;
    _Atomic(void *) synth; // published once, freed at shutdown
    _Atomic(OwnSound *) own;
    _Atomic uint32_t params[MAX_SYNTH_WORDS];
    _Atomic uint32_t fx_params[MAX_FX_WORDS], fx_scale;
    bool sends; // in this chunk, and to which return
    uint32_t aux;
    void *fx; // what its MIDI effects remember
    _Atomic uint32_t faults, deferred;
    _Atomic uint64_t sources; // which devices it listens to, a bit each
    _Atomic uint32_t channel; // the only one it listens to, from 1, or 0
    _Atomic bool deaf; // to live input
    _Atomic bool drop_live;
    bool fault_logged; // UI thread only
    // Audio thread only, down to the end.
    uint32_t seen_instrument;
    uint32_t sounds; // the instrument to be rendered in this chunk
    const void *seen_unit;
    uint32_t fold; // masks channels: the synth has one, and would mix up equal pitches on two
    uint16_t used; // channels it has been sent anything on
    bool passes;       // in this chunk, what it plays to those that hear it
    TrackSet hearing;  // the tracks it heard in its latest chunk
    // The clips' side.
    bool playing;
    uint64_t next, serial;             // where the next chunk should begin, and the list it had
    uint64_t note_at, control_at;      // the first not played yet
    uint64_t note_from, control_from;  // and their frames, before `next` if they had to wait
    uint64_t first_end;                // of all sounding notes
    uint64_t ends[CHANNELS][128];
    Keys clip;
    uint8_t mine[CHANNELS];            // momentary controllers the clips moved last
    uint16_t set[CHANNELS][CONTROLS];  // what the clips set last
    // The live players' side.
    Keys live;
    uint8_t players[CHANNELS][128];    // how many hold the key
    // What the instrument has heard.
    Keys down;
    uint64_t on_at[CHANNELS][128];
    uint16_t sent[CHANNELS][CONTROLS];
    // Still to be done before anything else: note-offs, controllers to put to rest, then finding out
    // what is under way where the playhead is now.
    bool sweep, chasing, chase_all, starting, hush;
    uint8_t rests[CHANNELS];
} MidiTrack;

// Live events know who sent them: a device, musical typing, or the UI for one particular track.
enum { FROM_TYPING = DAW_MIDI_DEVICES, FROM_UI, SOURCES };
// What it hears of track n is one more player, but not live: it comes with the chunk it is played in.
#define FROM_TRACK DAW_FROM_TRACK
_Static_assert(FROM_TRACK == SOURCES && FROM_TRACK + DAW_MAX_TRACKS <= 65536, "after the live ones, and two bytes");
#define SOURCE_GONE 0xff // a status: everything the source holds is let go

typedef struct {
    uint64_t host_time;
    uint32_t track; // DAW_LIVE for whichever track live input goes to
    uint16_t source;
    uint8_t status, a, b;
} LiveEvent;

// One writer, one reader.
typedef struct {
    _Atomic uint32_t head, tail;
    LiveEvent items[RING];
} Ring;

typedef struct {
    DawMidi events[MAX_EVENTS];
    uint32_t count;
} Batch;

static MidiTrack tracks[DAW_MAX_TRACKS];
static Batch batches[DAW_MAX_TRACKS]; // what midi_collect found for midi_render
static Batch before_fx; // midi_collect runs on one thread
static Ring from_ui, from_devices;
static _Atomic uint32_t live_track = DAW_LIVE;
static _Atomic uint32_t lost_live, lost_take;
static _Atomic bool let_go; // of every live key: a queue was full, and the end of one may be lost
static _Atomic bool panic;
static uint32_t synth_words;
static uint64_t synth_bytes;
static uint32_t fx_words;
static uint64_t fx_bytes;
static Notes *retired;
static OwnSound *retired_sounds;
static _Atomic(Routes *) routes; // NULL while no track hears another
static Routes *retired_routes;

// The take: events the audio thread stamped, for the UI thread to collect.
static _Atomic uint32_t take_head, take_tail;
static DawTakeEvent take_events[TAKE_RING];
static _Atomic bool take_on;

// Audio thread only: what was played while a take is counted in. Who comes in a little before the beat
// means the beat, so of a note that began within EARLY_MS of the take's start the take keeps it all, as
// if it had begun there.
#define EARLY_MS 100
#define EARLY 256u // a power of two
static LiveEvent early[EARLY];
static uint32_t early_count;

// Audio thread only. The clock counts every frame rendered, rolling or not. Live events wait in the
// order they are due.
static struct { uint64_t at; uint32_t track; uint16_t source; uint8_t status, a, b; } waiting[RING];
static uint32_t waiting_count, seen_live = DAW_LIVE;
static struct { uint64_t at; uint32_t rank; } latest[SOURCES];
static uint64_t block_time_out; // when the block's first frame leaves the engine
static uint32_t chunk_from;
static bool offline;
static struct { bool on; uint64_t next, tick; } ticker; // the clock for hardware
static uint64_t block_clock = CHUNK, chunk_clock = CHUNK, last_frames;
static uint64_t take_at; // the take's frame at the block's first
static int64_t lead; // how far ahead of us the device's time stamps are, in ns
static bool lead_known, was_taking;

// Audio thread only: what live players hold, keys and momentary controllers off their rest.
static struct { uint32_t track; uint16_t value, source; uint8_t channel, key; bool control; } held[MAX_OPEN];
static uint32_t held_count;

#define GET(x) atomic_load_explicit(&(x), memory_order_relaxed)
#define HAS(keys, c, p) ((keys)[c][(p) >> 6] >> ((p) & 63) & 1)
#define ADD(keys, c, p) ((keys)[c][(p) >> 6] |= 1ull << ((p) & 63))
#define DROP(keys, c, p) ((keys)[c][(p) >> 6] &= ~(1ull << ((p) & 63)))

// The order at equal offsets: note-offs, controllers, note-ons.
static uint32_t rank_of(uint8_t status) { return status == SOURCE_GONE || (status & 0xf0) == 0x80 ? 0 : (status & 0xf0) == 0x90 ? 2 : 1; }

static uint32_t momentary_ix(uint32_t control) {
    uint32_t k = 0;
    while (k < MOMENTARY && momentary[k] != control) k++;
    return k;
}

static uint16_t rest_of(uint32_t control) { return control == BEND ? 0x2000 : 0; }

// Which controller a message moves, and to what. CONTROLS if none that is kept track of.
static uint32_t control_of(uint8_t status, uint8_t a, uint8_t b, uint16_t *value) {
    *value = b;
    if ((status & 0xf0) == 0xb0) return a < CC_MODES ? a : CONTROLS;
    if ((status & 0xf0) == 0xd0) return *value = a, PRESSURE;
    if ((status & 0xf0) == 0xe0) return *value = (uint16_t)(b << 7 | a), BEND;
    return CONTROLS;
}

static bool ring_push(Ring *ring, LiveEvent e) {
    uint32_t head = GET(ring->head);
    if ((e.status & 0xf0) == 0x90 && e.b == 0) e.status = 0x80 | (e.status & 15);
    if (head - atomic_load_explicit(&ring->tail, memory_order_acquire) == RING) {
        atomic_fetch_add(&lost_live, 1);
        atomic_store(&let_go, true);
        return false;
    }
    ring->items[head % RING] = e;
    atomic_store_explicit(&ring->head, head + 1, memory_order_release);
    return true;
}

void midi_device_event(uint32_t source, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b) {
    ring_push(&from_devices, (LiveEvent){host_time, DAW_LIVE, (uint16_t)source, status, a, b});
}

void midi_device_gone(uint32_t source) {
    ring_push(&from_ui, (LiveEvent){AudioGetCurrentHostTime(), DAW_LIVE, (uint16_t)source, SOURCE_GONE, 0, 0});
}

void midi_accept(uint32_t track, uint64_t sources, uint32_t channel, bool release) {
    atomic_store(&tracks[track].sources, sources);
    atomic_store(&tracks[track].channel, channel);
    if (release) atomic_store(&tracks[track].drop_live, true);
}

void daw_midi_send(uint32_t track, uint32_t status, uint32_t a, uint32_t b) {
    ring_push(&from_ui, (LiveEvent){AudioGetCurrentHostTime(), track, track == DAW_LIVE ? FROM_TYPING : FROM_UI, (uint8_t)status, a & 127, b & 127});
}

void daw_midi_panic(void) {
    atomic_store(&panic, true);
    buses_hush();
    daw_log("info", "midi.panic", 0, "everything was silenced");
}

static int64_t frames_in(int64_t ns) {
    const int64_t rate = engine_rate(), much = llabs(ns), frames = much / 1000000000 * rate + (much % 1000000000 * rate + 500000000) / 1000000000;
    return ns < 0 ? -frames : frames;
}

static int64_t ns_between(uint64_t from, uint64_t to) {
    return to < from ? -(int64_t)AudioConvertHostTimeToNanos(from - to) : (int64_t)AudioConvertHostTimeToNanos(to - from);
}

// `frame` counts on from the take's first through every pass of the loop.
static void take_push(uint64_t frame, uint8_t status, uint8_t a, uint8_t b, uint16_t source) {
    uint32_t head = GET(take_head);
    if (head - atomic_load_explicit(&take_tail, memory_order_acquire) == TAKE_RING) {
        atomic_fetch_add(&lost_take, 1);
        return;
    }
    take_events[head % TAKE_RING] = (DawTakeEvent){frame, status, a, b, 0, source};
    atomic_store_explicit(&take_head, head + 1, memory_order_release);
}

// Stamps an event with the timeline frame the player was hearing when they played it.
static void add_to_take(const LiveEvent *e, uint64_t pos, uint64_t output_time) {
    uint8_t kind = e->status & 0xf0;
    if (e->status != SOURCE_GONE && kind != 0x80 && kind != 0x90 && kind != 0xd0 && kind != 0xe0 && (kind != 0xb0 || e->a >= CC_MODES)) return;
    int64_t frame = (int64_t)pos + frames_in(ns_between(output_time, e->host_time)) - (int64_t)plan_now()->total;
    int64_t first = (int64_t)engine_roll_frame();
    if (kind == 0x90 && frame < first - EARLY_MS * engine_rate() / 1000) return;
    take_push((uint64_t)(frame < first ? first : frame), e->status, e->a, e->b, e->source);
}

// The end of a note always gets through; what it ends is looked up later.
static bool accepts(const MidiTrack *t, const LiveEvent *e) {
    if (e->status == SOURCE_GONE || (e->status & 0xf0) == 0x80) return true;
    if (GET(t->deaf)) return false;
    if (e->source >= DAW_MIDI_DEVICES) return true;
    uint32_t channel = GET(t->channel);
    return GET(t->sources) >> e->source & 1 && (channel == 0 || channel == (e->status & 15u) + 1);
}

// Played one block after it happened, a constant delay instead of jitter. That may be in a later block.
static void wait_for(const LiveEvent *e, uint64_t reference, uint32_t frames) {
    int64_t offset = frames_in(ns_between(reference, e->host_time)) + frames;
    uint64_t at = block_clock + (uint64_t)(offset > 0 ? offset : 0);
    uint32_t rank = rank_of(e->status);
    // One source's events keep their order, also where the ranks at one frame would swap them, as with
    // the start and end of a short note that are both late.
    if (at < latest[e->source].at) at = latest[e->source].at;
    if (at == latest[e->source].at && rank < latest[e->source].rank) at++;
    latest[e->source].at = at;
    latest[e->source].rank = rank;
    uint32_t i = waiting_count++;
    for (; i > 0 && waiting[i - 1].at > at; i--) waiting[i] = waiting[i - 1];
    waiting[i].at = at;
    waiting[i].track = e->track;
    waiting[i].source = e->source;
    waiting[i].status = e->status;
    waiting[i].a = e->a;
    waiting[i].b = e->b;
}

// What came in while the take was counted in, now that it is known when it began. Ends of notes that are
// not in it do no harm.
static void take_early(void) {
    uint64_t begun = engine_roll_host_time() - AudioConvertNanosToHostTime(EARLY_MS * 1000000ull);
    for (uint32_t i = early_count > EARLY ? early_count - EARLY : 0; i < early_count; i++) {
        LiveEvent e = early[i % EARLY];
        if (e.host_time >= begun) add_to_take(&e, engine_roll_frame() + plan_now()->total, e.host_time);
    }
}

static void drain(Ring *ring, uint64_t pos, uint32_t frames, uint64_t output_time, uint64_t reference, bool taking, bool counting) {
    uint32_t tail = GET(ring->tail), head = atomic_load_explicit(&ring->head, memory_order_acquire);
    for (; tail != head && waiting_count < RING; tail++) {
        LiveEvent e = ring->items[tail % RING];
        bool live = e.track == DAW_LIVE;
        if (live) e.track = seen_live;
        if (e.track >= DAW_MAX_TRACKS || (live && !accepts(&tracks[e.track], &e))) continue;
        if (live && taking) add_to_take(&e, pos, output_time);
        if (live && counting) early[early_count++ % EARLY] = e;
        wait_for(&e, reference, frames);
    }
    atomic_store_explicit(&ring->tail, tail, memory_order_release);
}

// Takes one thing off a track that a live player held.
static void drop_held(uint32_t i) {
    MidiTrack *t = &tracks[held[i].track];
    uint32_t c = held[i].channel, k = held[i].key;
    if (held[i].control) {
        // Unless the clips have moved it since.
        if (!(t->mine[c] >> momentary_ix(k) & 1)) t->rests[c] |= 1u << momentary_ix(k);
    } else if (--t->players[c][k] == 0) {
        DROP(t->live, c, k);
        t->sweep = true;
    }
    held[i] = held[--held_count];
}

// Lets go of all that live input holds on a track, and forgets what it was still to play. With `ui_too` also of what the
// UI and other tracks hold.
static void release_live(uint32_t track, bool ui_too) {
    for (uint32_t i = held_count; i-- > 0;)
        if (held[i].track == track && (ui_too || held[i].source < FROM_UI)) drop_held(i);
    for (uint32_t i = 0; i < waiting_count; i++)
        if (waiting[i].track == track && (ui_too || waiting[i].source != FROM_UI)) waiting[i].track = TAKEN;
}

static void empty(Ring *ring) { atomic_store_explicit(&ring->tail, atomic_load_explicit(&ring->head, memory_order_acquire), memory_order_release); }

// The device calls us at nearly even intervals, but its time stamps are exact. So a block's own time is
// its stamp less the most that has lately been ahead of the clock: later calls were merely held up.
static uint64_t block_time(uint64_t host_time, uint32_t frames) {
    uint64_t now = AudioGetCurrentHostTime();
    int64_t ahead = ns_between(now, host_time), block = (int64_t)ns_of_frames(frames);
    int64_t much = 2 * block > 20000000 ? 2 * block : 20000000;
    if (!lead_known || ahead > lead || ahead < lead - much) lead = ahead; // or it is another device
    else lead -= (lead - ahead) / 512;
    lead_known = true;
    uint64_t off = AudioConvertNanosToHostTime((uint64_t)llabs(lead));
    return lead < 0 ? host_time + off : host_time - off;
}

void midi_begin_block(uint64_t pos, uint32_t frames, uint64_t output_time) {
    block_clock += last_frames;
    chunk_clock = block_clock;
    last_frames = frames;
    offline = false;
    block_time_out = output_time;
    uint32_t left = 0;
    for (uint32_t i = 0; i < waiting_count; i++)
        if (waiting[i].track != TAKEN) waiting[left++] = waiting[i];
    waiting_count = left;

    uint32_t target = atomic_load(&live_track);
    if (target != seen_live) {
        if (seen_live < DAW_MAX_TRACKS) release_live(seen_live, false);
        seen_live = target;
    }
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++)
        if (atomic_exchange_explicit(&tracks[t].drop_live, false, memory_order_acquire)) release_live(t, false);
    bool quiet = atomic_exchange(&panic, false);
    if (atomic_exchange(&let_go, false) || quiet) {
        empty(&from_ui);
        empty(&from_devices);
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
            release_live(t, true);
            tracks[t].hush = tracks[t].hush || quiet;
        }
    }
    if (frames == 0) return;
    bool taking = engine_recording() && atomic_load(&take_on), counting = !taking && engine_take_open() && atomic_load(&take_on);
    if (taking && !was_taking) { // with what is already held, such as the pedal
        for (uint32_t i = 0; i < held_count; i++) {
            if (!held[i].control || held[i].track != seen_live || held[i].source == FROM_UI) continue;
            uint8_t k = held[i].key, kind = k == BEND ? 0xe0 : k == PRESSURE ? 0xd0 : 0xb0;
            uint8_t a = kind == 0xb0 ? k : held[i].value & 127, b = kind == 0xb0 ? held[i].value & 127 : held[i].value >> 7;
            take_push(engine_roll_frame(), kind | held[i].channel, a, b, held[i].source);
        }
        take_early();
    }
    if (!counting) early_count = 0;
    was_taking = taking;
    take_at = pos;
    uint64_t reference = block_time(output_time, frames);
    drain(&from_ui, pos, frames, output_time, reference, taking, counting);
    drain(&from_devices, pos, frames, output_time, reference, taking, counting);
}

void midi_begin_chunk(uint32_t from) {
    chunk_clock = block_clock + from;
    chunk_from = from;
}

uint64_t midi_heard_at(uint32_t offset, uint32_t lateness) {
    uint32_t total = plan_now()->total;
    uint64_t frames = (uint64_t)chunk_from + offset + (total > lateness ? total - lateness : 0);
    return block_time_out + AudioConvertNanosToHostTime(ns_of_frames(frames));
}

uint32_t midi_lateness(uint32_t track) { return atomic_load(&tracks[track].instrument) == DAW_HARDWARE_INSTRUMENT ? atomic_load(&tracks[track].lateness) : 0; }

void midi_clock(const Clock *c, uint32_t n) {
    if (ticker.on && (!c->rolling || c->pos != ticker.next)) {
        midi_out_send(DAW_LIVE, midi_heard_at(0, 0), 0xfc, 0, 0);
        ticker.on = false;
    }
    if (!c->rolling) return;
    double beat, tick = engine_rate() * 60.0 / tempo_at(c->pos, &beat) / 24;
    if (!ticker.on) {
        // Hardware can begin on a sixteenth only. It waits for the first tick, which comes there.
        uint64_t sixteenth = (uint64_t)ceil(beat * 4 - 1e-6);
        uint32_t place = sixteenth < 0x3fff ? (uint32_t)sixteenth : 0x3fff;
        if (place) midi_out_send(DAW_LIVE, midi_heard_at(0, 0), 0xf2, place & 127, (uint8_t)(place >> 7));
        midi_out_send(DAW_LIVE, midi_heard_at(0, 0), place ? 0xfb : 0xfa, 0, 0);
        ticker.on = true;
        ticker.tick = sixteenth * 6;
    }
    ticker.next = c->pos + n;
    // One that the tempo has moved out of the chunk before this one comes at once: none is lost or sent twice.
    for (;; ticker.tick++) {
        double at = ((double)ticker.tick - beat * 24) * tick;
        if (at > n - 0.5) return;
        midi_out_send(DAW_LIVE, midi_heard_at(at > 0 ? (uint32_t)lrint(at) : 0, 0), 0xf8, 0, 0);
    }
}

void midi_begin_offline(uint32_t n) {
    block_clock += last_frames;
    chunk_clock = block_clock;
    last_frames = n;
    offline = true;
}

// Forgets what is down. The instrument is to be silenced some other way.
static void forget(MidiTrack *t, uint32_t track) {
    for (uint32_t i = held_count; i-- > 0;)
        if (held[i].track == track) held[i] = held[--held_count];
    memset(t->clip, 0, sizeof t->clip);
    memset(t->live, 0, sizeof t->live);
    memset(t->down, 0, sizeof t->down);
    memset(t->players, 0, sizeof t->players);
    memset(t->mine, 0, sizeof t->mine);
    memset(t->rests, 0, sizeof t->rests);
    memset(t->sent, 0xff, sizeof t->sent); // UNKNOWN
    memset(t->set, 0xff, sizeof t->set);
    if (t->fx) memset(t->fx, 0, fx_bytes);
    t->first_end = NONE;
    t->hearing = (TrackSet){0};
    t->playing = t->sweep = t->chasing = t->starting = t->hush = false;
}

void midi_reset(void) {
    // The synth's steps are counted from here on, so what plays next does not depend on what did before.
    block_clock = (block_clock + last_frames + SYNTH_STEP - 1) & ~(uint64_t)(SYNTH_STEP - 1);
    chunk_clock = block_clock;
    last_frames = 0;
    for (uint32_t i = 0; i < DAW_MAX_TRACKS; i++) {
        MidiTrack *t = &tracks[i];
        void *synth = atomic_load(&t->synth);
        if (synth) memset(synth, 0, synth_bytes);
        forget(t, i);
        t->seen_instrument = DAW_NO_INSTRUMENT;
        t->seen_unit = NULL;
    }
    ticker.on = false;
    midi_out_rest(DAW_LIVE);
    waiting_count = 0;
    lead_known = was_taking = false;
    // Keys pressed meanwhile are not played late.
    empty(&from_ui);
    empty(&from_devices);
}

static bool room(const Batch *out, uint32_t n) { return out->count + n <= MAX_EVENTS; }

static void add(Batch *out, uint32_t offset, uint8_t status, uint32_t a, uint32_t b) {
    out->events[out->count++] = (DawMidi){offset, status, (uint8_t)a, (uint8_t)b, 0};
}

// Needs room for two. A key that is down already is struck again, unless that was at this very frame.
static void key_down(MidiTrack *t, Batch *out, uint32_t offset, uint32_t c, uint32_t p, uint32_t velocity) {
    if (HAS(t->down, c, p)) {
        if (t->on_at[c][p] == chunk_clock + offset) return;
        add(out, offset, 0x80 | c, p, 0);
    }
    add(out, offset, 0x90 | c, p, velocity);
    ADD(t->down, c, p);
    t->on_at[c][p] = chunk_clock + offset;
    t->used |= 1u << c;
}

// After whoever held the key has let go.
static void key_up(MidiTrack *t, Batch *out, uint32_t offset, uint32_t c, uint32_t p) {
    if (!HAS(t->down, c, p) || HAS(t->clip, c, p) || HAS(t->live, c, p)) return;
    if (!room(out, 1) || t->on_at[c][p] >= chunk_clock + offset) {
        t->sweep = true;
        return;
    }
    DROP(t->down, c, p);
    add(out, offset, 0x80 | c, p, 0);
}

// Ends every key that is down and that nobody holds. False if there is not enough room.
static bool sweep(MidiTrack *t, Batch *out) {
    for (uint32_t c = 0; t->sweep && c < CHANNELS; c++)
        for (uint32_t w = 0; w < 2; w++)
            for (uint64_t loose; (loose = t->down[c][w] & ~t->clip[c][w] & ~t->live[c][w]);) {
                if (!room(out, 1)) return false;
                uint32_t p = w * 64 + (uint32_t)__builtin_ctzll(loose);
                DROP(t->down, c, p);
                add(out, 0, 0x80 | c, p, 0);
            }
    t->sweep = false;
    return true;
}

static void set_control(MidiTrack *t, Batch *out, uint32_t offset, uint32_t c, uint32_t control, uint16_t value) {
    if (control == BEND) add(out, offset, 0xe0 | c, value & 127, value >> 7);
    else if (control == PRESSURE) add(out, offset, 0xd0 | c, value & 127, 0);
    else add(out, offset, 0xb0 | c, control, value & 127);
    t->sent[c][control] = value;
    t->used |= 1u << c;
}

static void clip_control(MidiTrack *t, Batch *out, uint32_t offset, uint32_t c, uint32_t control, uint16_t value) {
    set_control(t, out, offset, c, control, value);
    t->set[c][control] = value;
    uint32_t k = momentary_ix(control);
    if (k == MOMENTARY) return;
    t->rests[c] &= ~(1u << k);
    if (value == rest_of(control)) t->mine[c] &= ~(1u << k);
    else t->mine[c] |= 1u << k;
}

// Puts controllers back to rest, or to where a live player still holds them.
static bool flush_rests(MidiTrack *t, uint32_t track, Batch *out, uint32_t offset) {
    for (uint32_t c = 0; c < CHANNELS; c++)
        for (; t->rests[c]; t->rests[c] &= t->rests[c] - 1) {
            uint32_t k = (uint32_t)__builtin_ctz(t->rests[c]), control = momentary[k];
            uint16_t value = rest_of(control);
            for (uint32_t i = 0; i < held_count; i++)
                if (held[i].control && held[i].track == track && held[i].channel == c && held[i].key == control) value = held[i].value;
            if (t->sent[c][control] != value) {
                if (!room(out, 1)) return false;
                set_control(t, out, offset, c, control, value);
            }
            t->mine[c] &= ~(1u << k);
            t->set[c][control] = UNKNOWN;
        }
    return true;
}

// The clips' side

// The next note at or after `from` that starts and ends around `pos`, or NONE.
static uint64_t under_way(const Notes *list, uint64_t lo, uint64_t hi, uint64_t from, uint64_t pos) {
    while (lo < hi && hi > from) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (list->reach[mid] <= pos) return NONE;
        uint64_t found = under_way(list, lo, mid, from, pos);
        if (found != NONE) return found;
        if (mid >= from && list->notes[mid].end > pos) return mid;
        lo = mid + 1;
    }
    return NONE;
}

static uint64_t first_note(const Notes *list, uint64_t frame) {
    uint64_t lo = 0, hi = list ? list->count : 0;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (list->notes[mid].start < frame) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

static uint64_t first_control(const Notes *list, uint64_t frame) {
    uint64_t lo = 0, hi = list ? list->control_count : 0;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (list->controls[mid].frame < frame) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

// The last event of a lane before `frame`, or NONE.
static uint64_t last_before(const Notes *list, const Lane *lane, uint64_t frame) {
    uint32_t lo = 0, hi = lane->count;
    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2;
        if (list->controls[list->order[lane->first + mid]].frame < frame) lo = mid + 1;
        else hi = mid;
    }
    return lo ? list->order[lane->first + lo - 1] : NONE;
}

static void hold(MidiTrack *t, uint32_t c, uint32_t p, uint64_t end) {
    // Two notes on one key: it is up when both have ended.
    if (!HAS(t->clip, c, p) || t->ends[c][p] < end) t->ends[c][p] = end;
    ADD(t->clip, c, p);
    if (end < t->first_end) t->first_end = end;
}

static void find_first_end(MidiTrack *t) {
    t->first_end = NONE;
    for (uint32_t c = 0; c < CHANNELS; c++)
        for (uint32_t w = 0; w < 2; w++)
            for (uint64_t left = t->clip[c][w]; left; left &= left - 1) {
                uint64_t end = t->ends[c][w * 64 + (uint32_t)__builtin_ctzll(left)];
                if (end < t->first_end) t->first_end = end;
            }
}

// Another list while playing: notes that are gone or shorter end now, longer ones go on, and what
// controllers show is found again.
static void compare(MidiTrack *t, const Notes *list, uint64_t pos) {
    static uint64_t found[CHANNELS][128];
    t->note_at = first_note(list, t->note_from);
    t->control_at = first_control(list, t->control_from);
    for (uint32_t c = 0; c < CHANNELS; c++)
        for (uint32_t w = 0; w < 2; w++)
            for (uint64_t left = t->clip[c][w]; left; left &= left - 1) found[c][w * 64 + (uint32_t)__builtin_ctzll(left)] = 0;
    for (uint64_t i = list ? under_way(list, 0, list->count, 0, pos) : NONE; i < t->note_at; i = under_way(list, 0, list->count, i + 1, pos)) {
        const DawNote *note = &list->notes[i];
        uint32_t c = note->channel & t->fold, p = note->pitch & 127;
        if (HAS(t->clip, c, p) && found[c][p] < note->end) found[c][p] = note->end;
    }
    for (uint32_t c = 0; c < CHANNELS; c++) {
        for (uint32_t w = 0; w < 2; w++)
            for (uint64_t left = t->clip[c][w]; left; left &= left - 1) {
                uint32_t p = w * 64 + (uint32_t)__builtin_ctzll(left);
                t->ends[c][p] = found[c][p];
                if (found[c][p]) continue;
                DROP(t->clip, c, p);
                t->sweep = true;
            }
        // What was moved by an event that is gone.
        for (uint32_t k = 0; k < MOMENTARY; k++) {
            if (!(t->mine[c] >> k & 1)) continue;
            bool known = false;
            for (uint32_t i = 0; list && i < list->lane_count; i++)
                known = known || (((list->lanes[i].key >> 8) & t->fold) == c && (list->lanes[i].key & 255) == momentary[k] && last_before(list, &list->lanes[i], pos) != NONE);
            if (!known) t->rests[c] |= 1u << k;
        }
    }
    find_first_end(t);
    t->chasing = true;
}

// Sets every controller to its latest value before the playhead.
static bool chase(MidiTrack *t, const Notes *list, Batch *out, uint64_t pos) {
    static uint32_t last[CHANNELS][CONTROLS]; // more than one lane has a claim if channels are folded
    if (!list) return true;
    memset(last, 0, sizeof last);
    for (int pass = 0; pass < 2; pass++)
        for (uint32_t i = 0; i < list->lane_count; i++) {
            uint64_t at = last_before(list, &list->lanes[i], pos);
            if (at == NONE) continue;
            uint32_t c = (list->lanes[i].key >> 8) & t->fold, control = list->lanes[i].key & 255, *best = &last[c][control];
            if (pass == 0 && at + 1 > *best) *best = (uint32_t)at + 1;
            if (pass == 0 || at + 1 != *best) continue;
            const DawControl *e = &list->controls[at];
            uint16_t value;
            control_of(e->status, e->a, e->b, &value);
            // After an edit only if the clips now say something else: a live player may have moved it.
            if ((t->chase_all ? t->sent : t->set)[c][control] != value) {
                if (!room(out, 1)) return false;
                clip_control(t, out, 0, c, control, value);
            }
            t->set[c][control] = value;
        }
    return true;
}

// Starts the notes that are under way where playback begins, so a long chord is heard from anywhere.
static bool start_middle(MidiTrack *t, const Notes *list, Batch *out, uint64_t pos) {
    for (uint64_t i = list ? under_way(list, 0, list->count, 0, pos) : NONE; i < t->note_at; i = under_way(list, 0, list->count, i + 1, pos)) {
        const DawNote *note = &list->notes[i];
        uint32_t c = note->channel & t->fold, p = note->pitch & 127;
        if (!HAS(t->clip, c, p)) {
            if (!room(out, 2)) return false;
            key_down(t, out, 0, c, p, note->velocity);
        }
        hold(t, c, p, note->end);
    }
    return true;
}

static void end_notes(MidiTrack *t, Batch *out, uint32_t offset, uint64_t frame) {
    for (uint32_t c = 0; c < CHANNELS; c++)
        for (uint32_t w = 0; w < 2; w++)
            for (uint64_t left = t->clip[c][w]; left; left &= left - 1) {
                uint32_t p = w * 64 + (uint32_t)__builtin_ctzll(left);
                if (t->ends[c][p] > frame) continue;
                DROP(t->clip, c, p);
                key_up(t, out, offset, c, p);
            }
    find_first_end(t);
}

// The live players' side

static uint32_t find_held(uint32_t track, uint16_t source, uint32_t c, uint32_t key, bool control) {
    uint32_t i = 0;
    while (i < held_count && !(held[i].track == track && held[i].source == source && held[i].channel == c && held[i].key == key && held[i].control == control)) i++;
    return i;
}

static uint32_t add_held(uint32_t track, uint16_t source, uint32_t c, uint32_t key, bool control) {
    if (held_count == MAX_OPEN) return MAX_OPEN;
    held[held_count].track = track;
    held[held_count].source = source;
    held[held_count].channel = (uint8_t)c;
    held[held_count].key = (uint8_t)key;
    held[held_count].control = control;
    return held_count++;
}

// Needs room for three.
static void play_live(MidiTrack *t, uint32_t track, Batch *out, uint32_t offset, uint16_t source, uint8_t status, uint8_t a, uint8_t b) {
    uint32_t c = status & t->fold, kind = status & 0xf0;
    if (status == SOURCE_GONE || (kind == 0xb0 && a >= CC_MODES)) {
        // 120 and 123 end the player's notes, 121 resets their controllers.
        bool all = status == SOURCE_GONE;
        for (uint32_t i = held_count; i-- > 0;) {
            if (held[i].track != track || held[i].source != source || (!all && held[i].channel != c)) continue;
            if (!all && held[i].control != (a == 121)) continue;
            uint32_t was = held[i].channel, key = held[i].key;
            bool note = !held[i].control;
            drop_held(i);
            if (note) key_up(t, out, offset, was, key);
        }
        flush_rests(t, track, out, offset);
        // From another track it is about that one's notes only.
        if (!all && source < FROM_TRACK && room(out, 1)) add(out, offset, 0xb0 | c, a, b);
        return;
    }
    if (kind == 0x80 || kind == 0x90) {
        uint32_t i = find_held(track, source, c, a, false);
        if (kind == 0x80) {
            if (i == held_count) return; // begun before anyone listened, or ended already
            drop_held(i);
            key_up(t, out, offset, c, a);
            return;
        }
        if (i == held_count) {
            if (add_held(track, source, c, a, false) == MAX_OPEN) {
                atomic_fetch_add_explicit(&lost_live, 1, memory_order_relaxed);
                return;
            }
            t->players[c][a]++;
            ADD(t->live, c, a);
        }
        // The song may have stopped where it was soft. Not at the stop itself: what fades out then would get louder.
        uint16_t left = t->set[c][CC_EXPRESSION];
        if (!t->playing && left != UNKNOWN && left != 127 && t->sent[c][CC_EXPRESSION] == left) set_control(t, out, offset, c, CC_EXPRESSION, 127);
        key_down(t, out, offset, c, a, b);
        return;
    }
    uint16_t value;
    uint32_t control = control_of(status, a, b, &value);
    if (control == CONTROLS) {
        add(out, offset, (uint8_t)(kind | c), a, b);
        return;
    }
    set_control(t, out, offset, c, control, value);
    uint32_t k = momentary_ix(control);
    if (k == MOMENTARY) return;
    t->mine[c] &= ~(1u << k);
    t->rests[c] &= ~(1u << k);
    uint32_t i = find_held(track, source, c, control, true);
    if (value == rest_of(control)) {
        if (i < held_count) held[i] = held[--held_count];
    } else {
        if (i == held_count) i = add_held(track, source, c, control, true);
        if (i < MAX_OPEN) held[i].value = value;
    }
}

// What a track hears of others in this chunk, all of which have been collected before it. It is there only now: what finds
// no room cannot wait for the next chunk.
typedef struct {
    TrackSet from;               // which tracks still have some
    uint32_t at[DAW_MAX_TRACKS]; // the first of each not played yet
} Passed;

static uint16_t passed_by(uint32_t from) { return (uint16_t)(FROM_TRACK + from); }

// The track whose event is the next, or DAW_MAX_TRACKS.
static uint32_t next_passed(const Passed *p) {
    uint32_t best = DAW_MAX_TRACKS;
    for (uint32_t b = track_next(&p->from, 0); b < DAW_MAX_TRACKS; b = track_next(&p->from, b + 1)) {
        if (best == DAW_MAX_TRACKS || batches[b].events[p->at[b]].offset < batches[best].events[p->at[best]].offset) best = b;
    }
    return best;
}

// Whether a take is under way on the track in this block, which what it hears goes into as well.
static bool takes(uint32_t track) { return was_taking && !offline && track == seen_live; }

// Lets go of all that another track holds on this one.
static void release_passed(uint32_t track, uint32_t from) {
    for (uint32_t i = held_count; i-- > 0;)
        if (held[i].track == track && held[i].source == passed_by(from)) drop_held(i);
    if (takes(track)) take_push(take_at + chunk_from, SOURCE_GONE, 0, 0, passed_by(from));
}

static void play_passed(MidiTrack *t, uint32_t track, Batch *out, uint32_t from, const DawMidi *e) {
    uint16_t source = passed_by(from);
    uint8_t kind = e->status & 0xf0;
    uint16_t value;
    uint32_t control = control_of(e->status, e->a, e->b, &value);
    // A track puts all to rest when it stops, also what it never moved, which others here may have.
    if (control != CONTROLS && momentary_ix(control) < MOMENTARY && value == rest_of(control) && find_held(track, source, e->status & t->fold, control, true) == held_count) return;
    if (takes(track)) {
        // Where it was played, not where it is heard: nobody's fingers followed the sound.
        uint64_t frame = take_at + chunk_from + e->offset, first = engine_roll_frame();
        if (frame < first) frame = first;
        if (kind == 0x80 || kind == 0x90 || control != CONTROLS) take_push(frame, e->status, e->a, e->b, source);
        else if (kind == 0xb0 && e->a != 121) take_push(frame, SOURCE_GONE, 0, 0, source);
    }
    play_live(t, track, out, e->offset, source, e->status, e->a, e->b);
}

// Controllers as they stand on a track that is heard from now on.
static void catch_up(MidiTrack *t, uint32_t track, Batch *out, uint32_t from) {
    for (uint32_t c = 0; c < CHANNELS; c++)
        for (uint32_t k = 0; k < CONTROLS; k++) {
            uint16_t value = tracks[from].sent[c][k];
            if (value == UNKNOWN || value == t->sent[c & t->fold][k] || !room(out, 3)) continue;
            DawMidi e = {0, (uint8_t)(0xb0 | c), (uint8_t)k, (uint8_t)value, 0};
            if (k == BEND) e.status = (uint8_t)(0xe0 | c), e.a = value & 127, e.b = (uint8_t)(value >> 7);
            else if (k == PRESSURE) e.status = (uint8_t)(0xd0 | c), e.a = (uint8_t)value, e.b = 0;
            play_passed(t, track, out, from, &e);
        }
}

// Finds out which tracks this one hears in this chunk. Keys and pedals of one that it no longer hears are let go.
static void hear_tracks(MidiTrack *t, uint32_t track, Passed *p, TrackSet *fresh) {
    const Routes *r = atomic_load_explicit(&routes, memory_order_acquire);
    TrackSet hears = {0};
    p->from = *fresh = hears;
    if (!r && !track_any(&t->hearing)) return;
    for (uint32_t b = r ? track_next(&r->hears[track], 0) : DAW_MAX_TRACKS; b < DAW_MAX_TRACKS; b = track_next(&r->hears[track], b + 1)) {
        if (!tracks[b].passes) continue;
        track_add(&hears, b);
        p->at[b] = 0;
        if (batches[b].count) track_add(&p->from, b);
    }
    for (uint32_t b = track_next(&t->hearing, 0); b < DAW_MAX_TRACKS; b = track_next(&t->hearing, b + 1))
        if (!track_in(&hears, b)) release_passed(track, b);
    for (uint32_t b = track_next(&hears, 0); b < DAW_MAX_TRACKS; b = track_next(&hears, b + 1))
        if (!track_in(&t->hearing, b)) track_add(fresh, b);
    t->hearing = hears;
}

static void skip_live(uint32_t track, uint32_t n) {
    for (uint32_t i = 0; i < waiting_count && waiting[i].at < chunk_clock + n; i++)
        if (waiting[i].track == track) waiting[i].track = TAKEN;
}

// Everything in `n` frames, in the order it happens, as far as there is room.
static bool play(MidiTrack *t, uint32_t track, const Notes *list, Passed *passed, Batch *out, uint64_t pos, uint32_t n) {
    uint32_t w = 0;
    // Late events all belong at offset 0. These keep one from ending or striking a key again at the
    // frame another struck it.
    uint64_t note_floor = 0, live_floor = 0;
    uint32_t live_rank = 0;
    for (;;) {
        while (w < waiting_count && waiting[w].track != track) w++;
        uint64_t end = t->first_end, live = w < waiting_count ? waiting[w].at : NONE;
        uint64_t control = list && t->control_at < list->control_count ? list->controls[t->control_at].frame : NONE;
        uint64_t note = list && t->note_at < list->count ? list->notes[t->note_at].start : NONE;
        // As offsets, 0 for what is late.
        end = end == NONE ? NONE : end > pos ? end - pos : 0;
        control = control == NONE ? NONE : control > pos ? control - pos : 0;
        note = note == NONE ? NONE : note > pos ? note - pos : 0;
        if (note < note_floor) note = note_floor;
        if (live != NONE) {
            live = live > chunk_clock ? live - chunk_clock : 0;
            if (live <= live_floor) live = live_floor + (rank_of(waiting[w].status) < live_rank);
        }
        uint64_t clips = end < control ? end : control, others = note < live ? note : live;
        uint64_t next = clips < others ? clips : others;
        uint32_t from = track_any(&passed->from) ? next_passed(passed) : DAW_MAX_TRACKS;
        if (from < DAW_MAX_TRACKS && batches[from].events[passed->at[from]].offset < next) {
            if (!room(out, 3)) return false;
            play_passed(t, track, out, from, &batches[from].events[passed->at[from]]);
            if (++passed->at[from] == batches[from].count) track_drop(&passed->from, from);
            continue;
        }
        if (next >= n) return true;
        if (!room(out, 3)) return false;
        uint32_t offset = (uint32_t)next;
        if (end == next) {
            end_notes(t, out, offset, pos + offset);
        } else if (control == next) {
            const DawControl *e = &list->controls[t->control_at++];
            uint16_t value;
            uint32_t which = control_of(e->status, e->a, e->b, &value);
            if (which != CONTROLS) clip_control(t, out, offset, e->status & t->fold, which, value);
        } else if (note == next) {
            const DawNote *x = &list->notes[t->note_at];
            uint32_t c = x->channel & t->fold, p = x->pitch & 127;
            if (x->start < pos && HAS(t->down, c, p) && t->on_at[c][p] == chunk_clock + offset) {
                note_floor = next + 1;
                continue;
            }
            t->note_at++;
            key_down(t, out, offset, c, p, x->velocity);
            hold(t, c, p, x->end > pos + offset ? x->end : pos + offset + 1);
        } else {
            waiting[w].track = TAKEN;
            live_floor = next;
            live_rank = rank_of(waiting[w].status);
            play_live(t, track, out, offset, waiting[w].source, waiting[w].status, waiting[w].a, waiting[w].b);
        }
    }
}

// Stable, and nothing above ever ends a key at the frame it starts, so the ranks can be sorted by.
static void in_order(Batch *out) {
    for (uint32_t i = 1; i < out->count; i++) {
        DawMidi e = out->events[i];
        uint32_t k = i, rank = rank_of(e.status);
        for (; k > 0 && (out->events[k - 1].offset > e.offset || (out->events[k - 1].offset == e.offset && rank_of(out->events[k - 1].status) > rank)); k--)
            out->events[k] = out->events[k - 1];
        out->events[k] = e;
    }
}

// Whatever the instrument was up to: no sound, and all momentary controllers at rest.
static void silence(MidiTrack *t, Batch *out, uint32_t channels) {
    for (uint32_t c = 0; c < CHANNELS; c++) {
        if (!(channels >> c & 1)) continue;
        for (uint32_t k = 0; k < MOMENTARY; k++) set_control(t, out, 0, c, momentary[k], rest_of(momentary[k]));
        add(out, 0, 0xb0 | c, 123, 0);
        add(out, 0, 0xb0 | c, CC_MODES, 0);
    }
}

// Plays the batch, which must be sorted, in stretches short enough for the synth's automation. After an
// event, or a start between two steps, one ends at the next step, so the block size makes no difference.
static float send_l[DAW_MAX_TRACKS][CHUNK], send_r[DAW_MAX_TRACKS][CHUNK];

static void play_synth(MidiTrack *t, void *synth, const PluginTime *now, Batch *batch, float *l, float *r, uint32_t n) {
    uint32_t params[MAX_SYNTH_WORDS];
    for (uint32_t i = 0; i < synth_words; i++) params[i] = GET(t->params[i]);
    const Autos *a = now->autos && now->autos->kinds & 1u << DAW_AUTO_SYNTH ? now->autos : NULL;
    static const OwnSound none;
    static const float nothing[1];
    const OwnSound *own = atomic_load_explicit(&t->own, memory_order_acquire);
    if (!own) own = &none;
    float *sl = send_l[t - tracks], *sr = send_r[t - tracks];
    t->sends = own->how.sends;
    t->aux = own->how.aux;
    if (t->sends) memset(sl, 0, n * sizeof *sl), memset(sr, 0, n * sizeof *sr);
    size_t pack_len;
    const uint8_t *pack = pack_bytes(&pack_len);
    if (!pack) pack = instruments; // of which none are taken
    uint32_t next = 0;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        for (uint32_t i = next, odd = from;; odd = batch->events[i++].offset) {
            uint32_t on_step = odd + (uint32_t)(-(chunk_clock + odd) & (SYNTH_STEP - 1));
            if (odd >= to || on_step >= to) break;
            if (on_step > odd) to = on_step;
            if (i == batch->count) break;
        }
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_SYNTH || lane->param >= synth_words) continue;
            float value = daw_auto_value(DAW_AUTO_SYNTH, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            memcpy(&params[lane->param], &value, sizeof value);
        }
        uint32_t first = next;
        for (; next < batch->count && (batch->events[next].offset < to || to == n); next++) batch->events[next].offset -= from;
        double beat = now->rolling ? now->beat + from * now->tempo / 60 / engine_rate() : -1;
        if (!daw_synth_render(synth, params, &own->how, own->samples ? own->samples : nothing, own->count, engine_rate(), now->tempo, beat, batch->events + first, next - first, instruments, sizeof instruments, pack, pack_len, l + from, to - from, r + from, to - from, sl + from, t->sends ? to - from : 0, sr + from, t->sends ? to - from : 0))
            atomic_fetch_add_explicit(&t->faults, 1, memory_order_relaxed);
    }
}

// Between what the track plays and its instrument. All of a chunk has the settings from where it begins.
static void run_note_fx(MidiTrack *t, const PluginTime *now, Batch *out, bool rests, uint32_t n) {
    uint32_t params[MAX_FX_WORDS];
    for (uint32_t i = 0; i < fx_words; i++) params[i] = GET(t->fx_params[i]);
    const Autos *a = now->autos && now->autos->kinds & 1u << DAW_AUTO_NOTES ? now->autos : NULL;
    for (uint32_t i = 0; a && i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_NOTES || lane->param >= fx_words) continue;
        float value = daw_auto_value(DAW_AUTO_NOTES, lane->param, lane_height(a, lane, now->pos, now->rolling));
        memcpy(&params[lane->param], &value, sizeof value);
    }
    before_fx.count = out->count;
    memcpy(before_fx.events, out->events, out->count * sizeof *out->events);
    double per_beat = engine_rate() * 60.0 / now->tempo;
    out->count = (uint32_t)daw_note_fx(t->fx, params, GET(t->fx_scale), now->rolling ? now->beat : -1, per_beat, rests, before_fx.events, before_fx.count, out->events, MAX_EVENTS, n);
    in_order(out);
}

const uint32_t *midi_order(void) {
    static uint32_t plain[DAW_MAX_TRACKS];
    const Routes *r = atomic_load_explicit(&routes, memory_order_acquire);
    if (r) return r->order;
    if (!plain[DAW_MAX_TRACKS - 1])
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) plain[t] = t;
    return plain;
}

void midi_carry_solo(bool solo[DAW_MAX_TRACKS]) {
    const Routes *r = atomic_load_explicit(&routes, memory_order_acquire);
    for (uint32_t i = 0; r && i < DAW_MAX_TRACKS; i++)
        if (solo[r->order[i]] && r->into[r->order[i]] < DAW_MAX_TRACKS) solo[r->into[r->order[i]]] = true;
}

void midi_collect(uint32_t track, const PluginTime *now, bool muted, bool shut, uint32_t n) {
    MidiTrack *t = &tracks[track];
    Batch *out = &batches[track];
    out->count = 0;
    t->passes = false;
    t->sounds = DAW_NO_INSTRUMENT;
    uint32_t instrument = atomic_load(&t->instrument);
    if (instrument == DAW_NO_INSTRUMENT && t->seen_instrument == DAW_NO_INSTRUMENT) return skip_live(track, n);
    void *synth = atomic_load_explicit(&t->synth, memory_order_acquire);
    const void *unit = instrument == DAW_PLUGIN_INSTRUMENT ? plugins_instrument(track) : NULL;
    if (instrument != t->seen_instrument || unit != t->seen_unit) {
        // The old instrument never hears the ends of its notes, so the new one starts from silence.
        if (t->seen_instrument == DAW_HARDWARE_INSTRUMENT && !offline) midi_out_rest(track);
        t->seen_instrument = instrument;
        t->seen_unit = unit;
        t->fold = instrument == DAW_PLUGIN_INSTRUMENT || instrument == DAW_TRACK_INSTRUMENT ? CHANNELS - 1 : 0;
        forget(t, track);
        // Not just let go: what it played when it was last heard must not fade out now.
        if (synth) memset(synth, 0, synth_bytes);
        if (instrument == DAW_NO_INSTRUMENT) return skip_live(track, n);
        silence(t, out, t->fold ? t->used | 1u : 1u);
    }
    if (t->hush) {
        t->hush = false;
        memset(t->clip, 0, sizeof t->clip);
        t->first_end = NONE;
        t->sweep = true;
        out->count = 0;
        silence(t, out, t->fold ? 0xffff : 1);
    }

    bool playing = now->rolling && !muted, jumped = playing && (!t->playing || t->next != now->pos);
    bool rests = t->playing && (!playing || jumped);
    const Notes *list = playing ? atomic_load_explicit(&t->notes, memory_order_acquire) : NULL;
    uint64_t serial = list ? list->serial : 0;
    if (rests) {
        memset(t->clip, 0, sizeof t->clip);
        t->first_end = NONE;
        t->sweep = true;
        for (uint32_t c = 0; c < CHANNELS; c++) t->rests[c] |= t->mine[c];
        t->chasing = t->starting = false;
    }
    if (jumped) {
        t->note_at = first_note(list, now->pos);
        t->control_at = first_control(list, now->pos);
        t->note_from = t->control_from = now->pos;
        t->chasing = t->chase_all = t->starting = true;
    } else if (playing && serial != t->serial) {
        compare(t, list, now->pos);
    }
    t->serial = serial;
    t->playing = playing;
    t->next = now->pos + n;

    // A sound that plays to its end whatever its key does would go on for as long as it is. After a jump, as in a loop, it may.
    if (rests && !playing && instrument == DAW_SYNTH_INSTRUMENT) {
        const OwnSound *own = atomic_load_explicit(&t->own, memory_order_acquire);
        if (own && (own->pads || own->how.shot)) add(out, 0, 0xb0, 123, 0);
    }

    Passed passed;
    TrackSet fresh;
    hear_tracks(t, track, &passed, &fresh);
    bool all = sweep(t, out) && flush_rests(t, track, out, 0);
    if (all && t->chasing) {
        all = chase(t, list, out, now->pos);
        // What came in between while there was no room is part of what was just found.
        if (all) {
            uint64_t from = first_control(list, now->pos);
            if (t->control_at < from) t->control_at = from;
            t->chasing = t->chase_all = false;
        }
    }
    if (all && t->starting) t->starting = !(all = start_middle(t, list, out, now->pos));
    for (uint32_t b = all ? track_next(&fresh, 0) : DAW_MAX_TRACKS; b < DAW_MAX_TRACKS; b = track_next(&fresh, b + 1)) catch_up(t, track, out, b);
    if (all) all = play(t, track, list, &passed, out, now->pos, n);
    // The ends of notes may be among what is lost now, so all of them end.
    for (uint32_t b = all ? DAW_MAX_TRACKS : track_next(&passed.from, 0); b < DAW_MAX_TRACKS; b = track_next(&passed.from, b + 1)) release_passed(track, b);
    if (!all) atomic_fetch_add_explicit(&t->deferred, 1, memory_order_relaxed);
    t->note_from = list && t->note_at < list->count && list->notes[t->note_at].start < t->next ? list->notes[t->note_at].start : t->next;
    t->control_from = list && t->control_at < list->control_count && list->controls[t->control_at].frame < t->next ? list->controls[t->control_at].frame : t->next;
    in_order(out);
    run_note_fx(t, now, out, rests, n);
    t->sends = false;
    t->passes = !shut;
    if (instrument == DAW_TRACK_INSTRUMENT) return;
    if (instrument != DAW_HARDWARE_INSTRUMENT) {
        t->sounds = instrument;
        return;
    }
    // Here and not in midi_render, since several tracks may be there at once.
    uint32_t late = plan_now()->slots[track][DAW_INSTRUMENT_SLOT];
    for (uint32_t i = 0; !offline && i < out->count; i++) midi_out_send(track, midi_heard_at(out->events[i].offset, late), out->events[i].status, out->events[i].a, out->events[i].b);
}

bool midi_sends(uint32_t track, float **l, float **r, uint32_t *aux) {
    *l = send_l[track], *r = send_r[track], *aux = tracks[track].aux;
    return tracks[track].sends && *aux < DAW_MAX_AUX;
}

void midi_render(uint32_t track, const PluginTime *now, float *l, float *r, uint32_t n) {
    MidiTrack *t = &tracks[track];
    Batch *batch = &batches[track];
    if (t->sounds == DAW_NO_INSTRUMENT) return;
    void *synth = atomic_load_explicit(&t->synth, memory_order_acquire);
    if (t->sounds == DAW_PLUGIN_INSTRUMENT) plugins_play(track, now, batch->events, batch->count, l, r, n);
    else if (synth) play_synth(t, synth, now, batch, l, r, n);
}

int32_t midi_init(const DawSizes *sizes) {
    if (sizes->synth_params > sizeof tracks[0].params || sizes->synth_params % 4 != 0 || sizes->note_fx_params > sizeof tracks[0].fx_params || sizes->note_fx_params % 4 != 0) {
        daw_log("error", "midi.init", DAW_ERR_LIMIT, "the settings of a synth or of MIDI effects do not fit MAX_SYNTH_WORDS or MAX_FX_WORDS");
        return DAW_ERR_LIMIT;
    }
    synth_words = (uint32_t)(sizes->synth_params / 4);
    synth_bytes = sizes->synth;
    fx_words = (uint32_t)(sizes->note_fx_params / 4);
    fx_bytes = sizes->note_fx;
    // Kept if the engine is started again, as in tests.
    static void *fx_memory;
    if (!fx_memory) fx_memory = malloc(fx_bytes * DAW_MAX_TRACKS);
    if (!fx_memory) {
        daw_log("error", "midi.init", DAW_ERR_NO_MEMORY, "no room for MIDI effects");
        return DAW_ERR_NO_MEMORY;
    }
    memset(tracks, 0, sizeof tracks); // written, so that the audio thread never page-faults
    for (uint32_t i = 0; i < DAW_MAX_TRACKS; i++) tracks[i].fx = (uint8_t *)fx_memory + i * fx_bytes;
    for (uint32_t i = 0; i < DAW_MAX_TRACKS; i++) {
        atomic_store(&tracks[i].sources, UINT64_MAX);
        forget(&tracks[i], i);
    }
    return 0;
}

static void retire(Notes *old) {
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired;
    retired = old;
}

static void free_sound(OwnSound *old) {
    if (old && old->pads && --old->pads->users == 0) free(old->pads);
    free(old);
}

// Main thread.
static void put_sound(MidiTrack *t, OwnSound *fresh) {
    OwnSound *old = atomic_exchange(&t->own, fresh);
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired_sounds;
    retired_sounds = old;
}

void midi_drop_sounds(void) {
    for (int i = 0; i < DAW_MAX_TRACKS; i++) put_sound(&tracks[i], NULL);
}

static void free_sounds(uint64_t before) {
    for (OwnSound **at = &retired_sounds; *at;) {
        OwnSound *old = *at;
        if (before < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free_sound(old);
    }
}

static void free_routes(uint64_t before) {
    for (Routes **at = &retired_routes; *at;) {
        Routes *old = *at;
        if (before < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
}

void midi_poll(void) {
    uint64_t epoch = engine_epoch();
    free_sounds(epoch);
    free_routes(epoch);
    for (Notes **at = &retired; *at;) {
        Notes *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
    for (int i = 0; i < DAW_MAX_TRACKS; i++) {
        MidiTrack *t = &tracks[i];
        bool faulted = atomic_exchange(&t->faults, 0) != 0;
        if (faulted && !t->fault_logged) daw_log("warn", "synth.render", i, "the synth made non-finite audio: it was silenced and reset");
        t->fault_logged = faulted;
        uint32_t deferred = atomic_exchange(&t->deferred, 0);
        if (deferred) daw_log("warn", "midi.play", (int32_t)deferred, "more events at once than fit: in this many chunks some were left for the next");
    }
    uint32_t lost = atomic_exchange(&lost_live, 0);
    if (lost) diag_add(DIAG_MIDI, lost);
    if (lost) daw_log("warn", "midi.live", (int32_t)lost, "events arrived faster than they could be handled: this many were lost");
    lost = atomic_exchange(&lost_take, 0);
    if (lost) daw_log("warn", "midi.take", (int32_t)lost, "the take was not collected in time: it lacks this many events");
}

// Only for shutdown, once nothing renders any more.
void midi_free(void) {
    for (int i = 0; i < DAW_MAX_TRACKS; i++) {
        atomic_store(&tracks[i].instrument, DAW_NO_INSTRUMENT);
        free(atomic_exchange(&tracks[i].notes, NULL));
        free(atomic_exchange(&tracks[i].synth, NULL));
        free_sound(atomic_exchange(&tracks[i].own, NULL));
    }
    free_sounds(UINT64_MAX);
    free(atomic_exchange(&routes, NULL));
    free_routes(UINT64_MAX);
    while (retired) {
        Notes *old = retired;
        retired = old->next_retired;
        free(old);
    }
}

static MidiTrack *track_at(const char *op, uint32_t track) {
    if (track < DAW_MAX_TRACKS) return &tracks[track];
    daw_log("warn", op, DAW_ERR_LIMIT, "no such track");
    return NULL;
}

int32_t daw_midi_set_instrument(uint32_t track, uint32_t instrument) {
    MidiTrack *t = track_at("midi.instrument", track);
    if (!t) return DAW_ERR_LIMIT;
    if (instrument == DAW_SYNTH_INSTRUMENT && !atomic_load(&t->synth)) {
        void *fresh = malloc(synth_bytes);
        if (!fresh) {
            daw_log("error", "midi.instrument", DAW_ERR_NO_MEMORY, "no room for a synth");
            return DAW_ERR_NO_MEMORY;
        }
        memset(fresh, 0, synth_bytes); // written, not calloc'd: the audio thread must not page-fault
        atomic_store_explicit(&t->synth, fresh, memory_order_release);
    }
    bool waited = midi_lateness(track) != 0;
    atomic_store(&t->instrument, instrument);
    if (waited || midi_lateness(track)) plan_update();
    return 0;
}

// Every track after those it hears. The app offers no circle. In one that is here all the same, one track hears less.
static void put_in_order(Routes *r) {
    TrackSet done = {0};
    for (uint32_t at = 0; at < DAW_MAX_TRACKS;) {
        uint32_t was = at;
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
            if (track_in(&done, t) || !track_within(&r->hears[t], &done)) continue;
            r->order[at++] = t;
            track_add(&done, t);
        }
        if (at > was) continue;
        uint32_t t = 0;
        while (track_in(&done, t)) t++;
        for (uint32_t b = track_next(&r->hears[t], 0); b < DAW_MAX_TRACKS; b = track_next(&r->hears[t], b + 1))
            if (!track_in(&done, b)) track_drop(&r->hears[t], b);
        daw_log("warn", "midi.routes", (int32_t)t, "tracks hear each other in a circle: this one no longer does");
    }
}

int32_t daw_midi_set_routes(const DawMidiRoute *all, size_t count) {
    if (count > DAW_MAX_TRACKS) count = DAW_MAX_TRACKS;
    Routes *fresh = calloc(1, sizeof *fresh);
    if (!fresh) {
        daw_log("error", "midi.routes", DAW_ERR_NO_MEMORY, "tracks hear each other as before");
        return DAW_ERR_NO_MEMORY;
    }
    bool any = false;
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        DawMidiRoute r = t < count ? all[t] : (DawMidiRoute){DAW_LIVE, DAW_LIVE, 0};
        if (r.hears < DAW_MAX_TRACKS && r.hears != t) track_add(&fresh->hears[t], r.hears), any = true;
        fresh->into[t] = r.into != t ? r.into : DAW_LIVE;
        if (fresh->into[t] < DAW_MAX_TRACKS) track_add(&fresh->hears[r.into], t), any = true;
        if (atomic_exchange(&tracks[t].deaf, r.deaf != 0) != (r.deaf != 0) && r.deaf) atomic_store(&tracks[t].drop_live, true);
    }
    put_in_order(fresh);
    Routes *old = atomic_load(&routes);
    if (any ? old && memcmp(old->hears, fresh->hears, sizeof *fresh - offsetof(Routes, hears)) == 0 : !old) {
        free(fresh);
        return 0;
    }
    if (!any) free(fresh);
    old = atomic_exchange(&routes, any ? fresh : NULL);
    if (!old) return 0;
    old->retired_at = engine_epoch();
    old->next_retired = retired_routes;
    retired_routes = old;
    return 0;
}

TrackSet midi_heard_by(uint32_t track) {
    const Routes *r = atomic_load(&routes);
    TrackSet all = {0};
    track_add(&all, track);
    for (uint32_t i = 0; r && i < DAW_MAX_TRACKS; i++)
        if (track_meets(&r->hears[r->order[i]], &all)) track_add(&all, r->order[i]);
    track_drop(&all, track);
    return all;
}

void daw_midi_set_lateness(uint32_t track, uint32_t frames) {
    MidiTrack *t = track_at("midi.lateness", track);
    if (!t || atomic_exchange(&t->lateness, frames) == frames) return;
    if (atomic_load(&t->instrument) == DAW_HARDWARE_INSTRUMENT) plan_update();
}

void daw_midi_set_synth(uint32_t track, const void *params) {
    MidiTrack *t = track_at("midi.synth", track);
    if (!t) return;
    uint32_t words[MAX_SYNTH_WORDS];
    memcpy(words, params, synth_words * 4);
    for (uint32_t i = 0; i < synth_words; i++) atomic_store_explicit(&t->params[i], words[i], memory_order_relaxed);
}

int32_t daw_midi_set_own_sound(uint32_t track, const DawOwnSound *own, int32_t source) {
    MidiTrack *t = track_at("midi.own_sound", track);
    if (!t) return DAW_ERR_LIMIT;
    if (source < 0) {
        put_sound(t, NULL);
        return 0;
    }
    uint64_t frames;
    uint32_t channels;
    const float *samples = clips_whole(source, &frames, &channels);
    if (!samples) {
        put_sound(t, NULL);
        return DAW_ERR_LIMIT;
    }
    OwnSound *fresh = malloc(sizeof *fresh);
    if (!fresh) {
        daw_log("error", "midi.own_sound", DAW_ERR_NO_MEMORY, "no room for a sampler: the track keeps what it had");
        return DAW_ERR_NO_MEMORY;
    }
    *fresh = (OwnSound){.how = *own, .samples = samples, .count = frames * channels};
    fresh->how.channels = channels;
    put_sound(t, fresh);
    return 0;
}

// Those a track has already if they are of the same parts, so that turning a pad's level copies nothing.
static PadSounds *pad_sounds(const MidiTrack *t, const DawPadPart parts[PADS]) {
    const OwnSound *now = atomic_load(&t->own);
    if (now && now->pads && memcmp(now->pads->parts, parts, sizeof now->pads->parts) == 0) return now->pads;
    size_t frames = 0;
    for (int i = 0; i < PADS; i++) frames += parts[i].source < 0 ? 0 : parts[i].frames;
    PadSounds *all = calloc(1, sizeof *all + frames * 2 * sizeof(float));
    if (!all) return NULL;
    memcpy(all->parts, parts, sizeof all->parts);
    uint32_t at = 0;
    for (int i = 0; i < PADS; i++) {
        all->from[i] = all->to[i] = at;
        if (parts[i].source < 0 || !clips_copy(parts[i].source, parts[i].from, parts[i].frames, all->samples + 2 * at)) continue;
        all->to[i] = at += parts[i].frames;
    }
    all->count = 2 * (size_t)at;
    return all;
}

int32_t daw_midi_set_pads(uint32_t track, const DawOwnSound *own, const DawPadPart *parts, size_t count) {
    MidiTrack *t = track_at("midi.pads", track);
    if (!t || count != PADS) return DAW_ERR_LIMIT;
    DawPadPart fit[PADS];
    memset(fit, 0, sizeof fit);
    for (int i = 0; i < PADS; i++) {
        fit[i].source = parts[i].frames && parts[i].frames <= MOST_PAD ? parts[i].source : -1;
        if (fit[i].source >= 0) fit[i].frames = parts[i].frames, fit[i].from = parts[i].from;
    }
    OwnSound *fresh = malloc(sizeof *fresh);
    PadSounds *sounds = fresh ? pad_sounds(t, fit) : NULL;
    // The line is there before anything is sent through it. Without one the sends are early.
    if (own->sends) line_prepare(&send_lines[track]);
    if (!sounds) {
        free(fresh);
        daw_log("error", "midi.pads", DAW_ERR_NO_MEMORY, "no room for pads: the track keeps what it had");
        return DAW_ERR_NO_MEMORY;
    }
    sounds->users++;
    *fresh = (OwnSound){.how = *own, .samples = sounds->samples, .count = sounds->count, .pads = sounds};
    fresh->how.channels = 2;
    for (int i = 0; i < PADS; i++) fresh->how.pads[i].from = sounds->from[i], fresh->how.pads[i].to = sounds->to[i];
    put_sound(t, fresh);
    return 0;
}

void daw_midi_set_note_fx(uint32_t track, const void *params, uint32_t scale) {
    MidiTrack *t = track_at("midi.note_fx", track);
    if (!t) return;
    uint32_t words[MAX_FX_WORDS];
    memcpy(words, params, fx_words * 4);
    for (uint32_t i = 0; i < fx_words; i++) atomic_store_explicit(&t->fx_params[i], words[i], memory_order_relaxed);
    atomic_store_explicit(&t->fx_scale, scale, memory_order_relaxed);
}

static uint64_t fill_reach(const DawNote *notes, uint64_t *reach, uint64_t lo, uint64_t hi) {
    if (lo >= hi) return 0;
    uint64_t mid = lo + (hi - lo) / 2, before = fill_reach(notes, reach, lo, mid), after = fill_reach(notes, reach, mid + 1, hi);
    reach[mid] = notes[mid].end;
    if (before > reach[mid]) reach[mid] = before;
    if (after > reach[mid]) reach[mid] = after;
    return reach[mid];
}

// Groups controllers by which they are, each group in order.
static uint32_t fill_lanes(const DawControl *controls, uint32_t count, Lane *lanes, uint32_t *order) {
    static uint32_t place[CHANNELS << 8]; // UI thread only
    uint32_t used = 0;
    memset(place, 0, sizeof place);
    for (int pass = 0; pass < 2; pass++) {
        for (uint32_t i = 0; i < count; i++) {
            uint16_t value;
            uint32_t control = control_of(controls[i].status, controls[i].a, controls[i].b, &value), key = (controls[i].status & 15u) << 8 | control;
            if (control == CONTROLS) continue;
            if (pass == 0 && place[key] == 0) {
                lanes[used] = (Lane){.key = (uint16_t)key};
                place[key] = ++used;
            }
            Lane *lane = &lanes[place[key] - 1];
            if (pass == 1) order[lane->first + lane->count] = i;
            lane->count++;
        }
        for (uint32_t k = 0, first = 0; pass == 0 && k < used; k++) {
            lanes[k].first = first;
            first += lanes[k].count;
            lanes[k].count = 0;
        }
    }
    return used;
}

int32_t daw_midi_set_notes(uint32_t track, const DawNote *notes, size_t count, const DawControl *controls, size_t control_count) {
    static uint64_t serial;
    MidiTrack *t = track_at("midi.notes", track);
    if (!t) return DAW_ERR_LIMIT;
    Notes *fresh = NULL;
    if (control_count > UINT32_MAX / 2) {
        daw_log("error", "midi.notes", DAW_ERR_LIMIT, "too many controller events: the track keeps its previous ones");
        return DAW_ERR_LIMIT;
    }
    if (count || control_count) {
        size_t lanes = control_count < CHANNELS * CONTROLS ? control_count : CHANNELS * CONTROLS;
        // The widest first, so that everything is aligned.
        fresh = malloc(sizeof *fresh + count * (sizeof *notes + sizeof(uint64_t)) + control_count * (sizeof *controls + sizeof(uint32_t)) + lanes * sizeof(Lane));
        if (!fresh) {
            daw_log("error", "midi.notes", DAW_ERR_NO_MEMORY, "no room for a track's notes: it keeps its previous ones");
            return DAW_ERR_NO_MEMORY;
        }
        DawNote *n = (DawNote *)(fresh + 1);
        uint64_t *reach = (uint64_t *)(n + count);
        DawControl *c = (DawControl *)(reach + count);
        Lane *lane = (Lane *)(c + control_count);
        uint32_t *order = (uint32_t *)(lane + lanes);
        if (count) memcpy(n, notes, count * sizeof *n);
        if (control_count) memcpy(c, controls, control_count * sizeof *c);
        fill_reach(n, reach, 0, count);
        uint32_t used = fill_lanes(c, (uint32_t)control_count, lane, order);
        *fresh = (Notes){.serial = ++serial, .count = count, .control_count = control_count, .lane_count = used, .notes = n, .reach = reach, .controls = c, .lanes = lane, .order = order};
    }
    retire(atomic_exchange(&t->notes, fresh));
    return 0;
}

void daw_midi_set_live(uint32_t track) { atomic_store(&live_track, track); }

void midi_begin_take(void) {
    atomic_store(&take_tail, atomic_load(&take_head));
    atomic_store(&take_on, true);
}

void midi_end_take(void) { atomic_store(&take_on, false); }
bool midi_take_open(void) { return atomic_load(&take_on); }

uint64_t daw_midi_take_events(DawTakeEvent *out, size_t cap) {
    uint32_t tail = GET(take_tail), head = atomic_load_explicit(&take_head, memory_order_acquire);
    uint64_t n = 0;
    for (; tail != head && n < cap; tail++) out[n++] = take_events[tail % TAKE_RING];
    atomic_store_explicit(&take_tail, tail, memory_order_release);
    return n;
}
