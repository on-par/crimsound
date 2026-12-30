// The tempo map and the time signatures as the engine has them: immutable lists behind an atomic pointer, replaced as a whole by the UI and
// freed once the renderer has let go of it. Reading it is real-time safe.
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

typedef struct TempoMap {
    uint64_t retired_at;
    struct TempoMap *next_retired;
    size_t count, signature_count;
    DawSignature *signatures; // behind the marks, in the same memory
    DawTempo marks[];
} TempoMap;

static _Atomic(TempoMap *) live;
static TempoMap *retired; // main thread
static const DawTempo plain = {0, 0, 120, 120};
static const DawSignature common = {0, 4, 4};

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

// By how many beats per minute the tempo of mark `k` changes from one frame to the next.
static double slope_of(const DawTempo *marks, size_t count, size_t k) {
    const DawTempo *m = &marks[k];
    return k + 1 < count && m[1].frame > m->frame ? (m->to - m->bpm) / (double)(m[1].frame - m->frame) : 0;
}

// The tempo `at` frames after a mark, and how many beats there are until then: at the mean of both tempos.
static double glide(const DawTempo *m, double slope, double at, double *beats) {
    double bpm = m->bpm + slope * at;
    *beats = at / engine_rate() * (m->bpm + bpm) / 120;
    return bpm;
}

// The other way round: the frames that `beats` last from a mark on. Before it, its own tempo counts.
static double glide_frames(const DawTempo *m, double slope, double beats) {
    double square = beats > 0 ? m->bpm * m->bpm + 120 * engine_rate() * slope * beats : m->bpm * m->bpm;
    return beats * engine_rate() * 120 / (m->bpm + sqrt(fmax(square, 0)));
}

double tempo_at(uint64_t frame, double *beat) {
    size_t count, k;
    const DawTempo *marks = marks_now(&count);
    k = place_of(marks, count, frame);
    double beats, bpm = glide(&marks[k], slope_of(marks, count, k), (double)(frame - marks[k].frame), &beats);
    if (beat) *beat = marks[k].beat + beats;
    return bpm;
}

uint64_t tempo_frame(double beat) {
    size_t count, k = 0;
    const DawTempo *marks = marks_now(&count);
    while (k + 1 < count && marks[k + 1].beat <= beat) k++;
    double frames = glide_frames(&marks[k], slope_of(marks, count, k), beat - marks[k].beat);
    return marks[k].frame + (uint64_t)llround(fmax(frames, 0));
}

static const DawSignature *signatures_now(size_t *count) {
    const TempoMap *map = atomic_load_explicit(&live, memory_order_acquire);
    *count = map ? map->signature_count : 1;
    return map ? map->signatures : &common;
}

DawSignature signature_at(double beat) {
    size_t count, k = 0;
    const DawSignature *all = signatures_now(&count);
    while (k + 1 < count && all[k + 1].beat <= beat) k++;
    DawSignature s = all[k];
    double bar = s.beats * 4.0 / s.unit;
    s.beat += floor((beat - s.beat) / bar) * bar;
    return s;
}

// A click is a pure function of the playhead, so seeking and looping need no extra state.
void engine_add_click(uint64_t pos, float gain, float *l, float *r, uint32_t frames) {
    size_t count;
    const DawTempo *marks = marks_now(&count);
    size_t k = place_of(marks, count, pos), signature_count, j = 0;
    const DawSignature *signatures = signatures_now(&signature_count);
    double slope = slope_of(marks, count, k);
    for (uint32_t i = 0; i < frames; i++) {
        while (k + 1 < count && marks[k + 1].frame <= pos + i) slope = slope_of(marks, count, ++k);
        double at = (double)(pos + i - marks[k].frame), now;
        glide(&marks[k], slope, at, &now);
        now += marks[k].beat;
        while (j + 1 < signature_count && signatures[j + 1].beat <= now) j++;
        // Beats of this signature since it began, and the last of them as a place in quarter notes.
        const DawSignature *s = &signatures[j];
        double nth = floor((now - s->beat) * s->unit / 4), beat = s->beat + nth * 4 / s->unit;
        float t = (float)((at - glide_frames(&marks[k], slope, beat - marks[k].beat)) / engine_rate());
        if (t > 0.04f) continue;
        float hz = fmod(nth, s->beats) == 0.0 ? 1760.0f : 1175.0f;
        float v = gain * 0.35f * sinf(2.0f * (float)M_PI * hz * t) * expf(-t * 110.0f);
        l[i] += v;
        r[i] += v;
    }
}

int32_t daw_audio_set_tempos(const DawTempo *tempos, size_t count, const DawSignature *signatures, size_t signature_count) {
    bool ordered = count > 0 && tempos[0].frame == 0;
    for (size_t i = 0; i < count; i++) ordered = ordered && tempos[i].bpm >= 20 && tempos[i].bpm <= 400 && tempos[i].to >= 20 && tempos[i].to <= 400 && (i == 0 || tempos[i].frame >= tempos[i - 1].frame);
    ordered = ordered && signature_count > 0 && signatures[0].beat == 0;
    for (size_t i = 0; i < signature_count; i++) ordered = ordered && signatures[i].beats > 0 && signatures[i].unit > 0 && (i == 0 || signatures[i].beat > signatures[i - 1].beat);
    if (!ordered) {
        daw_log("warn", "tempo.set", DAW_ERR_LIMIT, "the changes of tempo or signature are out of order or range: the previous ones stay");
        return DAW_ERR_LIMIT;
    }
    TempoMap *fresh = malloc(sizeof *fresh + count * sizeof *tempos + signature_count * sizeof *signatures);
    if (!fresh) {
        daw_log("error", "tempo.set", DAW_ERR_NO_MEMORY, "no room for the tempo changes: the previous ones stay");
        return DAW_ERR_NO_MEMORY;
    }
    *fresh = (TempoMap){.count = count, .signature_count = signature_count, .signatures = (DawSignature *)(fresh->marks + count)};
    memcpy(fresh->marks, tempos, count * sizeof *tempos);
    memcpy(fresh->signatures, signatures, signature_count * sizeof *signatures);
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
