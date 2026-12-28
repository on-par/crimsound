// Writes a copy of a file that lasts longer or shorter, sounds higher or lower, is louder or softer or plays backwards,
// for clips that follow the tempo, are transposed, normalized or reversed. One at a time, on a thread of its own; the rest belongs to the main thread.
#include "mac.h"
#include <AudioToolbox/AudioToolbox.h>
#include <dispatch/dispatch.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// The unit writes this many frames at a time and reads the nearest whole number for them, so a rate in between would drift
// off the beat, by a fifth of a second over a song. It is told a whole number each time, now one more, now one less.
enum { HOP = 512 };

typedef struct {
    char from[PATH_MAX], to[PATH_MAX], part[PATH_MAX];
    uint64_t frames;
    double hz;    // the engine's rate when it was asked for, which is that of the copy, and what `frames` are in
    double rate;  // how much faster it goes
    float cents, gain;
    bool reversed, sharp;
    uint64_t *bends, *anchors; // of one allocation
    size_t bend_count, anchor_count;
} Job;

typedef struct {
    ExtAudioFileRef file;
    uint32_t channels;
    float *room; // interleaved
    OSStatus failed;
    float gain;
    // Read backwards: `left` frames of the file are still to come, and `held` of `turn` before those.
    bool reversed;
    uint64_t left;
    float *turn;
    uint32_t held;
} Input;

enum { TURN = 65536 };

// The next frames of the file, interleaved, at the job's gain. Returns how many: fewer only at its end.
static UInt32 pull(Input *in, float *to, UInt32 frames) {
    UInt32 done = 0, n = in->channels;
    while (!in->failed && done < frames) {
        if (!in->reversed) {
            UInt32 got = frames - done;
            AudioBufferList list = {1, {{n, got * 4 * n, to + done * n}}};
            in->failed = ExtAudioFileRead(in->file, &got, &list);
            if (in->failed || !got) break;
            done += got;
            continue;
        }
        if (!in->held) {
            if (!in->left) break;
            UInt32 want = in->left < TURN ? (UInt32)in->left : TURN;
            in->failed = ExtAudioFileSeek(in->file, (SInt64)(in->left - want));
            while (!in->failed && in->held < want) {
                UInt32 got = want - in->held;
                AudioBufferList list = {1, {{n, got * 4 * n, in->turn + in->held * n}}};
                in->failed = ExtAudioFileRead(in->file, &got, &list);
                if (!in->failed && !got) in->failed = kAudioFileEndOfFileError;
                in->held += got;
            }
            if (in->failed) break;
            in->left -= want;
        }
        for (; in->held && done < frames; done++) {
            in->held--;
            memcpy(to + done * n, in->turn + in->held * n, 4 * n);
        }
    }
    for (UInt32 i = 0; i < done * n; i++) to[i] *= in->gain;
    return done;
}

// DAW_SHAPE_*, or a status below 0.
static _Atomic int32_t state = DAW_SHAPE_IDLE;

static AudioStreamBasicDescription format(double hz, uint32_t channels, bool planar) {
    return (AudioStreamBasicDescription){
        .mSampleRate = hz,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | (planar ? kAudioFormatFlagIsNonInterleaved : 0),
        .mBytesPerPacket = 4 * (planar ? 1 : channels),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 4 * (planar ? 1 : channels),
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32,
    };
}

// What the unit wants next. After the end of the file that is silence.
static OSStatus feed(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *at, UInt32 bus, UInt32 frames, AudioBufferList *out) {
    (void)flags, (void)at, (void)bus;
    Input *in = ref;
    for (UInt32 done = 0; done < frames;) {
        UInt32 n = frames - done < HOP ? frames - done : HOP, got = pull(in, in->room, n);
        for (UInt32 c = 0; c < out->mNumberBuffers; c++) {
            float *to = (float *)out->mBuffers[c].mData + done;
            for (UInt32 f = 0; f < n; f++) to[f] = f < got ? in->room[f * in->channels + c] : 0;
        }
        done += n;
    }
    return noErr;
}

static OSStatus open_unit(AudioUnit *unit, Input *in, const Job *job) {
    AudioComponentDescription want = {kAudioUnitType_FormatConverter, kAudioUnitSubType_NewTimePitch, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent found = AudioComponentFindNext(NULL, &want);
    OSStatus st = found ? AudioComponentInstanceNew(found, unit) : DAW_ERR_NO_PLUGIN;
    AudioStreamBasicDescription fmt = format(job->hz, in->channels, true);
    AURenderCallbackStruct from = {feed, in};
    UInt32 most = HOP;
    if (!st) st = AudioUnitSetProperty(*unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (!st) st = AudioUnitSetProperty(*unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof fmt);
    if (!st) st = AudioUnitSetProperty(*unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (!st) st = AudioUnitSetProperty(*unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &from, sizeof from);
    if (!st) st = AudioUnitSetParameter(*unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, (float)job->rate, 0);
    if (!st) st = AudioUnitSetParameter(*unit, kNewTimePitchParam_Pitch, kAudioUnitScope_Global, 0, job->cents, 0);
    // Not every system has it, and it works without.
    if (!st) (void)AudioUnitSetParameter(*unit, kNewTimePitchParam_EnableTransientPreservation, kAudioUnitScope_Global, 0, 1, 0);
    if (!st) st = AudioUnitInitialize(*unit);
    return st;
}

OSStatus shape_open(const char *path, double hz, ExtAudioFileRef *file, uint32_t *channels) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    AudioStreamBasicDescription src = {0};
    UInt32 size = sizeof src;
    OSStatus st = url ? ExtAudioFileOpenURL(url, file) : kAudio_ParamError;
    if (url) CFRelease(url);
    if (!st) st = ExtAudioFileGetProperty(*file, kExtAudioFileProperty_FileDataFormat, &size, &src);
    *channels = src.mChannelsPerFrame > 1 ? 2 : 1;
    AudioStreamBasicDescription fmt = format(hz, *channels, false);
    if (!st) st = ExtAudioFileSetProperty(*file, kExtAudioFileProperty_ClientDataFormat, sizeof fmt, &fmt);
    return st;
}

// A copy that lasts as long and sounds as high needs no unit, and has every sample of the file.
static OSStatus copy_file(Input *in, uint64_t frames, ExtAudioFileRef out) {
    OSStatus st = 0;
    for (uint64_t written = 0; !st && written < frames;) {
        UInt32 n = frames - written < HOP ? (UInt32)(frames - written) : HOP, got = pull(in, in->room, n);
        if (in->failed) return in->failed;
        memset(in->room + got * in->channels, 0, (size_t)(n - got) * 4 * in->channels);
        AudioBufferList list = {1, {{in->channels, n * 4 * in->channels, in->room}}};
        st = ExtAudioFileWrite(out, n, &list);
        written += n;
    }
    return st;
}

static OSStatus shape_file(const Job *job) {
    Input in = {.gain = job->gain, .reversed = job->reversed};
    bool plain = job->rate == 1 && job->cents == 0;
    AudioUnit unit = NULL;
    ExtAudioFileRef out = NULL;
    OSStatus st = shape_open(job->from, job->hz, &in.file, &in.channels);
    AudioStreamBasicDescription fmt = format(job->hz, in.channels, false);
    float *planes = calloc(HOP * 2, sizeof *planes), *woven = calloc(HOP * 2, sizeof *woven);
    in.room = calloc(HOP * 2, sizeof *in.room);
    if (job->reversed) in.turn = malloc(TURN * 2 * sizeof *in.turn);
    if (!st && (!planes || !woven || !in.room || (job->reversed && !in.turn))) st = DAW_ERR_NO_MEMORY;
    SInt64 whole = 0;
    UInt32 whole_size = sizeof whole;
    if (!st) st = ExtAudioFileGetProperty(in.file, kExtAudioFileProperty_FileLengthFrames, &whole_size, &whole);
    in.left = whole > 0 ? (uint64_t)whole : 0;
    if (!st && !plain) st = open_unit(&unit, &in, job);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)job->part, (CFIndex)strlen(job->part), false);
    if (!st) st = ExtAudioFileCreateWithURL(url, kAudioFileWAVEType, &fmt, NULL, kAudioFileFlags_EraseFile, &out);
    if (url) CFRelease(url);
    Float64 late = 0;
    UInt32 size = sizeof late;
    if (!st && plain) st = copy_file(&in, job->frames, out);
    if (!st && !plain) st = AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &late, &size);
    // Measured with clicks: slower than the original it is early beyond what it says, by 9 ms for each time the length.
    int64_t early = llround((1 / job->rate - 1) * 426 * job->hz / DAW_SAMPLE_RATE), lag = llround(late * job->hz);
    uint64_t skip = lag > early ? (uint64_t)(lag - early) : 0, written = 0;
    AudioTimeStamp at = {.mFlags = kAudioTimeStampSampleTimeValid};
    double due = 0; // what it should have read
    while (!st && !plain && written < job->frames) {
        double was = round(due);
        due += HOP * job->rate;
        st = AudioUnitSetParameter(unit, kNewTimePitchParam_Rate, kAudioUnitScope_Global, 0, (float)((round(due) - was) / HOP), 0);
        if (st) break;
        struct { AudioBufferList list; AudioBuffer second; } room = {{in.channels, {{1, HOP * 4, planes}}}, {1, HOP * 4, planes + HOP}};
        AudioUnitRenderActionFlags flags = 0;
        st = AudioUnitRender(unit, &flags, &at, 0, HOP, &room.list);
        if (!st) st = in.failed;
        if (st) break;
        at.mSampleTime += HOP;
        uint32_t from = skip < HOP ? (uint32_t)skip : HOP;
        skip -= from;
        uint64_t left = job->frames - written;
        uint32_t n = HOP - from < left ? HOP - from : (uint32_t)left;
        for (uint32_t c = 0; c < in.channels; c++) {
            const float *plane = room.list.mBuffers[c].mData;
            for (uint32_t f = 0; f < n; f++) woven[f * in.channels + c] = plane[from + f];
        }
        AudioBufferList list = {1, {{in.channels, n * 4 * in.channels, woven}}};
        if (n) st = ExtAudioFileWrite(out, n, &list);
        written += n;
    }
    if (unit) AudioComponentInstanceDispose(unit);
    if (in.file) ExtAudioFileDispose(in.file);
    if (out) {
        OSStatus closed = ExtAudioFileDispose(out);
        if (!st) st = closed;
        // Under its name there is never half a file.
        if (!st && rename(job->part, job->to)) st = kAudioFileUnspecifiedError;
        if (st) unlink(job->part);
    }
    free(planes), free(woven), free(in.room), free(in.turn);
    return st;
}

// For sounds.c, on a thread of its own: beside a copy that is being made for a clip it is another job.
OSStatus shape_stretch(const char *from, const char *to, uint64_t frames, double hz, double stretch) {
    Job job = {.hz = hz, .frames = frames, .rate = 1 / stretch, .gain = 1};
    if (snprintf(job.from, sizeof job.from, "%s", from) >= (int)sizeof job.from || snprintf(job.to, sizeof job.to, "%s", to) >= (int)sizeof job.to ||
        snprintf(job.part, sizeof job.part, "%s.part", to) >= (int)sizeof job.part) return DAW_ERR_LIMIT;
    return shape_file(&job);
}

// Bends first, and then transposes what came of it.
static OSStatus run(const Job *job) {
    if (!job->bend_count) return shape_file(job);
    Job rest = *job;
    if (snprintf(rest.from, sizeof rest.from, "%s.bent", job->to) >= (int)sizeof rest.from) return DAW_ERR_LIMIT;
    DawBend bend = {.hz = job->hz, .from = job->from, .to = rest.from, .bends = job->bends, .bend_count = job->bend_count, .anchors = job->anchors, .anchor_count = job->anchor_count, .gain = job->gain, .reversed = job->reversed, .sharp = job->sharp};
    OSStatus st = bend_file(&bend);
    rest.rate = rest.gain = 1;
    rest.reversed = false;
    if (!st && job->cents != 0) st = shape_file(&rest);
    else if (!st && rename(rest.from, job->to)) st = kAudioFileUnspecifiedError;
    (void)unlink(rest.from);
    return st;
}

int32_t daw_shape_start(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len, uint64_t frames, double stretch, double semitones, double gain, uint32_t reversed, const uint64_t *bends, size_t bend_count, const uint64_t *anchors, size_t anchor_count, uint32_t sharp) {
    if (atomic_load(&state) != DAW_SHAPE_IDLE) return DAW_ERR_BUSY;
    if (!from_len || !to_len || from_len >= PATH_MAX || to_len + 6 >= PATH_MAX || !frames || !(stretch > 0)) return DAW_ERR_LIMIT;
    if (bend_count % 2 || (bend_count && bend_count < 4)) return DAW_ERR_LIMIT;
    for (size_t i = 0; i < bend_count; i++) if (i < 2 ? bends[i] != 0 : bends[i] <= bends[i - 2]) return DAW_ERR_LIMIT;
    if (bend_count && bends[bend_count - 1] != frames) return DAW_ERR_LIMIT;
    Job *job = calloc(1, sizeof *job);
    uint64_t *lists = malloc((bend_count + anchor_count + 1) * sizeof *lists);
    if (!job || !lists) {
        free(job), free(lists);
        return DAW_ERR_NO_MEMORY;
    }
    job->bends = lists;
    job->anchors = lists + bend_count;
    job->bend_count = bend_count / 2;
    job->anchor_count = anchor_count;
    if (bend_count) memcpy(job->bends, bends, bend_count * sizeof *bends);
    if (anchor_count) memcpy(job->anchors, anchors, anchor_count * sizeof *anchors);
    job->sharp = sharp != 0;
    memcpy(job->from, from, from_len);
    memcpy(job->to, to, to_len);
    snprintf(job->part, sizeof job->part, "%s.part", job->to);
    job->frames = frames;
    job->hz = engine_rate();
    job->rate = 1 / stretch;
    job->cents = (float)(semitones * 100);
    job->gain = (float)gain;
    job->reversed = reversed != 0;
    atomic_store(&state, DAW_SHAPE_RUNNING);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int32_t st = run(job);
        free(job->bends), free(job);
        atomic_store(&state, st ? (st < 0 ? st : -st) : DAW_SHAPE_DONE);
    });
    return 0;
}

int32_t daw_shape_poll(void) {
    int32_t now = atomic_load(&state);
    if (now != DAW_SHAPE_RUNNING && now != DAW_SHAPE_IDLE) atomic_store(&state, DAW_SHAPE_IDLE);
    if (now < 0) daw_log("error", "shape.file", now, "a clip was not stretched or transposed");
    return now;
}
