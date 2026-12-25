// Audio sources, the regions of them each track plays, waveform peaks, and WAV files through
// ExtAudioFile.
//
// A source never changes once added. What a track plays is an immutable list of regions behind one
// atomic pointer. When the list changes, or the playhead jumps, the old sound fades out while the
// new one fades in, so an edit made during playback does not click.
#include "internal.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_SOURCES 4096
#define SPLICE 256 // frames over which one state of a track gives way to the next

typedef struct {
    float *samples; // interleaved; NULL while the place is free
    uint64_t frames;
    uint32_t channels;
} Source;

typedef struct Regions {
    struct Regions *next_retired;
    uint64_t retired_at, count;
    const DawRamp *ramps; // behind the regions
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
static Player players[DAW_MAX_TRACKS];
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

// Entering, a region that is already under way fades in; one that begins here keeps its attack.
static void mix(const Regions *list, uint64_t pos, Splice splice, float *l, float *r, uint32_t n) {
    if (!list) return;
    for (uint64_t i = 0; i < list->count && list->regions[i].start < pos + n; i++) { // by start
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
                float t = fminf(1, (float)(skip + f + 1) / (n < SPLICE ? (float)n : SPLICE));
                g[f] *= splice == ENTER ? t : 1 - t;
            }
        const float *in = s->samples + (k->src + (from - k->start)) * s->channels;
        for (uint32_t f = 0; f < count; f++) {
            l[skip + f] += in[f * s->channels] * g[f];
            r[skip + f] += in[f * s->channels + s->channels - 1] * g[f];
        }
    }
}

void clips_mix(uint32_t track, uint64_t pos, bool rolling, float *l, float *r, uint32_t frames) {
    Player *p = &players[track];
    const Regions *list = atomic_load_explicit(&p->live, memory_order_acquire);
    bool same = rolling == p->rolling && list == p->seen && pos == p->next;
    // `seen` outlives the exchange that replaced it by a whole block, so it can still be heard out.
    if (p->rolling && !same) mix(p->seen, p->next, LEAVE, l, r, frames);
    if (rolling) mix(list, pos, same ? STEADY : ENTER, l, r, frames);
    p->seen = list;
    p->rolling = rolling;
    p->next = pos + frames;
}

void clips_reset(void) {
    for (int t = 0; t < DAW_MAX_TRACKS; t++) {
        players[t].seen = NULL;
        players[t].next = 0;
        players[t].rolling = false;
    }
}

int32_t clips_add(uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out) {
    for (int s = 0; s < MAX_SOURCES; s++) {
        if (sources[s].samples) continue;
        sources[s] = (Source){samples, frames, channels};
        *out = (DawClip){.start = start, .frames = frames, .id = s};
        return 0;
    }
    daw_log("error", "source.add", DAW_ERR_LIMIT, "there is no place for another source");
    return DAW_ERR_LIMIT;
}

static void retire(Regions *old) {
    if (!old) return;
    old->retired_at = engine_epoch();
    old->next_retired = retired;
    retired = old;
}

int32_t daw_audio_set_regions(uint32_t track, const DawRegion *regions, size_t count, const DawRamp *ramps, size_t ramp_count) {
    if (track >= DAW_MAX_TRACKS) {
        daw_log("warn", "regions.set", DAW_ERR_LIMIT, "no such track");
        return DAW_ERR_LIMIT;
    }
    Regions *fresh = NULL;
    if (count) {
        fresh = malloc(sizeof *fresh + count * sizeof *regions + ramp_count * sizeof *ramps);
        if (!fresh) {
            daw_log("error", "regions.set", DAW_ERR_NO_MEMORY, "no room for a track's regions: it keeps its previous ones");
            return DAW_ERR_NO_MEMORY;
        }
        fresh->count = 0;
        fresh->ramps = memcpy(fresh->regions + count, ramps, ramp_count * sizeof *ramps);
        // Checked here, so that the audio thread may trust every index.
        for (size_t i = 0; i < count; i++) {
            const DawRegion *k = &regions[i];
            bool known = k->source >= 0 && k->source < MAX_SOURCES && sources[k->source].samples;
            if (!known || k->end <= k->start || k->src > sources[k->source].frames || k->end - k->start > sources[k->source].frames - k->src ||
                (uint64_t)k->first + k->count > ramp_count || (i && k->start < regions[i - 1].start)) {
                daw_log("warn", "regions.set", (int32_t)i, "a region outside its source, or out of order, was left out");
                continue;
            }
            fresh->regions[fresh->count++] = *k;
        }
    }
    retire(atomic_exchange(&players[track].live, fresh));
    return 0;
}

void clips_poll(void) {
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

void daw_audio_sources_clear(void) {
    bool any = false;
    for (int s = 0; s < MAX_SOURCES; s++) any = any || sources[s].samples;
    if (!any) return;
    for (int t = 0; t < DAW_MAX_TRACKS; t++) retire(atomic_exchange(&players[t].live, NULL));
    bool quiet = engine_wait_quiescent();
    if (!quiet) daw_log("warn", "sources.clear", DAW_ERR_BUSY, "the renderer may still read them: their memory is kept");
    for (int s = 0; s < MAX_SOURCES; s++) {
        if (quiet) free(sources[s].samples);
        sources[s] = (Source){0};
    }
}

// Only for shutdown, once nothing renders any more.
void clips_free(void) {
    for (int t = 0; t < DAW_MAX_TRACKS; t++) free(atomic_exchange(&players[t].live, NULL));
    while (retired) {
        Regions *old = retired;
        retired = old->next_retired;
        free(old);
    }
    for (int s = 0; s < MAX_SOURCES; s++) {
        free(sources[s].samples);
        sources[s] = (Source){0};
    }
}

float clips_abs_peak(const float *samples, uint64_t count) {
    float peak = 0;
    for (uint64_t i = 0; i < count; i++) peak = fmaxf(peak, fabsf(samples[i]));
    return peak;
}

int32_t daw_audio_source_save(int32_t id, const uint8_t *path, size_t path_len) {
    if (id < 0 || id >= MAX_SOURCES || !sources[id].samples) {
        daw_log("warn", "source.save", DAW_ERR_LIMIT, "no such source");
        return DAW_ERR_LIMIT;
    }
    return wav_write(path, path_len, sources[id].samples, sources[id].frames, sources[id].channels);
}

uint64_t daw_audio_source_peaks(int32_t id, float *out, size_t cap) {
    if (id < 0 || id >= MAX_SOURCES || !sources[id].samples) {
        daw_log("warn", "source.peaks", DAW_ERR_LIMIT, "no such source");
        return 0;
    }
    const Source *s = &sources[id];
    uint64_t n = 0;
    for (uint64_t f = 0; f < s->frames && n < cap; f += DAW_PEAK_FRAMES, n++) {
        uint64_t span = s->frames - f < DAW_PEAK_FRAMES ? s->frames - f : DAW_PEAK_FRAMES;
        out[n] = clips_abs_peak(s->samples + f * s->channels, span * s->channels);
    }
    return n;
}

static AudioStreamBasicDescription float_format(uint32_t channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = DAW_SAMPLE_RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 4 * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
}

int32_t wav_write(const uint8_t *path, size_t path_len, const float *samples, uint64_t frames, uint32_t channels) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, path, (CFIndex)path_len, false);
    if (!url) {
        daw_log("error", "wav.write.url", kAudio_ParamError, "path is not usable");
        return kAudio_ParamError;
    }
    AudioStreamBasicDescription fmt = float_format(channels);
    ExtAudioFileRef file = NULL;
    OSStatus st = ExtAudioFileCreateWithURL(url, kAudioFileWAVEType, &fmt, NULL, kAudioFileFlags_EraseFile, &file);
    CFRelease(url);
    for (uint64_t done = 0; st == noErr && done < frames;) {
        UInt32 n = frames - done < 65536 ? (UInt32)(frames - done) : 65536;
        AudioBufferList list = {1, {{channels, n * 4 * channels, (void *)(samples + done * channels)}}};
        st = ExtAudioFileWrite(file, n, &list);
        done += n;
    }
    if (file) {
        OSStatus closed = ExtAudioFileDispose(file);
        if (st == noErr) st = closed;
    }
    if (st != noErr) daw_log("error", "wav.write", st, "take was not written completely");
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

    float *samples = NULL;
    uint64_t frames = 0, cap = 0;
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
    }
    if (file) {
        OSStatus closed = ExtAudioFileDispose(file);
        if (closed != noErr) daw_log("warn", "wav.read.close", closed, "");
    }
    if (st == noErr && frames == 0) st = DAW_ERR_EMPTY_TAKE;
    if (st != noErr) daw_log("error", "wav.read", st, "source was not loaded");
    else st = clips_add(0, samples, frames, channels, out);
    if (st != noErr) free(samples);
    return st;
}
