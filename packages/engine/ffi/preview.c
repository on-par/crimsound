// A sound from the browser, played to try it out: in with the mix, before the master's rack, and in no bounce. It is whole in
// memory, so nothing waits for a file, and it needs no transport. While the transport rolls it begins with the next bar.
#include "internal.h"
#include <math.h>
#include <stdlib.h>

#define PREVIEW_FADE (engine_rate() / 200) // frames, 5 ms, over which one that is stopped ends

typedef struct Preview {
    uint64_t retired_at;
    struct Preview *next_retired;
    float *stereo; // interleaved
    uint64_t frames;
    bool loops;
} Preview;

static _Atomic(Preview *) live;
static Preview *retired; // main thread
static _Atomic float level = 1;
static _Atomic uint32_t state;  // DAW_PREVIEW_*, by the audio thread
static _Atomic uint64_t place;  // the frame of it that comes next
static const Preview *_Atomic over; // one that has played to its end

// Audio thread only.
static struct {
    const Preview *now;
    uint64_t at;
    bool waits;
    float gain;
} voice;

// How many of the next `n` frames go by before a bar begins, `n` if none does.
static uint32_t frames_to_bar(uint64_t pos, uint32_t n) {
    double from, to;
    double per_beat = engine_rate() * 60 / tempo_at(pos, &from);
    tempo_at(pos + n, &to);
    const DawSignature bar = signature_at(from);
    // A bar's first frame is a whole number, so it may lie just behind the bar.
    if ((from - bar.beat) * per_beat < 1) return 0;
    const double next = bar.beat + bar.beats * 4.0 / bar.unit;
    if (next >= to) return n;
    const uint32_t wait = (uint32_t)((next - from) / (to - from) * n + 0.5);
    return wait < n ? wait : n;
}

static void add_voice(float *l, float *r, uint32_t from, uint32_t to, float fall) {
    const Preview *p = voice.now;
    const float want = atomic_load_explicit(&level, memory_order_relaxed);
    const float glide = share_at(0.004f);
    float out = 1;
    for (uint32_t i = from; i < to; i++) {
        if (voice.at >= p->frames) {
            if (!p->loops) return;
            voice.at = 0;
        }
        if (out <= 0) return;
        voice.gain += (want - voice.gain) * glide;
        l[i] += p->stereo[2 * voice.at] * voice.gain * out;
        r[i] += p->stereo[2 * voice.at + 1] * voice.gain * out;
        voice.at++;
        out -= fall;
    }
}

void preview_mix(const Clock *c, float *l, float *r, uint32_t n) {
    const Preview *next = atomic_load_explicit(&live, memory_order_acquire);
    if (next != voice.now) {
        // The one before is still there: it is freed only after two blocks have begun without it.
        if (voice.now && !voice.waits) add_voice(l, r, 0, n, 1.0f / (float)PREVIEW_FADE);
        voice.now = next;
        voice.at = 0;
        voice.waits = true;
        voice.gain = atomic_load_explicit(&level, memory_order_relaxed);
    }
    if (!voice.now) {
        atomic_store_explicit(&state, DAW_PREVIEW_NONE, memory_order_relaxed);
        return;
    }
    uint32_t from = 0;
    if (voice.waits) {
        from = c->rolling ? frames_to_bar(c->pos, n) : 0;
        voice.waits = from == n;
    }
    if (!voice.waits) add_voice(l, r, from, n, 0);
    const bool ended = !voice.now->loops && voice.at >= voice.now->frames;
    if (ended) atomic_store_explicit(&over, voice.now, memory_order_relaxed);
    atomic_store_explicit(&place, voice.at, memory_order_relaxed);
    atomic_store_explicit(&state, ended ? DAW_PREVIEW_NONE : voice.waits ? DAW_PREVIEW_WAITS : DAW_PREVIEW_PLAYS, memory_order_relaxed);
}

static void put(Preview *fresh) {
    Preview *old = atomic_exchange(&live, fresh);
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired;
    retired = old;
}

int32_t preview_give(float *stereo, uint64_t frames, bool loops) {
    Preview *p = frames ? malloc(sizeof *p) : NULL;
    if (!p) {
        free(stereo);
        return frames ? DAW_ERR_NO_MEMORY : DAW_ERR_EMPTY_TAKE;
    }
    *p = (Preview){.stereo = stereo, .frames = frames, .loops = loops};
    // Until the audio thread has seen it, it waits.
    atomic_store(&state, DAW_PREVIEW_WAITS);
    put(p);
    return 0;
}

void daw_audio_preview_stop(void) { put(NULL); }
void daw_audio_preview_level(float gain) { atomic_store(&level, isfinite(gain) ? fmaxf(0, fminf(gain, 2)) : 1); }

uint32_t daw_audio_preview_state(float *at) {
    const Preview *p = atomic_load(&live);
    *at = p ? (float)((double)atomic_load(&place) / (double)p->frames) : 0;
    return p ? atomic_load(&state) : DAW_PREVIEW_NONE;
}

static void drop(Preview *p) {
    free(p->stereo);
    free(p);
}

void preview_poll(void) {
    // What has ended needs no room.
    Preview *p = atomic_load(&live);
    if (p && atomic_load(&over) == p) put(NULL);
    uint64_t epoch = engine_epoch();
    for (Preview **at = &retired; *at;) {
        Preview *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        // Its address may be that of another one next.
        if (atomic_load(&over) == old) atomic_store(&over, NULL);
        drop(old);
    }
}

void preview_free(void) {
    put(NULL);
    while (retired) {
        Preview *old = retired;
        retired = old->next_retired;
        drop(old);
    }
    voice.now = NULL;
}
