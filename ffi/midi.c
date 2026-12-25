// MIDI on the audio thread: plays each track's notes, takes live events from CoreMIDI and the UI,
// and feeds the track's instrument, either the Blood synth or a hosted Audio Unit.
//
// A track's notes are an immutable list behind one atomic pointer. A sounding note remembers its own
// end, so replacing the list, seeking or looping never leaves one hanging. If live input ever
// outruns its queue, the keys that are down are let go, since the end of one may have been lost.
#include "internal.h"
#include <CoreAudio/HostTime.h>
#include <stdlib.h>
#include <string.h>

#define MAX_SYNTH_WORDS 64
#define MAX_EVENTS 768 // per track and chunk
#define SPARE_EVENTS 400 // kept free of new notes, so there is always room to end the sounding ones
#define RING 1024      // a power of two
#define CC_PEDAL 64
#define CC_SOUND_OFF 120

typedef struct Notes {
    struct Notes *next_retired;
    uint64_t retired_at, count;
    DawNote notes[]; // by start
} Notes;

typedef struct {
    _Atomic uint32_t instrument;
    _Atomic(Notes *) notes;
    _Atomic(void *) synth; // published once, freed at shutdown
    _Atomic uint32_t params[MAX_SYNTH_WORDS];
    _Atomic uint32_t faults, dropped;
    bool fault_logged; // UI thread only
    // Audio thread only.
    uint64_t next, ends[128];
    bool rolling, sounding[128], held[128], pedal, release_live;
    uint32_t seen_instrument;
} MidiTrack;

typedef struct {
    uint64_t host_time;
    uint32_t track; // DAW_LIVE for whichever track live input goes to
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
static Ring from_ui, from_devices;
static _Atomic uint32_t live_track = DAW_LIVE;
static _Atomic uint32_t lost_live;
static _Atomic bool let_go; // of every live key: a queue was full
static uint32_t synth_words;
static uint64_t synth_bytes;
static Notes *retired;

// The take: note events the audio thread stamped, for the UI thread to collect.
static _Atomic uint32_t take_head, take_tail;
static DawTakeEvent take_events[RING];

// Audio thread only: this block's live events, and where the current chunk lies in the block.
static struct { uint32_t offset, track; uint8_t status, a, b; } block[RING];
static uint32_t block_count, chunk_from, seen_live = DAW_LIVE;
static uint64_t last_block_at;

#define GET(x) atomic_load_explicit(&(x), memory_order_relaxed)

static bool is_note(uint8_t status) { return (status & 0xf0) == 0x80 || (status & 0xf0) == 0x90; }

static bool ring_push(Ring *ring, LiveEvent e) {
    uint32_t head = GET(ring->head);
    if (head - atomic_load_explicit(&ring->tail, memory_order_acquire) == RING) {
        atomic_fetch_add(&lost_live, 1);
        if (is_note(e.status)) atomic_store(&let_go, true);
        return false;
    }
    ring->items[head % RING] = e;
    atomic_store_explicit(&ring->head, head + 1, memory_order_release);
    return true;
}

void midi_device_event(uint64_t host_time, uint8_t status, uint8_t a, uint8_t b) {
    ring_push(&from_devices, (LiveEvent){host_time, DAW_LIVE, status, a, b});
}

void daw_midi_send(uint32_t track, uint32_t status, uint32_t a, uint32_t b) {
    ring_push(&from_ui, (LiveEvent){AudioGetCurrentHostTime(), track, (uint8_t)status, a & 127, b & 127});
}

static int64_t frames_between(uint64_t from, uint64_t to) {
    bool back = to < from;
    int64_t frames = (int64_t)(AudioConvertHostTimeToNanos(back ? from - to : to - from) * (DAW_SAMPLE_RATE / 1000) / 1000000);
    return back ? -frames : frames;
}

// Stamps a note with the timeline frame the player was hearing when they played it.
static void add_to_take(const LiveEvent *e, uint64_t pos, uint64_t output_time) {
    int64_t frame = (int64_t)pos + frames_between(output_time, e->host_time) - (int64_t)plan_now()->total;
    int64_t first = (int64_t)engine_roll_frame();
    uint32_t head = GET(take_head);
    if (head - atomic_load_explicit(&take_tail, memory_order_acquire) == RING) {
        atomic_fetch_add(&lost_live, 1);
        return;
    }
    take_events[head % RING] = (DawTakeEvent){(uint64_t)(frame < first ? first : frame), e->status, e->a, e->b, 0};
    atomic_store_explicit(&take_head, head + 1, memory_order_release);
}

static void drain(Ring *ring, uint64_t pos, uint32_t frames, uint64_t output_time, bool taking) {
    uint32_t tail = GET(ring->tail), head = atomic_load_explicit(&ring->head, memory_order_acquire);
    for (; tail != head && block_count < RING; tail++) {
        LiveEvent e = ring->items[tail % RING];
        bool live = e.track == DAW_LIVE;
        // Played one block late, at its place in that block: a constant delay instead of jitter.
        int64_t offset = frames_between(last_block_at, e.host_time);
        if (offset < 0) offset = 0;
        if (offset >= frames) offset = frames - 1;
        if (live) e.track = seen_live;
        if (e.track >= DAW_MAX_TRACKS) continue;
        if (live && taking && is_note(e.status)) add_to_take(&e, pos, output_time);
        block[block_count].offset = (uint32_t)offset;
        block[block_count].track = e.track;
        block[block_count].status = e.status;
        block[block_count].a = e.a;
        block[block_count].b = e.b;
        block_count++;
    }
    atomic_store_explicit(&ring->tail, tail, memory_order_release);
}

void midi_begin_block(uint64_t pos, uint32_t frames, uint64_t output_time) {
    uint32_t target = atomic_load(&live_track);
    if (target != seen_live) {
        if (seen_live < DAW_MAX_TRACKS) tracks[seen_live].release_live = true;
        seen_live = target;
    }
    if (atomic_exchange(&let_go, false))
        for (int t = 0; t < DAW_MAX_TRACKS; t++) tracks[t].release_live = true;
    block_count = 0;
    if (frames == 0) return;
    bool taking = engine_recording() && !input_take_open();
    drain(&from_ui, pos, frames, output_time, taking);
    drain(&from_devices, pos, frames, output_time, taking);
    last_block_at = AudioGetCurrentHostTime();
}

void midi_begin_chunk(uint32_t from) { chunk_from = from; }

void midi_begin_offline(void) { block_count = chunk_from = 0; }

void midi_reset(void) {
    for (int i = 0; i < DAW_MAX_TRACKS; i++) {
        MidiTrack *t = &tracks[i];
        void *synth = atomic_load(&t->synth);
        if (synth) memset(synth, 0, synth_bytes);
        t->next = 0;
        t->rolling = t->pedal = t->release_live = false;
        memset(t->sounding, 0, sizeof t->sounding);
        memset(t->held, 0, sizeof t->held);
        t->seen_instrument = DAW_NO_INSTRUMENT;
    }
    // Keys pressed meanwhile are not played late.
    atomic_store(&from_ui.tail, atomic_load(&from_ui.head));
    atomic_store(&from_devices.tail, atomic_load(&from_devices.head));
}

static void add(Batch *out, uint32_t offset, uint8_t status, uint32_t a, uint32_t b) {
    if (out->count < MAX_EVENTS) out->events[out->count++] = (DawMidi){offset, status, (uint8_t)a, (uint8_t)b, 0};
    else atomic_fetch_add_explicit(&lost_live, 1, memory_order_relaxed);
}

static void end_note(MidiTrack *t, Batch *out, uint32_t pitch, uint32_t offset) {
    t->sounding[pitch] = false;
    add(out, offset, 0x80, pitch, 0);
}

static void end_all(MidiTrack *t, Batch *out) {
    for (uint32_t p = 0; p < 128; p++)
        if (t->sounding[p]) end_note(t, out, p, 0);
}

static void start_note(MidiTrack *t, Batch *out, const DawNote *note, uint32_t offset) {
    uint32_t p = note->pitch & 127;
    if (out->count > MAX_EVENTS - SPARE_EVENTS) {
        atomic_fetch_add_explicit(&t->dropped, 1, memory_order_relaxed);
        return;
    }
    add(out, offset, 0x90, p, note->velocity);
    t->sounding[p] = true;
    t->ends[p] = note->end;
}

static void play_notes(MidiTrack *t, Batch *out, uint64_t pos, uint32_t n) {
    const Notes *list = atomic_load_explicit(&t->notes, memory_order_acquire);
    uint64_t count = list ? list->count : 0;
    if (!t->rolling || t->next != pos) {
        end_all(t, out);
        // Notes already under way here, so a long chord is heard from wherever playback starts.
        for (uint64_t i = 0; i < count && list->notes[i].start < pos; i++) {
            const DawNote *note = &list->notes[i];
            if (note->end <= pos) continue;
            if (t->sounding[note->pitch & 127]) end_note(t, out, note->pitch & 127, 0);
            start_note(t, out, note, 0);
        }
    }
    uint64_t lo = 0, hi = count;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (list->notes[mid].start < pos) lo = mid + 1;
        else hi = mid;
    }
    for (; lo < count && list->notes[lo].start < pos + n; lo++) {
        const DawNote *note = &list->notes[lo];
        uint32_t p = note->pitch & 127, at = (uint32_t)(note->start - pos);
        if (t->sounding[p]) {
            uint32_t end = t->ends[p] <= pos ? 0 : (uint32_t)(t->ends[p] - pos);
            end_note(t, out, p, end < at ? end : at);
        }
        start_note(t, out, note, at);
    }
    for (uint32_t p = 0; p < 128; p++)
        if (t->sounding[p] && t->ends[p] < pos + n) end_note(t, out, p, t->ends[p] <= pos ? 0 : (uint32_t)(t->ends[p] - pos));
}

static void play_live(MidiTrack *t, uint32_t track, Batch *out, uint32_t n) {
    if (t->release_live) {
        t->release_live = false;
        for (uint32_t p = 0; p < 128; p++) {
            if (t->held[p]) add(out, 0, 0x80, p, 0);
            t->held[p] = false;
        }
        if (t->pedal) add(out, 0, 0xb0, CC_PEDAL, 0);
        t->pedal = false;
    }
    for (uint32_t i = 0; i < block_count; i++) {
        if (block[i].track != track || block[i].offset < chunk_from || block[i].offset >= chunk_from + n) continue;
        uint8_t status = block[i].status, a = block[i].a, b = block[i].b;
        bool on = (status & 0xf0) == 0x90 && b > 0;
        if (out->count == MAX_EVENTS && is_note(status)) {
            atomic_fetch_add_explicit(&lost_live, 1, memory_order_relaxed);
            t->release_live = t->release_live || !on; // its end comes with the next chunk instead
            continue;
        }
        if (is_note(status)) t->held[a & 127] = on;
        if ((status & 0xf0) == 0xb0 && a == CC_PEDAL) t->pedal = b >= 64;
        add(out, block[i].offset - chunk_from, status, a, b);
    }
}

// Stable, so an end stays ahead of the start that caused it.
static void by_offset(Batch *out) {
    for (uint32_t i = 1; i < out->count; i++) {
        DawMidi e = out->events[i];
        uint32_t k = i;
        for (; k > 0 && out->events[k - 1].offset > e.offset; k--) out->events[k] = out->events[k - 1];
        out->events[k] = e;
    }
}

// Plays the batch, which must be sorted, in stretches short enough for the synth's automation.
static void play_synth(MidiTrack *t, void *synth, const PluginTime *now, Batch *batch, float *l, float *r, uint32_t n) {
    uint32_t params[MAX_SYNTH_WORDS];
    for (uint32_t i = 0; i < synth_words; i++) params[i] = GET(t->params[i]);
    const Autos *a = now->autos && now->autos->kinds & 1u << DAW_AUTO_SYNTH ? now->autos : NULL;
    uint32_t next = 0;
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, now->rolling, from, n);
        for (uint32_t i = 0; a && i < a->count; i++) {
            const DawLane *lane = &a->lanes[i];
            if (lane->kind != DAW_AUTO_SYNTH || lane->param >= synth_words) continue;
            float value = daw_auto_value(DAW_AUTO_SYNTH, lane->param, lane_height(a, lane, now->rolling ? now->pos + to : now->pos, now->rolling));
            memcpy(&params[lane->param], &value, sizeof value);
        }
        uint32_t first = next;
        for (; next < batch->count && (batch->events[next].offset < to || to == n); next++) batch->events[next].offset -= from;
        double beat = now->rolling ? (double)(now->pos + from) * now->tempo / 60 / DAW_SAMPLE_RATE : -1;
        if (!daw_synth_render(synth, params, now->tempo, beat, batch->events + first, next - first, l + from, to - from, r + from, to - from))
            atomic_fetch_add_explicit(&t->faults, 1, memory_order_relaxed);
    }
}

void midi_render(uint32_t track, const PluginTime *now, float *l, float *r, uint32_t n) {
    MidiTrack *t = &tracks[track];
    uint32_t instrument = atomic_load(&t->instrument);
    if (instrument == DAW_NO_INSTRUMENT && t->seen_instrument == DAW_NO_INSTRUMENT) return;
    void *synth = atomic_load_explicit(&t->synth, memory_order_acquire);
    Batch out;
    out.count = 0;
    if (instrument != t->seen_instrument) {
        // The old instrument never hears the ends of its notes, so the new one starts from silence.
        t->seen_instrument = instrument;
        t->rolling = false;
        memset(t->sounding, 0, sizeof t->sounding);
        memset(t->held, 0, sizeof t->held);
        add(&out, 0, 0xb0, CC_SOUND_OFF, 0);
        if (t->pedal) add(&out, 0, 0xb0, CC_PEDAL, 0);
        t->pedal = false;
        // Not just let go: what it played when it was last heard must not fade out now.
        if (synth) memset(synth, 0, synth_bytes);
        if (instrument == DAW_NO_INSTRUMENT) return;
    }
    if (now->rolling) play_notes(t, &out, now->pos, n);
    else if (t->rolling) end_all(t, &out);
    t->rolling = now->rolling;
    t->next = now->pos + n;
    play_live(t, track, &out, n);
    by_offset(&out);
    if (instrument == DAW_PLUGIN_INSTRUMENT) {
        plugins_play(track, now, out.events, out.count, l, r, n);
    } else if (synth) {
        play_synth(t, synth, now, &out, l, r, n);
    }
}

int32_t midi_init(uint64_t state_bytes, uint64_t params_bytes) {
    if (params_bytes > sizeof tracks[0].params || params_bytes % 4 != 0) {
        daw_log("error", "midi.init", DAW_ERR_LIMIT, "synth settings do not fit MAX_SYNTH_WORDS");
        return DAW_ERR_LIMIT;
    }
    synth_words = (uint32_t)(params_bytes / 4);
    synth_bytes = state_bytes;
    return 0;
}

static void retire(Notes *old) {
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired;
    retired = old;
}

void midi_poll(void) {
    uint64_t epoch = engine_epoch();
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
        uint32_t dropped = atomic_exchange(&t->dropped, 0);
        if (dropped) daw_log("warn", "midi.play", (int32_t)dropped, "too many notes at once: this many were not played");
    }
    uint32_t lost = atomic_exchange(&lost_live, 0);
    if (lost) diag_add(DIAG_MIDI, lost);
    if (lost) daw_log("warn", "midi.live", (int32_t)lost, "events arrived faster than they could be handled: this many were lost");
}

// Only for shutdown, once nothing renders any more.
void midi_free(void) {
    for (int i = 0; i < DAW_MAX_TRACKS; i++) {
        atomic_store(&tracks[i].instrument, DAW_NO_INSTRUMENT);
        free(atomic_exchange(&tracks[i].notes, NULL));
        free(atomic_exchange(&tracks[i].synth, NULL));
    }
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
    atomic_store(&t->instrument, instrument);
    return 0;
}

void daw_midi_set_synth(uint32_t track, const void *params) {
    MidiTrack *t = track_at("midi.synth", track);
    if (!t) return;
    uint32_t words[MAX_SYNTH_WORDS];
    memcpy(words, params, synth_words * 4);
    for (uint32_t i = 0; i < synth_words; i++) atomic_store_explicit(&t->params[i], words[i], memory_order_relaxed);
}

int32_t daw_midi_set_notes(uint32_t track, const DawNote *notes, size_t count) {
    MidiTrack *t = track_at("midi.notes", track);
    if (!t) return DAW_ERR_LIMIT;
    Notes *fresh = NULL;
    if (count) {
        fresh = malloc(sizeof *fresh + count * sizeof *notes);
        if (!fresh) {
            daw_log("error", "midi.notes", DAW_ERR_NO_MEMORY, "no room for a track's notes: it keeps its previous ones");
            return DAW_ERR_NO_MEMORY;
        }
        fresh->count = count;
        memcpy(fresh->notes, notes, count * sizeof *notes);
    }
    retire(atomic_exchange(&t->notes, fresh));
    return 0;
}

void daw_midi_set_live(uint32_t track) { atomic_store(&live_track, track); }

int32_t daw_midi_record_start(void) {
    if (engine_recording()) {
        daw_log("warn", "midi.record", DAW_ERR_BUSY, "already recording");
        return DAW_ERR_BUSY;
    }
    atomic_store(&take_tail, atomic_load(&take_head));
    engine_begin_take(false); // notes are recorded in one pass, whatever the loop
    daw_log("info", "midi.record", 0, "rolling");
    return 0;
}

void daw_midi_record_stop(DawClip *out) {
    engine_wait_quiescent(); // the last keys pressed may still be on their way to the audio thread
    *out = (DawClip){.start = engine_roll_frame(), .frames = engine_take_length(), .id = -1};
    engine_end_take();
    engine_wait_quiescent();
    daw_log("info", "midi.record", 0, "take ended");
}

uint64_t daw_midi_take_events(DawTakeEvent *out, size_t cap) {
    uint32_t tail = GET(take_tail), head = atomic_load_explicit(&take_head, memory_order_acquire);
    uint64_t n = 0;
    for (; tail != head && n < cap; tail++) out[n++] = take_events[tail % RING];
    atomic_store_explicit(&take_tail, tail, memory_order_release);
    return n;
}
