// The clip store the mixer reads, waveform peaks, and WAV files through ExtAudioFile.
#include "internal.h"
#include <math.h>
#include <stdlib.h>

#define MAX_CLIPS 512

typedef struct {
    _Atomic bool active; // published last, cleared first: the audio thread reads the rest only while set
    uint32_t channels;
    uint64_t loaded;                 // frames in `samples`
    _Atomic uint32_t track;
    _Atomic uint64_t start, frames;  // `frames` <= `loaded`. They change one by one while a clip is dragged.
    float *samples; // interleaved
} Clip;

static Clip clips[MAX_CLIPS];

void clips_mix(uint32_t track, uint64_t pos, float *l, float *r, uint32_t frames) {
    for (int c = 0; c < MAX_CLIPS; c++) {
        Clip *k = &clips[c];
        if (!atomic_load(&k->active) || atomic_load(&k->track) != track) continue;
        uint64_t start = atomic_load(&k->start), end = start + atomic_load(&k->frames);
        if (pos >= end || pos + frames <= start) continue;
        uint64_t from = pos > start ? pos : start;
        uint64_t to = pos + frames < end ? pos + frames : end;
        for (uint64_t f = from; f < to; f++) {
            const float *s = k->samples + (f - start) * k->channels;
            l[f - pos] += s[0];
            r[f - pos] += s[k->channels - 1];
        }
    }
}

int32_t clips_add(uint32_t track, uint64_t start, float *samples, uint64_t frames, uint32_t channels, DawClip *out) {
    for (int c = 0; c < MAX_CLIPS; c++) {
        Clip *k = &clips[c];
        if (atomic_load(&k->active)) continue;
        atomic_store(&k->track, track);
        k->channels = channels;
        k->loaded = frames;
        atomic_store(&k->start, start);
        atomic_store(&k->frames, frames);
        k->samples = samples;
        atomic_store(&k->active, true);
        *out = (DawClip){.start = start, .frames = frames, .id = c};
        return 0;
    }
    daw_log("error", "clip.add", DAW_ERR_LIMIT, "clip store is full");
    return DAW_ERR_LIMIT;
}

void daw_audio_clip_remove(int32_t id) {
    if (id < 0 || id >= MAX_CLIPS || !atomic_load(&clips[id].active))
        return daw_log("warn", "clip.remove", DAW_ERR_LIMIT, "no such clip");
    atomic_store(&clips[id].active, false);
    engine_wait_quiescent();
    free(clips[id].samples);
    clips[id].samples = NULL;
}

void daw_audio_clip_place(int32_t id, uint32_t track, uint64_t start, uint64_t frames) {
    if (id < 0 || id >= MAX_CLIPS || track >= DAW_MAX_TRACKS || !atomic_load(&clips[id].active))
        return daw_log("warn", "clip.place", DAW_ERR_LIMIT, "no such clip or track");
    Clip *k = &clips[id];
    atomic_store(&k->track, track);
    atomic_store(&k->start, start);
    atomic_store(&k->frames, frames < k->loaded ? frames : k->loaded);
}

// Only for shutdown, once nothing renders any more.
void clips_clear(void) {
    for (int c = 0; c < MAX_CLIPS; c++) {
        if (!atomic_exchange(&clips[c].active, false)) continue;
        free(clips[c].samples);
        clips[c].samples = NULL;
    }
}

float clips_abs_peak(const float *samples, uint64_t count) {
    float peak = 0;
    for (uint64_t i = 0; i < count; i++) peak = fmaxf(peak, fabsf(samples[i]));
    return peak;
}

uint64_t daw_audio_clip_peaks(int32_t id, float *out, size_t cap) {
    if (id < 0 || id >= MAX_CLIPS || !atomic_load(&clips[id].active)) {
        daw_log("warn", "clip.peaks", DAW_ERR_LIMIT, "no such clip");
        return 0;
    }
    const Clip *k = &clips[id];
    uint64_t n = 0;
    for (uint64_t f = 0; f < k->loaded && n < cap; f += DAW_PEAK_FRAMES, n++) {
        uint64_t span = k->loaded - f < DAW_PEAK_FRAMES ? k->loaded - f : DAW_PEAK_FRAMES;
        out[n] = clips_abs_peak(k->samples + f * k->channels, span * k->channels);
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

int32_t daw_audio_clip_load(uint32_t track, uint64_t start, const uint8_t *path, size_t path_len, DawClip *out) {
    if (track >= DAW_MAX_TRACKS) {
        daw_log("error", "clip.load", DAW_ERR_LIMIT, "no such track");
        return DAW_ERR_LIMIT;
    }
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
    if (file) ExtAudioFileDispose(file);
    if (st == noErr && frames == 0) st = DAW_ERR_EMPTY_TAKE;
    if (st != noErr) daw_log("error", "wav.read", st, "clip was not loaded");
    else st = clips_add(track, start, samples, frames, channels, out);
    if (st != noErr) free(samples);
    return st;
}
