// Microphone / interface input: an AudioQueue that meters while open and fills a take while recording.
#include "internal.h"
#import <AVFoundation/AVFoundation.h>
#include <CoreAudio/HostTime.h>
#include <stdlib.h>
#include <unistd.h>

#define QUEUE_FRAMES 960
#define QUEUE_BUFFERS 4
#define MAX_TAKE_FRAMES (30ull * 60 * DAW_SAMPLE_RATE)

// macOS ends a process that asks for the microphone without a usage string, and a bare executable
// has no bundle to hold one, so the Info.plist is linked into the binary.
__attribute__((used, section("__TEXT,__info_plist"))) static const char info_plist[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>dev.blood.daw</string>"
    "<key>CFBundleName</key><string>CrimSound</string>"
    "<key>NSMicrophoneUsageDescription</key><string>CrimSound records your microphone or audio interface onto a track.</string>"
    "</dict></plist>";

static AudioQueueRef queue;
// The queue's thread never waits: it announces that it is writing, then looks whether there is a
// take. The UI thread takes the take away, then waits for a write that had already begun.
static _Atomic(float *) take;
static _Atomic bool writing;
static bool take_started; // queue's thread, and the UI thread while there is no take
static _Atomic uint64_t take_frames;
static _Atomic bool take_open;

// Lines the first captured sample up with the timeline: input heard before the take began is
// skipped, and the gap up to a later first buffer stays silent (`take` is zero-filled).
static uint32_t align_first_buffer(const AudioTimeStamp *ts, uint32_t frames) {
    uint64_t heard = engine_roll_host_time();
    if (!(ts->mFlags & kAudioTimeStampHostTimeValid)) {
        daw_note(NOTE_INPUT, "warn", "record.align", 0, "input has no host time: take is not latency compensated");
        return 0;
    }
    if (ts->mHostTime >= heard) {
        uint64_t gap = AudioConvertHostTimeToNanos(ts->mHostTime - heard) * (DAW_SAMPLE_RATE / 1000) / 1000000;
        atomic_store(&take_frames, gap < DAW_SAMPLE_RATE ? gap : 0);
        return 0;
    }
    uint64_t early = AudioConvertHostTimeToNanos(heard - ts->mHostTime) * (DAW_SAMPLE_RATE / 1000) / 1000000;
    return early < frames ? (uint32_t)early : frames;
}

static void capture(const float *in, uint32_t frames, const AudioTimeStamp *ts) {
    atomic_store(&writing, true);
    float *to = atomic_load(&take);
    if (to && engine_recording() && engine_roll_host_time() != 0) {
        uint32_t skip = 0;
        if (!take_started) {
            skip = align_first_buffer(ts, frames);
            take_started = skip < frames;
        }
        uint64_t at = atomic_load(&take_frames);
        uint64_t n = frames - skip, room = MAX_TAKE_FRAMES - at;
        if (n > room) {
            if (room) daw_note(NOTE_INPUT, "warn", "record.capture", DAW_ERR_LIMIT, "take reached 30 minutes: capture stopped");
            n = room;
        }
        memcpy(to + at, in + skip, n * sizeof *in);
        atomic_store(&take_frames, at + n);
    }
    atomic_store(&writing, false);
}

static void on_input(void *ctx, AudioQueueRef q, AudioQueueBufferRef buf, const AudioTimeStamp *ts, UInt32 packets,
                     const AudioStreamPacketDescription *desc) {
    (void)ctx, (void)packets, (void)desc;
    uint32_t frames = buf->mAudioDataByteSize / sizeof(float);
    if (frames) {
        buses_add_levels(DAW_METER_INPUT, buf->mAudioData, buf->mAudioData, frames);
        capture(buf->mAudioData, frames, ts);
    }
    OSStatus st = AudioQueueEnqueueBuffer(q, buf, 0, NULL);
    if (st != noErr && st != kAudioQueueErr_EnqueueDuringReset) daw_note(NOTE_INPUT, "warn", "input.enqueue", st, "");
}

static int32_t check_permission(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
    case AVAuthorizationStatusAuthorized: return 0;
    case AVAuthorizationStatusNotDetermined:
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            daw_log(ok ? "info" : "warn", "input.permission", ok ? 0 : DAW_ERR_MIC_DENIED, ok ? "granted" : "refused");
        }];
        daw_log("info", "input.permission", DAW_ERR_MIC_PENDING, "asked for microphone access");
        return DAW_ERR_MIC_PENDING;
    default:
        daw_log("warn", "input.permission", DAW_ERR_MIC_DENIED, "allow it in System Settings > Privacy & Security > Microphone");
        return DAW_ERR_MIC_DENIED;
    }
}

static OSStatus open_queue(void) {
    AudioObjectPropertyAddress at = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof device;
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, 0, NULL, &size, &device);
    if (st != noErr) return st;
    if (device == kAudioObjectUnknown) return kAudioHardwareBadDeviceError;

    AudioStreamBasicDescription fmt = {DAW_SAMPLE_RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
                                       4, 1, 4, 1, 32, 0};
    st = AudioQueueNewInput(&fmt, on_input, NULL, NULL, NULL, 0, &queue);
    for (int i = 0; st == noErr && i < QUEUE_BUFFERS; i++) {
        AudioQueueBufferRef buf;
        st = AudioQueueAllocateBuffer(queue, QUEUE_FRAMES * sizeof(float), &buf);
        if (st == noErr) st = AudioQueueEnqueueBuffer(queue, buf, 0, NULL);
    }
    if (st == noErr) st = AudioQueueStart(queue, NULL);
    return st;
}

bool input_is_open(void) { return queue != NULL; }
bool input_take_open(void) { return atomic_load(&take_open); }
uint64_t input_take_frames(void) { return atomic_load(&take_frames); }

int32_t daw_audio_input_open(void) {
    if (queue) return 0;
    int32_t st = check_permission();
    if (st != 0) return st;
    st = open_queue();
    if (st == noErr) {
        daw_log("info", "input.start", 0, "48000 Hz mono from the default input device");
    } else {
        daw_log("warn", "input.start", st, "no usable input device: recording is unavailable");
        daw_audio_input_close();
    }
    return st;
}

void daw_audio_input_close(void) {
    if (!queue) return;
    OSStatus st = AudioQueueDispose(queue, true);
    if (st != noErr) daw_log("warn", "input.dispose", st, "");
    queue = NULL;
}

int32_t daw_audio_record_start(void) {
    if (atomic_load(&take)) {
        daw_log("warn", "record.start", DAW_ERR_BUSY, "already recording");
        return DAW_ERR_BUSY;
    }
    int32_t st = daw_audio_input_open();
    if (st != 0) return st;
    // Zero pages are only backed once written, so the 30 minute ceiling costs nothing up front.
    float *fresh = calloc(MAX_TAKE_FRAMES, sizeof(float));
    if (!fresh) {
        daw_log("error", "record.start", DAW_ERR_NO_MEMORY, "no room for a take");
        return DAW_ERR_NO_MEMORY;
    }
    take_started = false;
    atomic_store(&take_frames, 0);
    atomic_store(&take, fresh);
    atomic_store(&take_open, true);
    engine_begin_take(true);
    daw_log("info", "record.start", 0, "rolling");
    return 0;
}

int32_t daw_audio_record_stop(const uint8_t *path, size_t path_len, DawClip *out) {
    engine_end_take();
    atomic_store(&take_open, false);
    float *samples = atomic_exchange(&take, NULL);
    while (atomic_load(&writing)) usleep(100);
    uint64_t frames = atomic_exchange(&take_frames, 0);
    if (!samples || frames == 0) {
        free(samples);
        daw_log("warn", "record.stop", DAW_ERR_EMPTY_TAKE, "nothing was captured");
        return DAW_ERR_EMPTY_TAKE;
    }
    float *fitted = realloc(samples, frames * sizeof(float));
    if (fitted) samples = fitted;
    // A failed write is reported, but the take is kept, so it can still be heard.
    int32_t written = wav_write(path, path_len, samples, frames, 1);
    int32_t st = clips_add(engine_roll_frame(), samples, frames, 1, out);
    if (st != 0) {
        free(samples);
        return st;
    }
    daw_log("info", "record.stop", written, "take captured");
    return written;
}

void daw_audio_record_cancel(void) {
    engine_end_take();
    atomic_store(&take_open, false);
    float *samples = atomic_exchange(&take, NULL);
    while (atomic_load(&writing)) usleep(100);
    atomic_store(&take_frames, 0);
    free(samples);
    daw_log("info", "record.cancel", 0, "nothing was kept");
}

uint64_t daw_audio_take_peaks(uint64_t first_bin, float *out, size_t cap) {
    const float *from = atomic_load(&take);
    if (!from) return 0;
    uint64_t bins = atomic_load(&take_frames) / DAW_PEAK_FRAMES, n = 0;
    for (; first_bin + n < bins && n < cap; n++)
        out[n] = clips_abs_peak(from + (first_bin + n) * DAW_PEAK_FRAMES, DAW_PEAK_FRAMES);
    return n;
}
