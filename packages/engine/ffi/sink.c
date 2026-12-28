// WAV and FLAC through ExtAudioFile, MP3 through libmp3lame if that is installed. Samples are turned
// into whole numbers here, not by the system, so equal audio gives equal bytes.
#include "sink.h"
#include "convert.h"
#include <dlfcn.h>
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MAX_PATH_BYTES 1024
#define PIECE 1024 // frames converted at a time

struct Sink {
    char path[MAX_PATH_BYTES], partial[MAX_PATH_BYTES];
    uint32_t bits, dither, rate;
    Convert *convert; // NULL for a file at the engine's own rate
    uint64_t noise; // the dither's generator, begun alike for every file
    double missed[2][5]; // by how much each side's last samples were rounded, the newest first
    ExtAudioFileRef file;
    FILE *mp3;
    void *lame;
    bool created, committed;
};

// libmp3lame, as far as it is used. It is looked up when the first MP3 is asked for.
typedef struct {
    void *(*init)(void);
    int (*channels)(void *, int);
    int (*rate_in)(void *, int);
    int (*rate_out)(void *, int);
    int (*kbps)(void *, int);
    int (*mode)(void *, int);
    int (*quality)(void *, int);
    int (*vbr)(void *, int);
    int (*vbr_quality)(void *, float);
    int (*write_tag)(void *, int);
    int (*begin)(void *);
    int (*encode)(void *, const float *, int, unsigned char *, int);
    int (*flush)(void *, unsigned char *, int);
    size_t (*tag)(void *, unsigned char *, size_t);
    int (*close)(void *);
} Lame;

static const Lame *lame(void) {
    static Lame found;
    static bool ready; // if not, it is looked for again: it may have been installed since
    if (ready) return &found;
    static const char *places[] = {
        "@executable_path/../Frameworks/libmp3lame.dylib", "@executable_path/../Frameworks/libmp3lame.0.dylib", "@executable_path/libmp3lame.dylib",
        "/opt/homebrew/lib/libmp3lame.dylib", "/usr/local/lib/libmp3lame.dylib", "libmp3lame.dylib",
    };
    void *lib = NULL;
    const char *place = "";
    for (size_t i = 0; !lib && i < sizeof places / sizeof *places; i++) lib = dlopen(place = places[i], RTLD_LAZY | RTLD_LOCAL);
    if (!lib) {
        daw_log("info", "mp3.load", DAW_ERR_NO_ENCODER, "libmp3lame is neither in the app's Frameworks nor installed: no MP3 export");
        return NULL;
    }
    const struct { const char *name; void *at; } wanted[] = {
        {"lame_init", &found.init}, {"lame_set_num_channels", &found.channels}, {"lame_set_in_samplerate", &found.rate_in},
        {"lame_set_out_samplerate", &found.rate_out}, {"lame_set_brate", &found.kbps}, {"lame_set_mode", &found.mode},
        {"lame_set_quality", &found.quality}, {"lame_set_VBR", &found.vbr}, {"lame_set_VBR_quality", &found.vbr_quality},
        {"lame_set_bWriteVbrTag", &found.write_tag}, {"lame_init_params", &found.begin},
        {"lame_encode_buffer_interleaved_ieee_float", &found.encode}, {"lame_encode_flush", &found.flush},
        {"lame_get_lametag_frame", &found.tag}, {"lame_close", &found.close},
    };
    ready = true;
    for (size_t i = 0; ready && i < sizeof wanted / sizeof *wanted; i++) {
        void *symbol = dlsym(lib, wanted[i].name);
        if (!symbol) {
            daw_log("warn", "mp3.load", DAW_ERR_NO_ENCODER, wanted[i].name);
            ready = false;
        }
        memcpy(wanted[i].at, &symbol, sizeof symbol);
    }
    if (!ready) {
        dlclose(lib);
        return NULL;
    }
    daw_log("info", "mp3.load", 0, place);
    return &found;
}

bool mp3_available(void) { return lame() != NULL; }

bool sink_temporary(char *out, size_t cap, const char *path, const char *suffix) {
    const char *slash = strrchr(path, '/');
    int folder = slash ? (int)(slash - path) + 1 : 0;
    int n = snprintf(out, cap, "%.*s.%s%s", folder, path, path + folder, suffix);
    return n > 0 && (size_t)n < cap;
}

static int32_t file_error(const char *op, const char *path) {
    int32_t st = errno ? errno : EIO;
    daw_log("error", op, st, path);
    return st;
}

static int32_t open_mp3(Sink *s, uint32_t kbps) {
    const Lame *m = lame();
    if (!m) return DAW_ERR_NO_ENCODER;
    if (!(s->lame = m->init())) {
        daw_log("error", "mp3.open", DAW_ERR_NO_MEMORY, "");
        return DAW_ERR_NO_MEMORY;
    }
    m->channels(s->lame, 2);
    m->rate_in(s->lame, (int)s->rate);
    m->rate_out(s->lame, (int)s->rate);
    m->mode(s->lame, 1); // joint stereo
    m->quality(s->lame, 2);
    if (kbps >= 10) {
        m->kbps(s->lame, (int)kbps);
    } else {
        m->vbr(s->lame, 4); // vbr_mtrh
        m->vbr_quality(s->lame, (float)kbps);
    }
    m->write_tag(s->lame, 1);
    int r = m->begin(s->lame);
    if (r < 0) {
        daw_log("error", "mp3.open", r, "the encoder refuses these settings");
        return DAW_ERR_NO_ENCODER;
    }
    s->mp3 = fopen(s->partial, "wb+");
    s->created = s->mp3 != NULL;
    return s->mp3 ? 0 : file_error("mp3.open", s->partial);
}

static int32_t open_pcm(Sink *s, bool flac) {
    bool floats = s->bits == 32;
    uint32_t frame = s->bits / 8 * 2;
    // What is handed over is what a WAV file holds, so nothing is converted on the way.
    AudioStreamBasicDescription pcm = {
        .mSampleRate = s->rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsPacked | (floats ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger),
        .mBytesPerPacket = frame, .mFramesPerPacket = 1, .mBytesPerFrame = frame, .mChannelsPerFrame = 2, .mBitsPerChannel = s->bits,
    };
    AudioStreamBasicDescription in_file = pcm;
    if (flac) in_file = (AudioStreamBasicDescription){
        .mSampleRate = s->rate, .mFormatID = kAudioFormatFLAC, .mChannelsPerFrame = 2,
        .mFormatFlags = s->bits == 16 ? kAppleLosslessFormatFlag_16BitSourceData : kAppleLosslessFormatFlag_24BitSourceData,
    };
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const uint8_t *)s->partial, (CFIndex)strlen(s->partial), false);
    if (!url) {
        daw_log("error", "export.url", kAudio_ParamError, s->partial);
        return kAudio_ParamError;
    }
    OSStatus st = ExtAudioFileCreateWithURL(url, flac ? kAudioFileFLACType : kAudioFileWAVEType, &in_file, NULL, kAudioFileFlags_EraseFile, &s->file);
    CFRelease(url);
    s->created = st == noErr;
    if (st == noErr) st = ExtAudioFileSetProperty(s->file, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm);
    if (st != noErr) daw_log("error", "export.open", st, s->partial);
    return st;
}

int32_t sink_open(Sink **out, const char *path, const DawBounceSpec *spec) {
    Sink *s = calloc(1, sizeof *s);
    if (!s) {
        daw_log("error", "export.open", DAW_ERR_NO_MEMORY, path);
        return DAW_ERR_NO_MEMORY;
    }
    *out = s;
    s->bits = spec->format == DAW_MP3 ? 32 : spec->bits;
    s->dither = s->bits < 32 ? spec->dither : DAW_NO_DITHER;
    s->noise = 0x9e3779b97f4a7c15u;
    s->rate = spec->rate;
    bool known = spec->format <= DAW_MP3 && (s->bits == 16 || s->bits == 24 || (s->bits == 32 && spec->format != DAW_FLAC))
              && (s->rate == 44100 || s->rate == 48000 || (spec->format != DAW_MP3 && (s->rate == 88200 || s->rate == 96000)));
    if (!known || strlcpy(s->path, path, sizeof s->path) >= sizeof s->path || !sink_temporary(s->partial, sizeof s->partial, path, ".partial")) {
        daw_log("error", "export.open", kAudio_ParamError, "no such format, or the path is too long");
        return kAudio_ParamError;
    }
    const uint32_t from = (uint32_t)engine_rate();
    if (s->rate != from && !(s->convert = convert_new(from, s->rate))) {
        daw_log("error", "export.open", DAW_ERR_NO_MEMORY, "for another sample rate");
        return DAW_ERR_NO_MEMORY;
    }
    return spec->format == DAW_MP3 ? open_mp3(s, spec->kbps) : open_pcm(s, spec->format == DAW_FLAC);
}

// Evenly spread over 0 to 1 (xorshift64*).
static double noise(Sink *s) {
    s->noise ^= s->noise >> 12;
    s->noise ^= s->noise << 25;
    s->noise ^= s->noise >> 27;
    return (double)(s->noise * 0x2545f4914f6cdd1du >> 11) * 0x1p-53;
}

// One sample as a whole number, with triangular noise of a step either way if dithered. What rounding and noise add
// is fed back into the next samples if it is to be shaped: away from 3 kHz, where the ear hears best, to the top
// (Lipshitz, Vanderkooy and Wannamaker, "Minimally audible noise shaping").
static int32_t whole(Sink *s, float x, uint32_t side) {
    static const double shape[5] = {2.033, -2.165, 1.959, -1.590, 0.6149};
    double top = s->bits == 16 ? 32768.0 : 8388608.0, v = (double)x * top, *missed = s->missed[side];
    if (s->dither != DAW_DITHER_SHAPED) return (int32_t)lrint(fmax(-top, fmin(top - 1, s->dither ? v + noise(s) - noise(s) : v)));
    for (int k = 0; k < 5; k++) v -= shape[k] * missed[k];
    double out = rint(v + noise(s) - noise(s));
    memmove(missed + 1, missed, 4 * sizeof *missed);
    missed[0] = out - v;
    return (int32_t)fmax(-top, fmin(top - 1, out));
}

static int32_t write_pcm(Sink *s, const float *stereo, uint32_t frames) {
    uint8_t bytes[PIECE * 2 * 4];
    if (s->bits == 32) {
        memcpy(bytes, stereo, frames * 8);
    } else {
        for (uint32_t i = 0; i < frames * 2; i++) {
            int32_t v = whole(s, stereo[i], i % 2);
            for (uint32_t b = 0; b < s->bits / 8; b++) bytes[i * (s->bits / 8) + b] = (uint8_t)((uint32_t)v >> (8 * b));
        }
    }
    AudioBufferList list = {1, {{2, frames * s->bits / 4, bytes}}};
    OSStatus st = ExtAudioFileWrite(s->file, frames, &list);
    if (st != noErr) daw_log("error", "export.write", st, s->partial);
    return st;
}

static int32_t put_mp3(Sink *s, const uint8_t *bytes, int n) {
    if (n < 0) {
        daw_log("error", "mp3.encode", n, s->partial);
        return DAW_ERR_NO_ENCODER;
    }
    errno = 0;
    return fwrite(bytes, 1, (size_t)n, s->mp3) == (size_t)n ? 0 : file_error("mp3.write", s->partial);
}

static int32_t encode(Sink *s, const float *stereo, uint32_t frames) {
    int32_t st = 0;
    for (uint32_t done = 0; st == 0 && done < frames;) {
        uint32_t n = frames - done < PIECE ? frames - done : PIECE;
        if (s->mp3) {
            uint8_t bytes[PIECE * 5 / 4 + 7200]; // as much as lame.h says it may take
            st = put_mp3(s, bytes, lame()->encode(s->lame, stereo + 2 * done, (int)n, bytes, sizeof bytes));
        } else {
            st = write_pcm(s, stereo + 2 * done, n);
        }
        done += n;
    }
    return st;
}

int32_t sink_write(Sink *s, const float *stereo, uint32_t frames) {
    if (!s->convert) return encode(s, stereo, frames);
    float out[2 * (3 * PIECE + 1)]; // at most twice as many, and one
    int32_t st = 0;
    for (uint32_t done = 0; st == 0 && done < frames;) {
        uint32_t n = frames - done < PIECE ? frames - done : PIECE;
        st = encode(s, out, convert_run(s->convert, stereo + 2 * done, n, out));
        done += n;
    }
    return st;
}

static int32_t finish_convert(Sink *s) {
    float out[2 * (3 * PIECE + 1)];
    int32_t st = 0;
    for (uint32_t n = 1; st == 0 && (n = convert_end(s->convert, PIECE, out)) > 0;) st = encode(s, out, n);
    return st;
}

static int32_t finish_mp3(Sink *s) {
    uint8_t bytes[7200];
    int32_t st = put_mp3(s, bytes, lame()->flush(s->lame, bytes, sizeof bytes));
    // The first frame was left empty for the lengths and delays players need.
    size_t n = st == 0 ? lame()->tag(s->lame, bytes, sizeof bytes) : 0;
    if (n > 0 && n <= sizeof bytes) {
        errno = 0;
        st = fseek(s->mp3, 0, SEEK_SET) == 0 ? put_mp3(s, bytes, (int)n) : file_error("mp3.tag", s->partial);
    }
    errno = 0;
    if (fclose(s->mp3) != 0 && st == 0) st = file_error("mp3.close", s->partial);
    s->mp3 = NULL;
    return st;
}

int32_t sink_finish(Sink *s) {
    int32_t held = s->convert ? finish_convert(s) : 0;
    if (held != 0) return held;
    if (s->mp3) return finish_mp3(s);
    OSStatus st = ExtAudioFileDispose(s->file);
    s->file = NULL;
    if (st != noErr) daw_log("error", "export.close", st, s->partial);
    return st;
}

int32_t sink_commit(Sink *s) {
    if (rename(s->partial, s->path) != 0) return file_error("export.rename", s->path);
    s->committed = true;
    return 0;
}

void sink_free(Sink *s) {
    if (!s) return;
    convert_free(s->convert);
    if (s->file) {
        OSStatus st = ExtAudioFileDispose(s->file);
        if (st != noErr) daw_log("warn", "export.close", st, s->partial);
    }
    if (s->mp3 && fclose(s->mp3) != 0) file_error("mp3.close", s->partial);
    if (s->lame) lame()->close(s->lame);
    if (s->created && !s->committed && unlink(s->partial) != 0) file_error("export.delete", s->partial);
    free(s);
}
