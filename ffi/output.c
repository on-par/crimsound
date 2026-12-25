// Drives `engine_render`: from the default output device, or from a timer thread without one.
#include "internal.h"
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static AudioUnit unit;
static OSStatus status;
static pthread_t timer;
static _Atomic bool timer_on;

static OSStatus on_render(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                          UInt32 frames, AudioBufferList *io) {
    (void)ctx, (void)flags, (void)bus;
    uint64_t host = ts->mFlags & kAudioTimeStampHostTimeValid ? ts->mHostTime : AudioGetCurrentHostTime();
    if (!io->mBuffers[0].mData) daw_note(NOTE_RENDER, "warn", "output.render", kAudio_ParamError, "the device gave no buffer to fill");
    engine_render(io->mBuffers[0].mData, frames, host);
    return noErr;
}

static void *software_transport(void *ctx) {
    (void)ctx;
    uint64_t begun = AudioGetCurrentHostTime(), rendered = 0;
    while (atomic_load(&timer_on)) {
        uint64_t now = AudioGetCurrentHostTime();
        uint64_t due = AudioConvertHostTimeToNanos(now - begun) * (DAW_SAMPLE_RATE / 1000) / 1000000;
        if (due > rendered) engine_render(NULL, (uint32_t)(due - rendered), now);
        rendered = due;
        usleep(10000);
    }
    return NULL;
}

static void start_timer(void) {
    atomic_store(&timer_on, true);
    int err = pthread_create(&timer, NULL, software_transport, NULL);
    if (err) {
        atomic_store(&timer_on, false);
        daw_log("error", "transport.timer", err, "no transport clock is available");
    } else {
        daw_log("warn", "transport.timer", status, "no output device: using the software transport (silent)");
    }
}

static OSStatus open_device(void) {
    AudioObjectPropertyAddress at = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof device;
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, 0, NULL, &size, &device);
    if (st != noErr) return st;
    if (device == kAudioObjectUnknown) return kAudioHardwareBadDeviceError;

    AudioComponentDescription want = {kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                      kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &want);
    if (!comp) return kAudioUnitErr_FailedInitialization;
    if ((st = AudioComponentInstanceNew(comp, &unit)) != noErr) return st;
    AudioStreamBasicDescription fmt = {DAW_SAMPLE_RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
                                       8, 1, 8, 2, 32, 0};
    AURenderCallbackStruct cb = {on_render, NULL};
    st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr) st = AudioUnitInitialize(unit);
    if (st == noErr) st = AudioOutputUnitStart(unit);
    return st;
}

static void close_device(void) {
    if (!unit) return;
    OSStatus st = AudioOutputUnitStop(unit);
    if (st != noErr) daw_log("warn", "output.stop", st, "");
    st = AudioComponentInstanceDispose(unit);
    if (st != noErr) daw_log("warn", "output.dispose", st, "");
    unit = NULL;
}

int32_t output_start(void) {
    status = open_device();
    if (status == noErr) {
        daw_log("info", "output.start", 0, "48000 Hz stereo on the default output device");
    } else {
        daw_log("warn", "output.start", status, "default output device did not start");
        close_device();
        start_timer();
    }
    return status;
}

void output_stop(void) {
    close_device();
    if (atomic_exchange(&timer_on, false)) pthread_join(timer, NULL);
}

void output_watch(void) {
    static uint64_t seen_calls, seen_at;
    if (!unit) return;
    uint64_t now = AudioGetCurrentHostTime(), calls = engine_callbacks();
    if (calls != seen_calls || seen_at == 0) {
        seen_calls = calls;
        seen_at = now;
    } else if (AudioConvertHostTimeToNanos(now - seen_at) > 2000000000ull) {
        status = kAudioHardwareNotRunningError;
        daw_log("warn", "output.watch", status, "output device stopped asking for audio");
        close_device();
        start_timer();
    }
}

int32_t output_status(void) { return status; }
