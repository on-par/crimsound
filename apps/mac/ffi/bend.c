// Stretches a file by another amount from each bend to the next, for shape.c: warp markers, and tempo changes in the middle
// of a clip. Both ways put the copy together from windows of the original that overlap, each centred on the frame of the
// original that belongs to its place in the copy, or near it. Around an anchor, where a sound begins, that is always exactly
// that frame, and no other window reaches the anchor, so the beginning is heard once, where it should be, and as it was.
#include "mac.h"
#include <Accelerate/Accelerate.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

enum {
    HELD = 1 << 18,  // frames of the original kept in memory
    MOST_HOP = 960,  // what `hop`, `loose` and `tone` of a Bender are at most, at 96 kHz
    MOST_LOOSE = 960,
    MOST_TONE = 8192,
};

typedef struct {
    const DawBend *job;
    ExtAudioFileRef in, out;
    uint32_t channels;
    uint64_t frames;
    float *held; // woven, from `held_from` on as the file has them
    int64_t held_from, held_to;
    OSStatus failed;
    uint64_t length, written;
    size_t bend, anchor; // where the last search ended
    // In frames, by the rate. For beats: half a window, 10 ms, how long an anchor holds on, how far a window may be from its place, to fit
    // those beside it, and what is kept before an anchor, 2 ms. Then a window for tones, a power of two, from one to the next, and its bins.
    uint32_t hop, holds, loose, before;
    uint32_t tone_log, tone, tone_hop, bins;
} Bender;

static void hold(Bender *b, int64_t from) {
    b->held_from = b->held_to = from < 0 ? 0 : from;
    b->failed = ExtAudioFileSeek(b->in, b->held_from);
    while (!b->failed && b->held_to - b->held_from < HELD) {
        UInt32 got = (UInt32)(HELD - (b->held_to - b->held_from));
        AudioBufferList list = {1, {{b->channels, got * 4 * b->channels, b->held + (b->held_to - b->held_from) * b->channels}}};
        b->failed = ExtAudioFileRead(b->in, &got, &list);
        if (!got) break;
        b->held_to += got;
    }
}

// `n` woven frames of the original as it is played, from `at` on. There is silence around it.
static void take(Bender *b, int64_t at, uint32_t n, float *to) {
    int64_t whole = (int64_t)b->frames, from = b->job->reversed ? whole - at - n : at;
    int64_t a = from < 0 ? 0 : from, z = from + n > whole ? whole : from + n;
    memset(to, 0, (size_t)n * b->channels * sizeof *to);
    if (a >= z || b->failed) return;
    // Windows go forwards on the whole, and backwards by less than a quarter of what is held.
    if (a < b->held_from || z > b->held_to) hold(b, b->job->reversed ? z - HELD + HELD / 4 : a - HELD / 4);
    if (b->failed || a < b->held_from) return;
    if (z > b->held_to) z = b->held_to;
    uint32_t c = b->channels;
    for (int64_t f = a; f < z; f++) {
        int64_t place = b->job->reversed ? from + n - 1 - f : f - from;
        for (uint32_t k = 0; k < c; k++) to[place * c + k] = b->held[(f - b->held_from) * c + k] * b->job->gain;
    }
}

static uint64_t bend_from(const Bender *b, size_t i) { return b->job->bends[2 * i]; }
static uint64_t bend_to(const Bender *b, size_t i) { return b->job->bends[2 * i + 1]; }

static double line(double at, uint64_t a, uint64_t z, uint64_t to_a, uint64_t to_z) { return (double)to_a + (at - (double)a) * (double)(to_z - to_a) / (double)(z - a); }

// Which frame of the original belongs to one of the copy. Called with frames that only grow.
static double original(Bender *b, double at) {
    while (b->bend + 2 < b->job->bend_count && (double)bend_to(b, b->bend + 1) <= at) b->bend++;
    return line(at, bend_to(b, b->bend), bend_to(b, b->bend + 1), bend_from(b, b->bend), bend_from(b, b->bend + 1));
}

// And the other way round, for anchors.
static int64_t copied(const Bender *b, uint64_t at) {
    size_t lo = 0, hi = b->job->bend_count - 1;
    while (lo + 1 < hi) {
        size_t mid = (lo + hi) / 2;
        if (bend_from(b, mid) <= at) lo = mid;
        else hi = mid;
    }
    return llround(line((double)at, bend_from(b, lo), bend_from(b, lo + 1), bend_to(b, lo), bend_to(b, lo + 1)));
}

// The anchors beside a window. `is` says that there is one.
typedef struct {
    bool is;
    size_t ix;
    int64_t from, to;
} Anchor;

static Anchor anchor_at(const Bender *b, size_t i) {
    if (i >= b->job->anchor_count) return (Anchor){0};
    return (Anchor){true, i, (int64_t)b->job->anchors[i], copied(b, b->job->anchors[i])};
}

// Writes the next frames, leaving out the first `skip` ones there are.
static void give(Bender *b, const float *woven, uint32_t n, uint64_t *skip) {
    uint32_t off = *skip < n ? (uint32_t)*skip : n;
    *skip -= off;
    uint64_t left = b->length - b->written;
    uint32_t count = n - off < left ? n - off : (uint32_t)left;
    if (!count || b->failed) return;
    AudioBufferList list = {1, {{b->channels, count * 4 * b->channels, (void *)(woven + off * b->channels)}}};
    b->failed = ExtAudioFileWrite(b->out, count, &list);
    b->written += count;
}

// ---- Beats: pieces of the original at its own speed, joined where they fit best ----

typedef struct {
    float window[2 * MOST_HOP], sum[4 * MOST_HOP], part[4 * MOST_HOP];
    float goal[2 * MOST_HOP], near[2 * (4 * MOST_HOP + 2 * MOST_LOOSE)];
    float goal_mono[2 * MOST_HOP], near_mono[4 * MOST_HOP + 2 * MOST_LOOSE];
} Sharp;

static float likeness(const float *a, const float *b, uint32_t size, uint32_t step) {
    float both = 0, own = 1e-9f;
    for (uint32_t i = 0; i < size; i += step) {
        both += a[i] * b[i];
        own += b[i] * b[i];
    }
    return both / sqrtf(own);
}

static void mono(const float *woven, uint32_t channels, uint32_t n, float *to) {
    for (uint32_t i = 0; i < n; i++) to[i] = channels > 1 ? woven[2 * i] + woven[2 * i + 1] : woven[i];
}

// The centre between `lo` and `hi`, at most 2 * `loose` apart, whose window goes on best from what `on` would be.
static int64_t best_between(Bender *b, Sharp *s, int64_t lo, int64_t hi, int64_t on) {
    uint32_t span = (uint32_t)(hi - lo);
    take(b, on - b->hop, 2 * b->hop, s->goal);
    take(b, lo - b->hop, 2 * b->hop + span, s->near);
    mono(s->goal, b->channels, 2 * b->hop, s->goal_mono);
    mono(s->near, b->channels, 2 * b->hop + span, s->near_mono);
    float most = -INFINITY;
    int64_t best = 0;
    for (int64_t i = 0; i <= span; i += 4) {
        float x = likeness(s->goal_mono, s->near_mono + i, 2 * b->hop, 4);
        if (x > most) most = x, best = i;
    }
    most = -INFINITY;
    int64_t rough = best;
    for (int64_t i = rough > 3 ? rough - 3 : 0; i <= rough + 3 && i <= span; i++) {
        float x = likeness(s->goal_mono, s->near_mono + i, 2 * b->hop, 1);
        if (x > most) most = x, best = i;
    }
    return lo + best;
}

static void bend_sharp(Bender *b) {
    Sharp *s = calloc(1, sizeof *s);
    if (!s) {
        b->failed = DAW_ERR_NO_MEMORY;
        return;
    }
    uint32_t c = b->channels, size = 2 * b->hop;
    for (uint32_t i = 0; i < size; i++) s->window[i] = 0.5f - 0.5f * cosf(2 * (float)M_PI * ((float)i + 0.5f) / size);
    uint64_t skip = b->hop;
    int64_t was = -(int64_t)b->hop;
    Anchor last = {0}, next = anchor_at(b, 0);
    for (int64_t t = 0; !b->failed && b->written < b->length; t += b->hop) {
        double want = original(b, (double)t);
        // The last one that this window reaches.
        while (next.is && next.to - b->before < t + b->hop) last = next, next = anchor_at(b, next.ix + 1);
        int64_t at, on = was + b->hop;
        if (last.is && t <= last.to + b->holds) at = last.from + t - last.to;
        else {
            int64_t lo = last.is ? last.from + b->hop + b->before : INT64_MIN / 2, hi = next.is ? next.from - b->before - b->hop : INT64_MAX / 2;
            if (lo > hi) lo = hi;
            int64_t ideal = llround(want), mid = ideal < lo ? lo : ideal > hi ? hi : ideal;
            if (on >= lo && on <= hi && llabs(on - mid) <= b->loose) at = on;
            else at = best_between(b, s, mid - b->loose > lo ? mid - b->loose : lo, mid + b->loose < hi ? mid + b->loose : hi, on);
        }
        take(b, at - b->hop, size, s->part);
        for (uint32_t i = 0; i < size; i++) for (uint32_t k = 0; k < c; k++) s->sum[i * c + k] += s->part[i * c + k] * s->window[i];
        give(b, s->sum, b->hop, &skip);
        memmove(s->sum, s->sum + b->hop * c, b->hop * c * sizeof *s->sum);
        memset(s->sum + b->hop * c, 0, b->hop * c * sizeof *s->sum);
        was = at;
    }
    free(s);
}

// ---- Tones: a phase vocoder ----
//
// Every partial goes on from the last window by as much as it does in the original over the same time, which a second
// window, one hop before, tells. What lies around a partial is turned with it, and both channels alike.

typedef struct {
    float re[MOST_TONE / 2], im[MOST_TONE / 2]; // the highest frequency is in im[0]
} Spectrum;

typedef struct {
    float window[MOST_TONE], woven[2 * MOST_TONE], plain[MOST_TONE], sum[2 * MOST_TONE];
    Spectrum now[2], before[2], given[2];
    float power[MOST_TONE / 2], turn_re[MOST_TONE / 2], turn_im[MOST_TONE / 2];
} Tones;

static void spectra(Bender *b, Tones *s, FFTSetup fft, int64_t centre, Spectrum out[2]) {
    take(b, centre - b->tone / 2, b->tone, s->woven);
    for (uint32_t c = 0; c < b->channels; c++) {
        for (uint32_t i = 0; i < b->tone; i++) s->plain[i] = s->woven[i * b->channels + c] * s->window[i];
        DSPSplitComplex z = {out[c].re, out[c].im};
        vDSP_ctoz((const DSPComplex *)s->plain, 2, &z, 1, b->bins);
        vDSP_fft_zrip(fft, &z, 1, b->tone_log, kFFTDirection_Forward);
    }
}

// How far each bin has to be turned to go on from what was given last.
static void find_turns(Tones *s, uint32_t channels, uint32_t bins, bool afresh) {
    for (uint32_t i = 0; i < bins; i++) s->turn_re[i] = 1, s->turn_im[i] = 0;
    if (afresh) return;
    for (uint32_t i = 1; i < bins; i++) {
        s->power[i] = 0;
        for (uint32_t c = 0; c < channels; c++) s->power[i] += s->now[c].re[i] * s->now[c].re[i] + s->now[c].im[i] * s->now[c].im[i];
    }
    s->power[0] = 0;
    uint32_t from = 1, last = 0; // the first bin that has no partial yet, and the partial before
    for (uint32_t i = 1; i <= bins; i++) {
        bool peak = i < bins && s->power[i] > 0;
        for (uint32_t k = i > 2 ? i - 2 : 1; peak && k <= i + 2 && k < bins; k++) if (k != i && (s->power[k] > s->power[i] || (k < i && s->power[k] == s->power[i]))) peak = false;
        if (!peak && i < bins) continue;
        // Up to the lowest bin between two partials it belongs to the first.
        uint32_t edge = i;
        if (last && i < bins) {
            edge = last + 1;
            for (uint32_t k = last + 1; k < i; k++) if (s->power[k] < s->power[edge]) edge = k;
        }
        if (last) for (uint32_t k = from; k < edge; k++) s->turn_re[k] = s->turn_re[last], s->turn_im[k] = s->turn_im[last];
        if (last) from = edge;
        if (i == bins) break;
        // The channel that has more of it says how it goes on.
        uint32_t c = channels > 1 && hypotf(s->before[1].re[i], s->before[1].im[i]) > hypotf(s->before[0].re[i], s->before[0].im[i]);
        float a = s->given[c].re[i], z = s->given[c].im[i], x = s->before[c].re[i], y = s->before[c].im[i];
        float re = a * x + z * y, im = z * x - a * y, size = hypotf(re, im);
        s->turn_re[i] = size > 1e-20f ? re / size : 1;
        s->turn_im[i] = size > 1e-20f ? im / size : 0;
        last = i;
    }
}

static void bend_tones(Bender *b) {
    Tones *s = calloc(1, sizeof *s);
    FFTSetup fft = vDSP_create_fftsetup(b->tone_log, kFFTRadix2);
    if (!s || !fft) b->failed = DAW_ERR_NO_MEMORY;
    uint32_t c = b->channels;
    for (uint32_t i = 0; s && i < b->tone; i++) s->window[i] = 0.5f - 0.5f * cosf(2 * (float)M_PI * (float)i / b->tone);
    uint64_t skip = b->tone; // windows begin early enough that four of them reach the first frame
    Anchor last = {0}, next = anchor_at(b, 0);
    bool first = true, within = false;
    size_t anchor = 0;
    for (int64_t t = -(int64_t)(b->tone / 2); !b->failed && b->written < b->length; t += b->tone_hop) {
        double want = original(b, (double)t);
        while (next.is && next.to <= t) last = next, next = anchor_at(b, next.ix + 1);
        const Anchor *near = last.is && (!next.is || t - last.to <= next.to - t) ? &last : next.is ? &next : NULL;
        int64_t at = llround(want);
        bool held = near && llabs(t - near->to) < b->tone / 2;
        if (held) at = near->from + t - near->to;
        else {
            if (last.is && at < last.from + b->tone / 2) at = last.from + b->tone / 2;
            if (next.is && at > next.from - b->tone / 2) at = next.from - b->tone / 2;
        }
        bool afresh = first || (held && !(within && anchor == near->ix));
        within = held;
        if (held) anchor = near->ix;
        first = false;
        spectra(b, s, fft, at, s->now);
        if (!afresh) spectra(b, s, fft, at - b->tone_hop, s->before);
        find_turns(s, c, b->bins, afresh);
        for (uint32_t k = 0; k < c; k++) {
            Spectrum *y = &s->given[k];
            *y = s->now[k];
            for (uint32_t i = 1; i < b->bins; i++) {
                y->re[i] = s->now[k].re[i] * s->turn_re[i] - s->now[k].im[i] * s->turn_im[i];
                y->im[i] = s->now[k].re[i] * s->turn_im[i] + s->now[k].im[i] * s->turn_re[i];
            }
            Spectrum back = *y;
            DSPSplitComplex z = {back.re, back.im};
            vDSP_fft_zrip(fft, &z, 1, b->tone_log, kFFTDirection_Inverse);
            vDSP_ztoc(&z, 1, (DSPComplex *)s->plain, 2, b->bins);
            // Both transforms together give 2 * `tone` times as much, and four windows squared 1.5 times.
            for (uint32_t i = 0; i < b->tone; i++) s->sum[i * c + k] += s->plain[i] * s->window[i] / (3.0f * b->tone);
        }
        give(b, s->sum, b->tone_hop, &skip);
        memmove(s->sum, s->sum + b->tone_hop * c, (b->tone - b->tone_hop) * c * sizeof *s->sum);
        memset(s->sum + (b->tone - b->tone_hop) * c, 0, b->tone_hop * c * sizeof *s->sum);
    }
    if (fft) vDSP_destroy_fftsetup(fft);
    free(s);
}

OSStatus bend_file(const DawBend *job) {
    Bender b = {.job = job, .length = job->bends[2 * job->bend_count - 1]};
    const double times = job->hz / DAW_SAMPLE_RATE;
    b.hop = b.loose = (uint32_t)lround(480 * times);
    b.holds = 3 * b.hop;
    b.before = (uint32_t)lround(96 * times);
    b.tone_log = times > 1 ? 13 : 12;
    b.tone = 1u << b.tone_log;
    b.tone_hop = b.tone / 4;
    b.bins = b.tone / 2;
    b.failed = shape_open(job->from, job->hz, &b.in, &b.channels);
    SInt64 whole = 0;
    UInt32 size = sizeof whole;
    if (!b.failed) b.failed = ExtAudioFileGetProperty(b.in, kExtAudioFileProperty_FileLengthFrames, &size, &whole);
    b.frames = whole > 0 ? (uint64_t)whole : 0;
    b.held = malloc((size_t)HELD * 2 * sizeof *b.held);
    if (!b.failed && !b.held) b.failed = DAW_ERR_NO_MEMORY;
    AudioStreamBasicDescription fmt = {
        .mSampleRate = job->hz, .mFormatID = kAudioFormatLinearPCM, .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4 * b.channels, .mFramesPerPacket = 1, .mBytesPerFrame = 4 * b.channels, .mChannelsPerFrame = b.channels, .mBitsPerChannel = 32,
    };
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)job->to, (CFIndex)strlen(job->to), false);
    if (!b.failed) b.failed = url ? ExtAudioFileCreateWithURL(url, kAudioFileWAVEType, &fmt, NULL, kAudioFileFlags_EraseFile, &b.out) : kAudio_ParamError;
    if (url) CFRelease(url);
    if (!b.failed) job->sharp ? bend_sharp(&b) : bend_tones(&b);
    if (b.in) ExtAudioFileDispose(b.in);
    if (b.out) {
        OSStatus closed = ExtAudioFileDispose(b.out);
        if (!b.failed) b.failed = closed;
    }
    free(b.held);
    return b.failed;
}
