// Automation on the audio thread. A track's lanes and their points are one immutable list behind an
// atomic pointer, replaced as a whole by the UI and freed once the renderer has let go of it.
#include "internal.h"
#include <stdlib.h>
#include <string.h>

static _Atomic(Autos *) live[DAW_MAX_TRACKS];
static Autos *retired;
static uint64_t serial; // main thread

uint64_t autos_serial(void) { return serial; }

const Autos *autos_of(uint32_t track) { return atomic_load_explicit(&live[track], memory_order_acquire); }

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

int32_t daw_audio_set_autos(uint32_t track, const DawLane *lanes, size_t lane_count, const DawPoint *points, size_t point_count) {
    if (track >= DAW_MAX_TRACKS || lane_count > MAX_LANES) {
        daw_log("warn", "auto.set", DAW_ERR_LIMIT, "no such track, or too many lanes: it keeps its previous automation");
        return DAW_ERR_LIMIT;
    }
    Autos *fresh = NULL;
    if (lane_count) {
        fresh = calloc(1, sizeof *fresh + point_count * sizeof *points);
        if (!fresh) {
            daw_log("error", "auto.set", DAW_ERR_NO_MEMORY, "no room for a track's automation: it keeps its previous one");
            return DAW_ERR_NO_MEMORY;
        }
        fresh->serial = ++serial;
        memcpy(fresh->points, points, point_count * sizeof *points);
        for (size_t i = 0; i < lane_count; i++) {
            const DawLane *lane = &lanes[i];
            if (lane->count == 0 || lane->kind > DAW_AUTO_PLUGIN || lane->slot > DAW_INSTRUMENT_SLOT || (uint64_t)lane->first + lane->count > point_count) {
                daw_log("warn", "auto.set", (int32_t)i, "a lane without a usable target or points was left out");
                continue;
            }
            fresh->lanes[fresh->count++] = *lane;
            fresh->kinds |= 1u << lane->kind;
            if (lane->kind == DAW_AUTO_PLUGIN) fresh->slots |= 1u << lane->slot;
        }
    }
    Autos *old = atomic_exchange(&live[track], fresh);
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
    for (int t = 0; t < DAW_MAX_TRACKS; t++) free(atomic_exchange(&live[t], NULL));
    while (retired) {
        Autos *old = retired;
        retired = old->next_retired;
        free(old);
    }
}
