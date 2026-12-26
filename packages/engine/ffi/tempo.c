// The tempo map as the engine has it: an immutable list behind an atomic pointer, replaced as a whole by the UI and
// freed once the renderer has let go of it. Reading it is real-time safe.
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct TempoMap {
    uint64_t retired_at;
    struct TempoMap *next_retired;
    size_t count;
    DawTempo marks[];
} TempoMap;

static _Atomic(TempoMap *) live;
static TempoMap *retired; // main thread
static const DawTempo plain = {0, 0, 120};

static const DawTempo *marks_now(size_t *count) {
    const TempoMap *map = atomic_load_explicit(&live, memory_order_acquire);
    *count = map ? map->count : 1;
    return map ? map->marks : &plain;
}

// The mark that counts at `frame`.
static size_t place_of(const DawTempo *marks, size_t count, uint64_t frame) {
    size_t lo = 0, hi = count;
    while (lo < hi) { // the first mark after `frame`
        size_t mid = lo + (hi - lo) / 2;
        if (marks[mid].frame <= frame) lo = mid + 1;
        else hi = mid;
    }
    return lo ? lo - 1 : 0;
}

double tempo_at(uint64_t frame, double *beat) {
    size_t count;
    const DawTempo *marks = marks_now(&count), *m = &marks[place_of(marks, count, frame)];
    if (beat) *beat = m->beat + (double)(frame - m->frame) / DAW_SAMPLE_RATE * m->bpm / 60;
    return m->bpm;
}

// A click is a pure function of the playhead, so seeking and looping need no extra state.
void engine_add_click(uint64_t pos, float gain, float *l, float *r, uint32_t frames) {
    size_t count;
    const DawTempo *marks = marks_now(&count);
    size_t k = place_of(marks, count, pos);
    for (uint32_t i = 0; i < frames; i++) {
        while (k + 1 < count && marks[k + 1].frame <= pos + i) k++;
        double per_beat = DAW_SAMPLE_RATE * 60.0 / marks[k].bpm;
        double at = (double)(pos + i - marks[k].frame);
        double beat = floor(marks[k].beat + at / per_beat);
        float t = (float)((at - (beat - marks[k].beat) * per_beat) / DAW_SAMPLE_RATE);
        if (t > 0.04f) continue;
        float hz = fmod(beat, 4.0) == 0.0 ? 1760.0f : 1175.0f;
        float v = gain * 0.35f * sinf(2.0f * (float)M_PI * hz * t) * expf(-t * 110.0f);
        l[i] += v;
        r[i] += v;
    }
}

int32_t daw_audio_set_tempos(const DawTempo *tempos, size_t count) {
    bool ordered = count > 0 && tempos[0].frame == 0;
    for (size_t i = 0; i < count; i++) ordered = ordered && tempos[i].bpm >= 20 && tempos[i].bpm <= 400 && (i == 0 || tempos[i].frame >= tempos[i - 1].frame);
    if (!ordered) {
        daw_log("warn", "tempo.set", DAW_ERR_LIMIT, "the tempo changes are out of order or range: the previous ones stay");
        return DAW_ERR_LIMIT;
    }
    TempoMap *fresh = malloc(sizeof *fresh + count * sizeof *tempos);
    if (!fresh) {
        daw_log("error", "tempo.set", DAW_ERR_NO_MEMORY, "no room for the tempo changes: the previous ones stay");
        return DAW_ERR_NO_MEMORY;
    }
    *fresh = (TempoMap){.count = count};
    memcpy(fresh->marks, tempos, count * sizeof *tempos);
    TempoMap *old = atomic_exchange(&live, fresh);
    if (old) {
        old->retired_at = engine_epoch();
        old->next_retired = retired;
        retired = old;
    }
    return 0;
}

void tempo_poll(void) {
    uint64_t epoch = engine_epoch();
    for (TempoMap **at = &retired; *at;) {
        TempoMap *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
}

void tempo_free(void) {
    free(atomic_exchange(&live, NULL));
    while (retired) {
        TempoMap *old = retired;
        retired = old->next_retired;
        free(old);
    }
}
