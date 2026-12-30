// Automation on the audio thread. A bus's lanes and their points are one immutable list behind an
// atomic pointer, replaced as a whole by the UI and freed once the renderer has let go of it.
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

static _Atomic(Autos *) live[DAW_BUSES];
static Autos *retired;
static uint64_t serial; // main thread

uint64_t autos_serial(void) { return serial; }

const Autos *autos_of(uint32_t bus) { return atomic_load_explicit(&live[bus], memory_order_acquire); }

uint32_t autos_step(const Autos *a, uint64_t pos, bool rolling, uint32_t from, uint32_t n) {
    if (!a || !rolling) return n;
    uint32_t end = n - from < AUTO_STEP ? n : from + AUTO_STEP;
    for (uint32_t i = 0; i < a->count; i++) {
        const DawPoint *p = a->points + a->lanes[i].first;
        uint64_t lo = 0, hi = a->lanes[i].count;
        while (lo < hi) { // the first point after `from`
            uint64_t mid = lo + (hi - lo) / 2;
            if (p[mid].at <= pos + from) lo = mid + 1;
            else hi = mid;
        }
        if (lo < a->lanes[i].count && p[lo].at < pos + end) end = (uint32_t)(p[lo].at - pos);
    }
    return end;
}

// Audio thread only: what each lane that goes out was last sent as, and when. It stays with the controller when the list is
// replaced, or a drag on one point would send all of them again and again.
#define SEND_FRAMES 240 // between two steps of one lane, at 48 kHz
#define UNTOLD 0xff
typedef struct {
    uint32_t port, control;
    uint64_t at;
    uint8_t value;
} Told;
static struct {
    uint64_t serial;
    uint32_t count;
    Told lanes[MAX_LANES];
} told[DAW_BUSES];
static uint64_t sent_frames; // rendered since the start, rolling or not
static bool sent_rolling;
static _Atomic bool tell;

void autos_tell(void) { atomic_store(&tell, true); }

static void keep_told(uint32_t bus, const Autos *a) {
    static Told now[MAX_LANES];
    for (uint32_t i = 0; i < a->count; i++) {
        now[i] = (Told){a->lanes[i].port, a->lanes[i].control, 0, UNTOLD};
        for (uint32_t k = 0; k < told[bus].count; k++)
            if (told[bus].lanes[k].port == now[i].port && told[bus].lanes[k].control == now[i].control) now[i] = told[bus].lanes[k];
    }
    memcpy(told[bus].lanes, now, a->count * sizeof *now);
    told[bus].count = a->count;
    told[bus].serial = a->serial;
}

void autos_send(const Clock *c, uint32_t n) {
    const bool again = atomic_exchange_explicit(&tell, false, memory_order_relaxed) || (c->rolling && !sent_rolling);
    const uint32_t apart = frames_at(SEND_FRAMES);
    sent_rolling = c->rolling;
    for (uint32_t bus = 0; bus < DAW_BUSES; bus++) {
        const Autos *a = autos_of(bus);
        if (!a || !a->sent) {
            told[bus].count = 0;
            continue;
        }
        if (told[bus].serial != a->serial || told[bus].count != a->count) keep_told(bus, a);
        for (uint32_t i = 0; again && i < a->count; i++) told[bus].lanes[i].value = UNTOLD;
        // With the notes of a track that plays hardware.
        const uint32_t late = bus < DAW_MAX_TRACKS && midi_lateness(bus) ? plan_now()->slots[bus][DAW_INSTRUMENT_SLOT] : 0;
        for (uint32_t from = 0; from < n; from = autos_step(a, c->pos, c->rolling, from, n))
            for (uint32_t i = 0; i < a->count; i++) {
                Told *t = &told[bus].lanes[i];
                if (!t->port) continue;
                const uint8_t value = (uint8_t)lrintf(lane_height(a, &a->lanes[i], c->rolling ? c->pos + from : c->pos, false) * 127);
                // One that has to wait is sent with a later step, as it is then.
                if (value == t->value || (t->value != UNTOLD && sent_frames + from < t->at + apart)) continue;
                t->value = value;
                t->at = sent_frames + from;
                midi_out_control(t->port, midi_heard_at(from, late), 0xb0 | (t->control >> 8 & 15), t->control & 127, value);
            }
    }
    sent_frames += n;
}

int32_t daw_audio_set_autos(uint32_t bus, const DawLane *lanes, size_t lane_count, const DawPoint *points, size_t point_count) {
    if (bus >= DAW_BUSES || lane_count > MAX_LANES) {
        daw_log("warn", "auto.set", DAW_ERR_LIMIT, "no such bus, or too many lanes: it keeps its previous automation");
        return DAW_ERR_LIMIT;
    }
    Autos *fresh = NULL;
    if (lane_count) {
        fresh = calloc(1, sizeof *fresh + point_count * sizeof *points);
        if (!fresh) {
            daw_log("error", "auto.set", DAW_ERR_NO_MEMORY, "no room for a bus's automation: it keeps its previous one");
            return DAW_ERR_NO_MEMORY;
        }
        fresh->serial = ++serial;
        memcpy(fresh->points, points, point_count * sizeof *points);
        for (size_t i = 0; i < lane_count; i++) {
            const DawLane *lane = &lanes[i];
            if (lane->count == 0 || lane->kind > DAW_AUTO_NOTHING || lane->slot > DAW_INSTRUMENT_SLOT || (uint64_t)lane->first + lane->count > point_count) {
                daw_log("warn", "auto.set", (int32_t)i, "a lane without a usable target or points was left out");
                continue;
            }
            fresh->lanes[fresh->count++] = *lane;
            fresh->kinds |= 1u << lane->kind;
            fresh->sent = fresh->sent || lane->port;
            if (lane->kind == DAW_AUTO_PLUGIN) fresh->slots |= 1u << lane->slot;
        }
    }
    Autos *old = atomic_exchange(&live[bus], fresh);
    if (old) {
        old->retired_at = engine_epoch();
        old->next_retired = retired;
        retired = old;
    }
    return 0;
}

void autos_poll(void) {
    uint64_t epoch = engine_epoch();
    for (Autos **at = &retired; *at;) {
        Autos *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
}

// Only for shutdown, once nothing renders any more.
void autos_free(void) {
    for (int b = 0; b < DAW_BUSES; b++) free(atomic_exchange(&live[b], NULL));
    while (retired) {
        Autos *old = retired;
        retired = old->next_retired;
        free(old);
    }
}
