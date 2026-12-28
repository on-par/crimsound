// The sounds of the browser: what a file says of itself and what is heard in it, and playing one to try it out. Each has a
// queue of its own, behind everything else the app does; the rest belongs to the main thread.
#include "mac.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { PIECE = 4096, LISTEN_SECONDS = 30, PREVIEW_SECONDS = 60 };

static OSStatus open_at(const char *path, AudioFileID *file) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    OSStatus st = url ? AudioFileOpenURL(url, kAudioFileReadPermission, 0, file) : kAudio_ParamError;
    if (url) CFRelease(url);
    return st;
}

static uint32_t word_at(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }

// The chunk that ACID and most sample packs write into a WAV: flags, a root note, how many beats there are and the tempo.
static void read_acid(AudioFileID file, DawSoundFacts *out) {
    uint8_t raw[24];
    UInt32 size = sizeof raw;
    if (AudioFileGetUserData(file, 'acid', 0, &size, raw) != noErr || size < sizeof raw) return;
    const uint32_t flags = word_at(raw), beats = word_at(raw + 12), tempo = word_at(raw + 20);
    float bpm;
    memcpy(&bpm, &tempo, sizeof bpm);
    if (flags & 1) { // played once: its tempo and beats mean nothing
        out->once = 1;
        return;
    }
    if (isfinite(bpm) && bpm >= 20 && bpm <= 400) out->bpm = bpm;
    out->beats = beats <= 4096 ? beats : 0;
}

static void text_in(CFDictionaryRef from, CFStringRef key, char *out, size_t cap) {
    const void *value = CFDictionaryGetValue(from, key);
    if (value && CFGetTypeID(value) == CFStringGetTypeID() && CFStringGetCString(value, out, (CFIndex)cap, kCFStringEncodingUTF8)) return;
    out[0] = 0;
}

// What the system reads out of an AIFF, a CAF, an MP3 or an M4A.
static void read_info(AudioFileID file, DawSoundFacts *out) {
    CFDictionaryRef info = NULL;
    UInt32 size = sizeof info;
    if (AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &info) != noErr || !info) return;
    char text[64];
    text_in(info, CFSTR(kAFInfoDictionary_Tempo), text, sizeof text);
    const float bpm = strtof(text, NULL);
    if (out->bpm == 0 && isfinite(bpm) && bpm >= 20 && bpm <= 400) out->bpm = bpm;
    text_in(info, CFSTR(kAFInfoDictionary_KeySignature), text, sizeof text);
    snprintf((char *)out->key, sizeof out->key, "%s", text);
    CFRelease(info);
}

// The first of its frames as one channel, and as the loudest of every 512, for finding the beat.
static OSStatus hear(const char *path, DawSoundFacts *out, float *peaks, float *mono, size_t room, size_t *heard) {
    ExtAudioFileRef file = NULL;
    uint32_t channels = 1;
    OSStatus st = shape_open(path, DAW_SAMPLE_RATE, &file, &channels);
    SInt64 whole = 0;
    UInt32 size = sizeof whole;
    if (!st) st = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &whole);
    AudioStreamBasicDescription src = {0};
    size = sizeof src;
    if (!st) st = ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &size, &src);
    if (!st && src.mSampleRate > 0 && whole > 0) out->frames = (uint64_t)llround((double)whole * DAW_SAMPLE_RATE / src.mSampleRate);
    out->channels = channels;
    float samples[2 * PIECE];
    size_t at = 0;
    while (!st && mono && at < room) {
        UInt32 n = room - at < PIECE ? (UInt32)(room - at) : PIECE;
        AudioBufferList list = {1, {{channels, n * 4 * channels, samples}}};
        st = ExtAudioFileRead(file, &n, &list);
        if (st || !n) break;
        for (UInt32 i = 0; i < n; i++, at++) {
            float x = channels == 2 ? 0.5f * (samples[2 * i] + samples[2 * i + 1]) : samples[i];
            if (!isfinite(x)) x = 0;
            mono[at] = x;
            float *peak = &peaks[at / DAW_PEAK_FRAMES];
            *peak = fmaxf(*peak, fabsf(x));
        }
    }
    *heard = at;
    if (file) ExtAudioFileDispose(file);
    return st;
}

// Looking at files, one at a time.
static struct {
    _Atomic int32_t state; // DAW_LOOK_*
    DawSoundFacts facts;
    float *peaks;
    uint64_t count;
} look;

static dispatch_queue_t queue_of(const char *name, dispatch_qos_class_t qos) { return dispatch_queue_create(name, dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, qos, 0)); }

static void look_at(const char *path, bool listen) {
    AudioFileID file = NULL;
    DawSoundFacts facts = {.root = -1};
    OSStatus st = open_at(path, &file);
    if (!st) {
        read_acid(file, &facts);
        read_info(file, &facts);
        AudioFileClose(file);
    }
    const size_t room = LISTEN_SECONDS * DAW_SAMPLE_RATE;
    float *mono = listen && !st ? malloc(room * sizeof *mono) : NULL, *peaks = mono ? calloc(room / DAW_PEAK_FRAMES + 1, sizeof *peaks) : NULL;
    size_t heard = 0;
    if (!st) st = hear(path, &facts, peaks, peaks ? mono : NULL, room, &heard);
    if (peaks && heard) {
        uint32_t root = 0, scale = 0;
        if (daw_sound_key(mono, heard, DAW_SAMPLE_RATE, &root, &scale)) facts.root = (int32_t)root, facts.scale = scale;
        look.count = (heard + DAW_PEAK_FRAMES - 1) / DAW_PEAK_FRAMES;
    } else look.count = 0;
    free(mono);
    free(look.peaks);
    look.peaks = peaks;
    facts.status = st;
    look.facts = facts;
}

int32_t daw_app_look_start(const uint8_t *path, size_t len, uint32_t listen) {
    static dispatch_queue_t queue;
    if (atomic_load(&look.state) != DAW_LOOK_IDLE) return DAW_ERR_BUSY;
    if (!len || len >= PATH_MAX) return DAW_ERR_LIMIT;
    if (!queue) queue = queue_of("CrimSound sounds", QOS_CLASS_UTILITY);
    char *name = strndup((const char *)path, len);
    if (!name) return DAW_ERR_NO_MEMORY;
    atomic_store(&look.state, DAW_LOOK_RUNNING);
    dispatch_async(queue, ^{
        look_at(name, listen != 0);
        free(name);
        atomic_store(&look.state, DAW_LOOK_DONE);
        app_wake_ui();
    });
    return 0;
}

int32_t daw_app_look_state(void) { return atomic_load(&look.state); }

uint64_t daw_app_look_take(DawSoundFacts *out, float *peaks, size_t cap) {
    if (atomic_load(&look.state) != DAW_LOOK_DONE) return 0;
    *out = look.facts;
    const uint64_t count = look.count < cap ? look.count : cap;
    if (count) memcpy(peaks, look.peaks, count * sizeof *peaks);
    free(look.peaks);
    look.peaks = NULL;
    look.count = 0;
    atomic_store(&look.state, DAW_LOOK_IDLE);
    return count;
}

// Trying a sound out. Every request has a number, and what was made for one that is no longer the last is dropped.
static _Atomic uint32_t wanted;
typedef struct {
    float *stereo;
    uint64_t frames;
    uint32_t number;
    bool loops;
} Made;
static _Atomic(Made *) ready; // for the main thread
static _Atomic int32_t trouble;
static bool waits; // main thread: one was asked for and has not come yet

static void drop(Made *m) {
    if (m) free(m->stereo);
    free(m);
}

// The whole file, or its first minute, as interleaved stereo. A loop gets exactly as many frames as were asked for.
static OSStatus read_stereo(const char *path, int32_t hz, uint64_t want, uint32_t number, float **out, uint64_t *frames) {
    ExtAudioFileRef file = NULL;
    uint32_t channels = 1;
    OSStatus st = shape_open(path, hz, &file, &channels);
    const uint64_t most = want ? want : (uint64_t)PREVIEW_SECONDS * (uint64_t)hz;
    uint64_t room = want ? want : 1u << 16, at = 0;
    float *all = st ? NULL : calloc(room, 2 * sizeof *all), piece[2 * PIECE];
    if (!st && !all) st = DAW_ERR_NO_MEMORY;
    while (!st && at < most && atomic_load(&wanted) == number) {
        if (at == room) {
            float *more = realloc(all, 4 * room * sizeof *all);
            if (!more) {
                st = DAW_ERR_NO_MEMORY;
                break;
            }
            all = more;
            room *= 2;
        }
        uint64_t left = (room < most ? room : most) - at;
        UInt32 n = left < PIECE ? (UInt32)left : PIECE;
        AudioBufferList list = {1, {{channels, n * 4 * channels, piece}}};
        st = ExtAudioFileRead(file, &n, &list);
        if (st || !n) break;
        for (UInt32 i = 0; i < n; i++, at++)
            for (uint32_t c = 0; c < 2; c++) {
                const float x = piece[i * channels + (channels == 2 ? c : 0)];
                all[2 * at + c] = isfinite(x) ? x : 0;
            }
    }
    if (file) ExtAudioFileDispose(file);
    if (st) {
        free(all);
        return st;
    }
    *out = all;
    *frames = want ? want : at;
    return 0;
}

static void make(const char *path, int32_t hz, double stretch, uint64_t frames, bool loops, uint32_t number) {
    if (atomic_load(&wanted) != number) return;
    float *stereo = NULL;
    uint64_t made = 0;
    OSStatus st;
    if (stretch == 1) st = read_stereo(path, hz, frames, number, &stereo, &made);
    else {
        char copy[PATH_MAX];
        const char *dir = getenv("TMPDIR");
        snprintf(copy, sizeof copy, "%s/crimsound-preview-%d-%u.wav", dir && dir[0] ? dir : "/tmp", getpid(), number);
        st = shape_stretch(path, copy, frames, hz, stretch);
        if (!st) st = read_stereo(copy, hz, frames, number, &stereo, &made);
        (void)unlink(copy);
    }
    if (atomic_load(&wanted) != number) {
        free(stereo);
        return;
    }
    if (st) {
        atomic_store(&trouble, st < 0 ? st : -st);
        app_wake_ui();
        return;
    }
    Made *m = malloc(sizeof *m);
    if (m) *m = (Made){stereo, made, number, loops};
    else free(stereo), atomic_store(&trouble, DAW_ERR_NO_MEMORY);
    drop(atomic_exchange(&ready, m)); // nobody wants the one before any more
    app_wake_ui();
}

int32_t daw_app_try_sound(const uint8_t *path, size_t len, double stretch, uint64_t frames, uint32_t loops) {
    static dispatch_queue_t queue;
    if (!len || len >= PATH_MAX || !(stretch > 0.05 && stretch < 20) || (stretch != 1 && !frames) || frames > (uint64_t)PREVIEW_SECONDS * (uint64_t)engine_rate() * 2) return DAW_ERR_LIMIT;
    if (!queue) queue = queue_of("CrimSound preview", QOS_CLASS_USER_INITIATED);
    char *name = strndup((const char *)path, len);
    if (!name) return DAW_ERR_NO_MEMORY;
    daw_audio_preview_stop();
    atomic_store(&trouble, 0);
    waits = true;
    const int32_t hz = engine_rate();
    const uint32_t number = atomic_fetch_add(&wanted, 1) + 1;
    dispatch_async(queue, ^{
        make(name, hz, stretch, frames, loops != 0, number);
        free(name);
    });
    return 0;
}

void daw_app_hush_sound(void) {
    atomic_fetch_add(&wanted, 1);
    waits = false;
    daw_audio_preview_stop();
}

int32_t daw_app_tried(void) {
    if (!waits) return 0;
    int32_t st = atomic_load(&trouble);
    Made *m = st ? NULL : atomic_exchange(&ready, NULL);
    if (m && m->number != atomic_load(&wanted)) {
        drop(m);
        return DAW_PLUGIN_LOADING;
    }
    if (m) {
        st = preview_give(m->stereo, m->frames, m->loops);
        free(m);
    } else if (!st) return DAW_PLUGIN_LOADING;
    waits = false;
    if (st) daw_log("warn", "sound.try", st, "a sound could not be played");
    return st;
}
