// Audio sources, the regions of them each track plays, waveform peaks, and reading files through
// ExtAudioFile.
//
// A source never changes once added. A short one is in memory whole; a long one is read from disk while
// it plays (stream.c). What a track plays is an immutable list of regions behind one
// atomic pointer. When the list changes, or the playhead jumps, the old sound fades out while the
// new one fades in, so an edit made during playback does not click.
#include "internal.h"
#include "host_time.h"
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_SOURCES 4096
#define SPLICE frames_at(256) // frames over which one state of a track gives way to the next
// Longer files are streamed. Ten seconds of stereo take 3.7 MB, not much more than what is read ahead of
// a stream anyway, so nothing is gained by streaming less, and drum hits and loops never touch the disk.
#define MOST_IN_MEMORY (10ull * engine_rate())
#define MOST_WHOLE (60ull * engine_rate()) // the longest sound for a sampler: 23 MB in stereo
#define AHEAD (2ull * engine_rate()) // what is read ahead of the playhead
#define HEAD 8192u // what has to be there before playback starts, jumps or gets new regions
#define MOST_HEADS 512u // pages kept for the beginnings of regions far from the playhead
#define PATIENCE_NS 150000000ull // how long the UI waits for a slow disk before it lets a gap happen

typedef struct {
    float *samples; // interleaved, or
    Stream *stream;
    float *whole; // all that the stream has, once a sampler plays it
    uint64_t frames; // 0 while the place is free
    uint32_t channels;
} Source;

typedef struct Regions {
    struct Regions *next_retired;
    uint64_t retired_at, count;
    const DawRamp *ramps; // behind the regions, and behind them:
    const uint64_t *reach; // the latest end of each region and all before it, to search by
    DawRegion regions[];
} Regions;

typedef struct {
    _Atomic(Regions *) live;
    // Audio thread only: what was played last, and the frame that would follow.
    const Regions *seen;
    uint64_t next;
    bool rolling;
} Player;

typedef enum { STEADY, ENTER, LEAVE } Splice;

static Source sources[MAX_SOURCES];
#define PLAYERS (DAW_MAX_TRACKS + 1) // the tracks and the reference
static Player players[PLAYERS];
static Regions *retired;

// Multiplies `g`, the gains of `n` frames from `at` on, by a ramp. Its start may lie before the
// timeline's, as a negative number.
static void apply_ramp(const DawRamp *ramp, uint64_t at, float *g, uint32_t n) {
    int64_t from = (int64_t)ramp->from, to = (int64_t)ramp->to, first = (int64_t)at;
    if (ramp->up ? first >= to : first + n <= from) return;
    float per_frame = to > from ? 1.0f / (float)(to - from) : 1.0f;
    for (uint32_t i = 0; i < n; i++) {
        int64_t f = first + i;
        float t = f < from ? 0 : f >= to ? 1 : ((float)(f - from) + 0.5f) * per_frame;
        if (!ramp->up) t = 1 - t;
        g[i] *= ramp->curve == DAW_EQUAL_POWER ? sinf(t * (float)M_PI_2) : t;
    }
}

// The first region that is not over at `pos`.
static uint64_t first_at(const Regions *list, uint64_t pos) {
    uint64_t lo = 0, hi = list->count;
    while (lo < hi) {
        uint64_t mid = lo + (hi - lo) / 2;
        if (list->reach[mid] <= pos) lo = mid + 1;
        else hi = mid;
    }
    return lo;
}

// Adds `n` frames of a source from `at` on, at the gains `g`. What has not been read yet stays silent.
static void add_source(const Source *s, uint64_t at, const float *g, bool offline, float *l, float *r, uint32_t n) {
    for (uint32_t done = 0; done < n;) {
        uint32_t m = n - done, right = s->channels - 1;
        const float *in = s->samples ? s->samples + (at + done) * s->channels : stream_frames(s->stream, at + done, &m, offline);
        if (!in) diag_add(DIAG_UNDERRUNS, 1);
        for (uint32_t f = 0; in && f < m; f++) {
            l[done + f] += in[f * s->channels] * g[done + f];
            r[done + f] += in[f * s->channels + right] * g[done + f];
        }
        done += m;
    }
}

// Entering, a region that is already under way fades in; one that begins here keeps its attack. `shape` has a gain for each of
// the frames, or is NULL.
static void mix(const Regions *list, uint64_t pos, Splice splice, const float *shape, bool offline, float *l, float *r, uint32_t n) {
    if (!list) return;
    const float over = (float)(n < SPLICE ? n : SPLICE);
    for (uint64_t i = first_at(list, pos); i < list->count && list->regions[i].start < pos + n; i++) { // by start
        const DawRegion *k = &list->regions[i];
        if (pos >= k->end) continue;
        const Source *s = &sources[k->source];
        uint64_t from = pos > k->start ? pos : k->start, to = pos + n < k->end ? pos + n : k->end;
        uint32_t count = (uint32_t)(to - from), skip = (uint32_t)(from - pos);
        float g[CHUNK];
        for (uint32_t f = 0; f < count; f++) g[f] = k->gain;
        for (uint32_t m = 0; m < k->count; m++) apply_ramp(&list->ramps[k->first + m], from, g, count);
        if (splice == LEAVE || (splice == ENTER && k->start < pos))
            for (uint32_t f = 0; f < count; f++) {
                float t = fminf(1, (float)(skip + f + 1) / over);
                g[f] *= splice == ENTER ? t : 1 - t;
            }
        for (uint32_t f = 0; shape && f < count; f++) g[f] *= shape[skip + f];
        add_source(s, k->src + (from - k->start), g, offline, l + skip, r + skip, count);
    }
}

// A leap that crossfades: what plays at the old place goes on from `at` and fades out, while the new one fades in. Audio thread
// only, and between two chunks only the one that renders. `cut` ends it within the chunk, as a stop or another jump does.
static struct { uint64_t at; uint32_t done, length; bool on, cut; } fade;
static float fade_in[CHUNK], fade_out[CHUNK];
static _Atomic uint64_t fade_at, fade_left; // the same for the thread that reads ahead
static _Atomic bool keeps_out[DAW_MAX_TRACKS]; // which tracks change over at once instead

static void tell_fade(void) {
    atomic_store_explicit(&fade_at, fade.at, memory_order_relaxed);
    atomic_store_explicit(&fade_left, fade.on ? fade.length - fade.done : 0, memory_order_relaxed);
}

void clips_fade(uint64_t at, uint32_t length) {
    if (fade.on) fade.cut = true; // three at once are too many
    else if (length) fade.at = at, fade.done = 0, fade.length = length, fade.on = true, fade.cut = false;
    tell_fade();
}

void clips_fade_cut(void) { fade.cut = fade.on; }
bool clips_fading(void) { return fade.on; }

void clips_fade_begin(uint32_t n) {
    for (uint32_t i = 0; fade.on && i < n; i++) {
        float t = fminf(1, ((float)(fade.done + i) + 0.5f) / (float)fade.length) * (float)M_PI_2;
        fade_in[i] = sinf(t), fade_out[i] = fade.done + i < fade.length ? cosf(t) : 0;
    }
}

void clips_fade_end(uint32_t n) {
    if (!fade.on) return;
    fade.at += n;
    fade.done += n;
    if (fade.cut || fade.done >= fade.length) fade.on = fade.cut = false;
    tell_fade();
}

void daw_audio_set_fading(uint32_t track, uint32_t on) {
    if (track < DAW_MAX_TRACKS) atomic_store(&keeps_out[track], !on);
}

void clips_mix(uint32_t track, uint64_t pos, bool rolling, bool offline, float *l, float *r, uint32_t frames) {
    Player *p = &players[track];
    const Regions *list = atomic_load_explicit(&p->live, memory_order_acquire);
    bool same = rolling == p->rolling && list == p->seen && pos == p->next;
    const bool fades = fade.on && !offline && track < DAW_MAX_TRACKS && !atomic_load_explicit(&keeps_out[track], memory_order_relaxed);
    const float *in = fades ? fade_in : NULL;
    if (fades) mix(list, fade.at, fade.cut ? LEAVE : STEADY, fade_out, offline, l, r, frames);
    if (fades && fade.done == 0 && !fade.cut) same = true; // the leap itself
    // `seen` outlives the exchange that replaced it by a whole block, so it can still be heard out.
    if (p->rolling && !same) mix(p->seen, p->next, LEAVE, in, offline, l, r, frames);
    if (rolling) mix(list, pos, same ? STEADY : ENTER, fades && fade.cut ? NULL : in, offline, l, r, frames);
    p->seen = list;
    p->rolling = rolling;
    p->next = pos + frames;
}

void clips_reset(void) {
    for (int t = 0; t < PLAYERS; t++) {
        players[t].seen = NULL;
        players[t].next = 0;
        players[t].rolling = false;
    }
    fade.on = fade.cut = false;
    tell_fade();
}

static int32_t add(Source source, uint64_t start, DawClip *out) {
    for (int s = 0; s < MAX_SOURCES; s++) {
        if (sources[s].frames) continue;
        sources[s] = source;
        *out = (DawClip){.start = start, .frames = source.frames, .id = s, .channels = source.channels};
        return 0;
    }
    daw_log("error", "source.add", DAW_ERR_LIMIT, "there is no place for another source");
    return DAW_ERR_LIMIT;
}

int32_t clips_add(uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out) {
    return add((Source){.samples = samples, .frames = frames, .channels = channels}, start, out);
}

// What the streams under a stretch of the timeline have to have read, `due` frames from now. With `out`
// it is asked for, without it is read at once, for as long as patience lasts.
static uint32_t want_stretch(const Regions *list, uint64_t pos, uint64_t frames, uint64_t due, Want *out, uint32_t room, uint64_t until) {
    uint32_t n = 0;
    for (uint64_t i = list ? first_at(list, pos) : 0; list && i < list->count && list->regions[i].start < pos + frames; i++) {
        const DawRegion *k = &list->regions[i];
        Stream *stream = sources[k->source].stream;
        if (!stream || pos >= k->end) continue;
        uint64_t from = pos > k->start ? pos : k->start, to = pos + frames < k->end ? pos + frames : k->end;
        if (out) n += stream_want(stream, k->src + (from - k->start), to - from, due + (from - pos), out + n, room - n);
        else if (AudioGetCurrentHostTime() < until) stream_bring(stream, k->src + (from - k->start), to - from);
    }
    return n;
}

uint32_t clips_want(Want *out, uint32_t room) {
    uint64_t pos, from, to;
    engine_ahead(&pos, &from, &to);
    uint64_t at, land;
    bool leaps = engine_leap(&at, &land);
    bool turns = to > from && pos < to; // the playhead comes to the loop's end
    uint64_t left = turns && to - pos < AHEAD ? to - pos : AHEAD, again = turns && to - from < AHEAD ? to - from : AHEAD;
    // What fades out is as urgent as what plays.
    uint64_t old = atomic_load_explicit(&fade_at, memory_order_relaxed), rest = atomic_load_explicit(&fade_left, memory_order_relaxed);
    uint32_t n = 0;
    for (int t = 0; rest && t < DAW_MAX_TRACKS; t++) n += want_stretch(atomic_load(&players[t].live), old, rest < AHEAD ? rest : AHEAD, 0, out + n, room - n, 0);
    for (int t = 0; t < PLAYERS; t++) {
        const Regions *list = atomic_load(&players[t].live);
        n += want_stretch(list, pos, left, 0, out + n, room - n, 0);
        if (to > from) n += want_stretch(list, from, again, turns ? to - pos : AHEAD, out + n, room - n, 0);
        if (leaps) n += want_stretch(list, land, AHEAD, at > pos ? at - pos : AHEAD, out + n, room - n, 0);
    }
    // Then the beginnings of the song and of every region, where playback is most likely to be sent.
    uint32_t most = room - n < MOST_HEADS ? room - n : MOST_HEADS, heads = 0;
    for (int t = 0; t < PLAYERS; t++) heads += want_stretch(atomic_load(&players[t].live), 0, HEAD, UINT64_MAX / 4, out + n + heads, most - heads, 0);
    for (int t = 0; t < PLAYERS; t++) {
        const Regions *list = atomic_load(&players[t].live);
        for (uint64_t i = 0; list && i < list->count && heads < most; i++) {
            const DawRegion *k = &list->regions[i];
            Stream *stream = sources[k->source].stream;
            uint64_t frames = k->end - k->start < HEAD ? k->end - k->start : HEAD;
            if (stream) heads += stream_want(stream, k->src, frames, UINT64_MAX / 2 + i, out + n + heads, most - heads);
        }
    }
    return n + heads;
}

void clips_prepare(uint64_t pos) {
    if (!stream_any()) return;
    uint64_t until = AudioGetCurrentHostTime() + AudioConvertNanosToHostTime(PATIENCE_NS);
    stream_hold();
    for (int t = 0; t < PLAYERS; t++) want_stretch(atomic_load(&players[t].live), pos, HEAD, 0, NULL, 0, until);
    stream_release();
    if (AudioGetCurrentHostTime() >= until) daw_log("warn", "stream.prepare", 0, "the disk is too slow to have everything ready in time");
}

static void retire(Regions *old) {
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired;
    retired = old;
}

// Checked here, so that whoever plays the list may trust every index. NULL if there is no memory.
static Regions *list_of(const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count) {
    Regions *fresh = malloc(sizeof *fresh + count * (sizeof *regions + sizeof *fresh->reach) + ramp_count * sizeof *ramps);
    if (!fresh) return NULL;
    fresh->count = 0;
    fresh->ramps = memcpy(fresh->regions + count, ramps, ramp_count * sizeof *ramps);
    uint64_t *reach = (uint64_t *)((DawRamp *)(fresh->regions + count) + ramp_count);
    fresh->reach = reach;
    for (size_t i = 0; i < count; i++) {
        const DawRegion *k = &regions[i];
        bool known = k->source >= 0 && k->source < MAX_SOURCES && sources[k->source].frames;
        if (!known || k->end <= k->start || k->src > sources[k->source].frames || k->end - k->start > sources[k->source].frames - k->src ||
            (uint64_t)k->first + k->count > ramp_count || (i && k->start < regions[i - 1].start)) {
            daw_log("warn", "regions.set", (int32_t)i, "a region outside its source, or out of order, was left out");
            continue;
        }
        uint64_t before = fresh->count ? reach[fresh->count - 1] : 0;
        reach[fresh->count] = k->end > before ? k->end : before;
        fresh->regions[fresh->count++] = *k;
    }
    return fresh;
}

int32_t daw_audio_set_regions(uint32_t track, const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count) {
    if (track >= PLAYERS) {
        daw_log("warn", "regions.set", DAW_ERR_LIMIT, "no such track");
        return DAW_ERR_LIMIT;
    }
    Regions *fresh = NULL;
    if (count && !(fresh = list_of(regions, count, ramps, ramp_count))) {
        daw_log("error", "regions.set", DAW_ERR_NO_MEMORY, "no room for a track's regions: it keeps its previous ones");
        return DAW_ERR_NO_MEMORY;
    }
    bool streams = stream_any();
    if (streams) {
        stream_hold();
        uint64_t pos, from, to, until = AudioGetCurrentHostTime() + AudioConvertNanosToHostTime(PATIENCE_NS);
        engine_ahead(&pos, &from, &to);
        if (engine_rolling()) want_stretch(fresh, pos, HEAD, 0, NULL, 0, until);
    }
    retire(atomic_exchange(&players[track].live, fresh));
    if (streams) stream_release();
    return 0;
}

void clips_poll(void) {
    static uint32_t seen;
    uint32_t gaps = diag_total(DIAG_UNDERRUNS);
    if (gaps > seen) daw_log("warn", "stream.play", (int32_t)(gaps - seen), "gaps, because the disk could not keep up");
    seen = gaps;
    uint64_t epoch = engine_epoch();
    for (Regions **at = &retired; *at;) {
        Regions *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
}

static void free_source(Source *s) {
    free(s->samples);
    free(s->whole);
    stream_free(s->stream);
}

bool clips_clear(void) {
    bool any = false;
    for (int s = 0; s < MAX_SOURCES; s++) any = any || sources[s].frames;
    if (!any) return true;
    stream_hold();
    for (int t = 0; t < PLAYERS; t++) retire(atomic_exchange(&players[t].live, NULL));
    stream_release();
    midi_drop_sounds();
    bool quiet = engine_wait_quiescent();
    if (!quiet) {
        daw_log("warn", "sources.clear", DAW_ERR_BUSY, "the renderer may still read them: they are kept until the next time");
        return false;
    }
    for (int s = 0; s < MAX_SOURCES; s++) {
        free_source(&sources[s]);
        sources[s] = (Source){0};
    }
    return true;
}

void daw_audio_sources_clear(void) { (void)clips_clear(); }

const float *clips_whole(int32_t id, uint64_t *frames, uint32_t *channels) {
    if (id < 0 || id >= MAX_SOURCES || !sources[id].frames) {
        daw_log("warn", "source.whole", DAW_ERR_LIMIT, "no such source");
        return NULL;
    }
    Source *s = &sources[id];
    *frames = s->frames;
    *channels = s->channels;
    if (s->samples) return s->samples;
    if (s->whole) return s->whole;
    if (s->frames > MOST_WHOLE) {
        daw_log("warn", "source.whole", DAW_ERR_LIMIT, "too long for a sampler, which takes a minute");
        return NULL;
    }
    (void)stream_offline_error();
    float *all = malloc(s->frames * s->channels * sizeof *all);
    if (!all) {
        daw_log("error", "source.whole", DAW_ERR_NO_MEMORY, "no room for a sampler's sound");
        return NULL;
    }
    for (uint64_t at = 0; at < s->frames;) {
        uint32_t n = s->frames - at < CHUNK ? (uint32_t)(s->frames - at) : CHUNK;
        const float *in = stream_frames(s->stream, at, &n, true);
        int32_t error = stream_offline_error();
        if (!in || error) {
            free(all);
            daw_log("error", "source.whole", error, "a sampler's sound could not be read");
            return NULL;
        }
        memcpy(all + at * s->channels, in, (size_t)n * s->channels * sizeof *all);
        at += n;
    }
    return s->whole = all;
}

bool clips_copy(int32_t id, uint64_t from, uint32_t frames, float *stereo) {
    if (id < 0 || id >= MAX_SOURCES || !sources[id].frames || from >= sources[id].frames) return false;
    (void)stream_offline_error();
    float ones[CHUNK];
    for (uint32_t f = 0; f < CHUNK; f++) ones[f] = 1;
    if (frames > sources[id].frames - from) frames = (uint32_t)(sources[id].frames - from);
    for (uint32_t done = 0; done < frames;) {
        float l[CHUNK] = {0}, r[CHUNK] = {0};
        uint32_t n = frames - done < CHUNK ? frames - done : CHUNK;
        add_source(&sources[id], from + done, ones, true, l, r, n);
        for (uint32_t f = 0; f < n; f++) stereo[2 * (done + f)] += l[f], stereo[2 * (done + f) + 1] += r[f];
        done += n;
    }
    int32_t error = stream_offline_error();
    if (error) daw_log("error", "source.copy", error, "a pad's sound could not be read");
    return !error;
}

// Only for shutdown, once nothing renders any more.
void clips_free(void) {
    stream_stop();
    for (int t = 0; t < PLAYERS; t++) free(atomic_exchange(&players[t].live, NULL));
    while (retired) {
        Regions *old = retired;
        retired = old->next_retired;
        free(old);
    }
    for (int s = 0; s < MAX_SOURCES; s++) {
        free_source(&sources[s]);
        sources[s] = (Source){0};
    }
    stream_forget();
}

float clips_abs_peak(const float *samples, uint64_t count) {
    float peak = 0;
    for (uint64_t i = 0; i < count; i++) peak = fmaxf(peak, fabsf(samples[i]));
    return peak;
}

void clips_raise_peaks(const float *samples, uint64_t frames, uint32_t channels, float *peaks) {
    for (uint32_t c = 0; c < channels; c++) {
        float peak = peaks[c];
        for (uint64_t f = 0; f < frames; f++) peak = fmaxf(peak, fabsf(samples[f * channels + c]));
        peaks[c] = peak;
    }
}

uint64_t daw_audio_source_peaks(int32_t id, float *out, size_t cap) {
    if (id < 0 || id >= MAX_SOURCES || !sources[id].frames) {
        daw_log("warn", "source.peaks", DAW_ERR_LIMIT, "no such source");
        return 0;
    }
    const Source *s = &sources[id];
    if (s->stream) return stream_peaks(s->stream, out, cap);
    uint64_t n = 0;
    for (uint64_t f = 0; f < s->frames && (n + 1) * s->channels <= cap; f += DAW_PEAK_FRAMES, n++) {
        uint64_t span = s->frames - f < DAW_PEAK_FRAMES ? s->frames - f : DAW_PEAK_FRAMES;
        float *bin = out + n * s->channels;
        memset(bin, 0, s->channels * sizeof *bin);
        clips_raise_peaks(s->samples + f * s->channels, span, s->channels, bin);
    }
    return n;
}

static AudioStreamBasicDescription float_format(uint32_t channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = engine_rate(),
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4 * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
}

static bool remove_file(CFURLRef url) {
    char path[PATH_MAX];
    return CFURLGetFileSystemRepresentation(url, true, (UInt8 *)path, sizeof path) && unlink(path) == 0;
}

int32_t daw_audio_regions_write(const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count, uint64_t from, uint64_t to, uint32_t channels, const uint8_t *path, size_t path_len) {
    if (channels < 1 || channels > 2 || to <= from) return kAudio_ParamError;
    Regions *list = list_of(regions, count, ramps, ramp_count);
    if (!list) return DAW_ERR_NO_MEMORY;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, path, (CFIndex)path_len, false);
    AudioStreamBasicDescription fmt = float_format(channels);
    ExtAudioFileRef out = NULL;
    OSStatus st = url ? ExtAudioFileCreateWithURL(url, kAudioFileWAVEType, &fmt, NULL, kAudioFileFlags_EraseFile, &out) : kAudio_ParamError;
    (void)stream_offline_error();
    enum { CHUNKS = 64 };
    static float woven[CHUNKS * CHUNK * 2]; // main thread only
    for (uint64_t at = from; st == noErr && at < to;) {
        uint32_t held = 0;
        while (held < CHUNKS * CHUNK && at < to) {
            float l[CHUNK] = {0}, r[CHUNK] = {0};
            uint32_t n = to - at < CHUNK ? (uint32_t)(to - at) : CHUNK;
            mix(list, at, STEADY, NULL, true, l, r, n);
            for (uint32_t f = 0; f < n; f++) {
                woven[(held + f) * channels] = l[f];
                woven[(held + f) * channels + channels - 1] = r[f];
            }
            held += n;
            at += n;
        }
        st = stream_offline_error(); // rather no file than one with a hole
        AudioBufferList part = {1, {{channels, held * 4 * channels, woven}}};
        if (st == noErr) st = ExtAudioFileWrite(out, held, &part);
    }
    if (out) {
        OSStatus closed = ExtAudioFileDispose(out);
        if (st == noErr) st = closed;
        if (st != noErr && !remove_file(url)) daw_log("warn", "regions.write.remove", 0, "a part of it stays");
    }
    if (url) CFRelease(url);
    free(list);
    if (st != noErr) daw_log("error", "regions.write", st, "the clips were not written to a file");
    return st;
}

int32_t daw_audio_source_measure(int32_t id, uint64_t from, uint64_t frames, float gain, uint32_t first, uint32_t loudness, float *peak, float *lufs) {
    static void *tap, *stats; // of the calls since `first`
    static float most;
    if (id < 0 || id >= MAX_SOURCES || from > sources[id].frames || frames > sources[id].frames - from) return DAW_ERR_LIMIT;
    if (first) {
        free(tap), free(stats);
        tap = loudness ? calloc(1, master_tap_bytes()) : NULL;
        stats = loudness ? calloc(1, master_stats_bytes()) : NULL;
        most = 0;
    }
    if (loudness && (!tap || !stats)) return DAW_ERR_NO_MEMORY;
    (void)stream_offline_error();
    for (uint64_t done = 0; done < frames;) {
        float l[CHUNK] = {0}, r[CHUNK] = {0}, g[CHUNK];
        uint32_t n = frames - done < CHUNK ? (uint32_t)(frames - done) : CHUNK;
        for (uint32_t f = 0; f < n; f++) g[f] = gain;
        add_source(&sources[id], from + done, g, true, l, r, n);
        most = fmaxf(most, fmaxf(clips_abs_peak(l, n), clips_abs_peak(r, n)));
        LoudnessBlock block;
        if (loudness && daw_loudness_tap(tap, engine_rate(), l, n, r, n, &block)) daw_loudness_add(stats, &block);
        done += n;
    }
    Loudness read = {.integrated = -120};
    if (loudness) daw_loudness_read(stats, &read);
    *peak = most;
    *lufs = read.integrated;
    return stream_offline_error();
}

int32_t daw_audio_source_outline(int32_t id, uint64_t from, uint32_t step, float *out, size_t count) {
    if (id < 0 || id >= MAX_SOURCES || !step || from > sources[id].frames) return DAW_ERR_LIMIT;
    (void)stream_offline_error();
    memset(out, 0, count * sizeof *out);
    float ones[CHUNK];
    for (uint32_t f = 0; f < CHUNK; f++) ones[f] = 1;
    uint64_t frames = count * step < sources[id].frames - from ? count * step : sources[id].frames - from;
    for (uint64_t done = 0; done < frames;) {
        float l[CHUNK] = {0}, r[CHUNK] = {0};
        uint32_t n = frames - done < CHUNK ? (uint32_t)(frames - done) : CHUNK;
        add_source(&sources[id], from + done, ones, true, l, r, n);
        for (uint32_t f = 0; f < n; f++) {
            float *bin = &out[(done + f) / step], x = fmaxf(fabsf(l[f]), fabsf(r[f]));
            if (x > *bin) *bin = x;
        }
        done += n;
    }
    return stream_offline_error();
}

int32_t daw_audio_source_mono(int32_t id, uint64_t from, float *out, size_t count) {
    if (id < 0 || id >= MAX_SOURCES || from > sources[id].frames) return DAW_ERR_LIMIT;
    (void)stream_offline_error();
    memset(out, 0, count * sizeof *out);
    float halves[CHUNK];
    for (uint32_t f = 0; f < CHUNK; f++) halves[f] = 0.5f;
    uint64_t frames = count < sources[id].frames - from ? count : sources[id].frames - from;
    for (uint64_t done = 0; done < frames;) {
        uint32_t n = frames - done < CHUNK ? (uint32_t)(frames - done) : CHUNK;
        add_source(&sources[id], from + done, halves, true, out + done, out + done, n);
        done += n;
    }
    return stream_offline_error();
}

// In pieces, so its length does not matter. What was written of a file that failed is removed again.
int32_t daw_audio_file_copy(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len) {
    CFURLRef source = CFURLCreateFromFileSystemRepresentation(NULL, from, (CFIndex)from_len, false);
    CFURLRef target = CFURLCreateFromFileSystemRepresentation(NULL, to, (CFIndex)to_len, false);
    ExtAudioFileRef in = NULL, out = NULL;
    AudioStreamBasicDescription src = {0};
    UInt32 size = sizeof src;
    OSStatus st = source && target ? ExtAudioFileOpenURL(source, &in) : kAudio_ParamError;
    if (st == noErr) st = ExtAudioFileGetProperty(in, kExtAudioFileProperty_FileDataFormat, &size, &src);
    uint32_t channels = src.mChannelsPerFrame > 1 ? 2 : 1;
    AudioStreamBasicDescription fmt = float_format(channels);
    if (st == noErr) st = ExtAudioFileSetProperty(in, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
    if (st == noErr) st = ExtAudioFileCreateWithURL(target, kAudioFileWAVEType, &fmt, NULL, kAudioFileFlags_EraseFile, &out);
    enum { PIECE = 65536 };
    float *piece = malloc(PIECE * 4 * (size_t)channels);
    if (st == noErr && !piece) st = DAW_ERR_NO_MEMORY;
    while (st == noErr) {
        UInt32 n = PIECE;
        AudioBufferList list = {1, {{channels, n * 4 * channels, piece}}};
        st = ExtAudioFileRead(in, &n, &list);
        if (st != noErr || n == 0) break;
        st = ExtAudioFileWrite(out, n, &list);
    }
    free(piece);
    if (in) ExtAudioFileDispose(in);
    if (out) {
        OSStatus closed = ExtAudioFileDispose(out);
        if (st == noErr) st = closed;
        if (st != noErr && !remove_file(target)) daw_log("warn", "file.copy.remove", 0, "a part of it stays");
    }
    if (source) CFRelease(source);
    if (target) CFRelease(target);
    if (st != noErr) daw_log("error", "file.copy", st, "the file was not copied into the project");
    return st;
}

int32_t daw_audio_source_load(const uint8_t *path, size_t path_len, DawClip *out) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, path, (CFIndex)path_len, false);
    if (!url) {
        daw_log("error", "wav.read.url", kAudio_ParamError, "path is not usable");
        return kAudio_ParamError;
    }
    ExtAudioFileRef file = NULL;
    AudioStreamBasicDescription src = {0};
    UInt32 size = sizeof src;
    OSStatus st = ExtAudioFileOpenURL(url, &file);
    CFRelease(url);
    if (st == noErr) st = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &src);
    uint32_t channels = src.mChannelsPerFrame > 1 ? 2 : 1;
    AudioStreamBasicDescription fmt = float_format(channels);
    if (st == noErr) st = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);

    // The whole file is read once either way, for its peaks and its true length. Another sample rate
    // or a compressed format cannot be read from just anywhere with the same result, so a long file
    // of that kind is converted into a copy.
    bool direct = src.mFormatID == kAudioFormatLinearPCM && src.mSampleRate == engine_rate();
    float *samples = NULL;
    Stream *stream = NULL;
    uint64_t frames = 0, cap = 0, total = 0;
    while (st == noErr) {
        if (cap - frames < 65536) {
            cap = cap ? cap * 2 : 1 << 18;
            float *grown = realloc(samples, cap * 4 * channels);
            if (!grown) { st = DAW_ERR_NO_MEMORY; break; }
            samples = grown;
        }
        UInt32 n = 65536;
        AudioBufferList list = {1, {{channels, n * 4 * channels, samples + frames * channels}}};
        st = ExtAudioFileRead(file, &n, &list);
        if (st != noErr || n == 0) break;
        frames += n;
        total += n;
        if (!stream && total > MOST_IN_MEMORY) st = stream_begin(&stream, channels, !direct);
        if (stream && st == noErr) st = stream_feed(stream, samples, (uint32_t)frames);
        if (stream) frames = 0;
    }
    if (st == noErr && stream) {
        st = stream_end(stream, direct ? file : NULL);
        if (st == noErr && direct) file = NULL;
    }
    if (file) {
        OSStatus closed = ExtAudioFileDispose(file);
        if (closed != noErr) daw_log("warn", "wav.read.close", closed, "");
    }
    if (st == noErr && total == 0) st = DAW_ERR_EMPTY_TAKE;
    if (st != noErr) daw_log("error", "wav.read", st, "source was not loaded");
    if (stream || st != noErr) {
        free(samples);
        samples = NULL;
    } else {
        float *fitted = realloc(samples, frames * 4 * channels);
        if (fitted) samples = fitted;
    }
    Source source = {.samples = samples, .stream = stream, .frames = total, .channels = channels};
    if (st == noErr) st = add(source, 0, out);
    if (st != noErr) free_source(&source);
    return st;
}

int32_t clips_adopt(const char *path, uint64_t start, uint64_t frames, uint32_t channels, Stream *made, DawClip *out) {
    int32_t st;
    if (frames <= MOST_IN_MEMORY) {
        stream_free(made);
        st = daw_audio_source_load((const uint8_t *)path, strlen(path), out);
        out->start = start;
        return st;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const uint8_t *)path, (CFIndex)strlen(path), false);
    ExtAudioFileRef file = NULL;
    AudioStreamBasicDescription fmt = float_format(channels);
    st = url ? ExtAudioFileOpenURL(url, &file) : kAudio_ParamError;
    if (url) CFRelease(url);
    if (st == noErr) st = ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
    if (st == noErr) st = stream_end(made, file);
    if (st == noErr) st = add((Source){.stream = made, .frames = frames, .channels = channels}, start, out);
    else if (file) ExtAudioFileDispose(file);
    if (st == noErr) return 0;
    daw_log("error", "take.open", st, path);
    stream_free(made);
    return st;
}
