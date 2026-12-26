// Drives `engine_render`: from the default output device, or from a timer thread without one.
//
// The system tells listeners, on threads of its own, when the device or its settings change. They only
// take a note. `output_watch`, on the main thread, then opens the device again, so nothing is rebuilt
// under the audio thread. As long as no device works the timer keeps the transport moving, silently, and
// opening one is tried again at growing intervals and whenever the list of devices changes. The timer
// also bridges the time until a device that was started asks for its first block, and then leaves to it.
#include "internal.h"
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// What listeners have noted. One change often comes as several, so they are left to settle.
enum { DIED = 1, OTHER_DEFAULT = 2, RATE = 4, BUFFER = 8, DEVICES = 16, WOKE = 32 };
#define SETTLE_MS 200
#define SILENT_MS 2000   // without a callback, and the device counts as lost
#define STARTING_MS 6000 // but wireless ones take their time over the first
#define PROVEN_MS 10000  // of working, and the next loss is retried at once
#define FIRST_WAIT_MS 1000
#define LONGEST_WAIT_MS 30000
#define NAP_MS 30000     // awake for this long after a warning of sleep: it never came

static AudioUnit unit;
static AudioDeviceID device; // the one `unit` plays to, and how it was set up when opened
static Float64 rate;
static UInt32 buffer;
static OSStatus status;
static pthread_t timer;
static _Atomic bool timer_on, timer_renders, device_here; // only one of the two may render
static _Atomic uint64_t device_calls;
static _Atomic uint64_t delay; // host ticks from the time stamps to the sound: they leave out what the converter and the stream take
static _Atomic AudioDeviceID clock_of; // the device whose clock renders, or kAudioObjectUnknown for the timer
static _Atomic uint32_t noted;
static _Atomic uint64_t noted_ms;
static bool started, asleep;
static uint64_t opened_ms, retry_ms, wait_ms, slept_ms, opened_calls, seen_calls, seen_ms;

static uint64_t now_ms(void) { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000; }

static OSStatus on_render(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                          UInt32 frames, AudioBufferList *io) {
    (void)ctx, (void)flags, (void)bus;
    uint64_t host = (ts->mFlags & kAudioTimeStampHostTimeValid ? ts->mHostTime : AudioGetCurrentHostTime()) + atomic_load_explicit(&delay, memory_order_relaxed);
    atomic_fetch_add_explicit(&device_calls, 1, memory_order_relaxed);
    if (atomic_load(&timer_renders)) { // until it has seen this, some milliseconds from now
        if (!atomic_exchange(&device_here, true)) buses_greet();
        if (io->mBuffers[0].mData) memset(io->mBuffers[0].mData, 0, io->mBuffers[0].mDataByteSize);
        return noErr;
    }
    if (!io->mBuffers[0].mData) daw_note(NOTE_RENDER, "warn", "output.render", kAudio_ParamError, "the device gave no buffer to fill");
    engine_render(io->mBuffers[0].mData, frames, host);
    return noErr;
}

static void *software_transport(void *ctx) {
    (void)ctx;
    buses_greet();
    uint64_t begun = AudioGetCurrentHostTime(), rendered = 0;
    while (atomic_load(&timer_on) && !atomic_load(&device_here)) {
        uint64_t now = AudioGetCurrentHostTime();
        uint64_t due = AudioConvertHostTimeToNanos(now - begun) * (DAW_SAMPLE_RATE / 1000) / 1000000;
        if (due > rendered) engine_render(NULL, (uint32_t)(due - rendered), now);
        rendered = due;
        usleep(10000);
    }
    atomic_store(&timer_renders, false);
    return NULL;
}

static void stop_timer(void) {
    if (atomic_exchange(&timer_on, false)) pthread_join(timer, NULL);
}

// Anew if it runs, since it may be about to leave for a device that is closed by now.
static void start_timer(void) {
    stop_timer();
    atomic_store(&device_here, false);
    atomic_store(&timer_renders, true);
    atomic_store(&timer_on, true);
    int err = pthread_create(&timer, NULL, software_transport, NULL);
    if (!err) return;
    atomic_store(&timer_on, false);
    atomic_store(&timer_renders, false);
    daw_log("error", "transport.timer", err, "no transport clock is available");
}

static void watch_soon(void *ctx) {
    (void)ctx;
    output_watch();
}

static void note(uint32_t what) {
    atomic_store(&noted_ms, now_ms());
    atomic_fetch_or(&noted, what);
    // Also without a poll, which a hidden or busy window may keep waiting.
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (SETTLE_MS + 20) * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), NULL, watch_soon);
}

// On a thread of the system's, an overload even on the one that serves the device.
static OSStatus on_change(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *what, void *ctx) {
    (void)object, (void)ctx;
    uint32_t seen = 0;
    for (UInt32 i = 0; i < count; i++) {
        switch (what[i].mSelector) {
        case kAudioDeviceProcessorOverload: diag_add(DIAG_OVERLOADS, 1); break;
        case kAudioHardwarePropertyDefaultOutputDevice: seen |= OTHER_DEFAULT; break;
        case kAudioHardwarePropertyDevices: seen |= DEVICES; break;
        case kAudioDevicePropertyDeviceIsAlive: seen |= DIED; break;
        case kAudioDevicePropertyNominalSampleRate: seen |= RATE; break;
        case kAudioDevicePropertyBufferFrameSize: seen |= BUFFER; break;
        }
    }
    if (seen) note(seen);
    return noErr;
}

static const AudioObjectPropertySelector of_system[] = {kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices, 0};
static const AudioObjectPropertySelector of_device[] = {kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate,
                                                        kAudioDevicePropertyBufferFrameSize, kAudioDeviceProcessorOverload, 0};

static AudioObjectPropertyAddress address(AudioObjectPropertySelector what) {
    return (AudioObjectPropertyAddress){what, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}

static void listen(AudioObjectID object, const AudioObjectPropertySelector *to, bool on) {
    for (; *to; to++) {
        AudioObjectPropertyAddress at = address(*to);
        OSStatus st = on ? AudioObjectAddPropertyListener(object, &at, on_change, NULL) : AudioObjectRemovePropertyListener(object, &at, on_change, NULL);
        // A device that is gone has no listeners to remove.
        if (st != noErr && (on || st != kAudioHardwareBadObjectError)) daw_log("warn", on ? "output.listen" : "output.unlisten", st, "");
    }
}

static OSStatus read_property(AudioObjectID object, AudioObjectPropertySelector what, void *out, UInt32 size) {
    AudioObjectPropertyAddress at = address(what);
    return AudioObjectGetPropertyData(object, &at, 0, NULL, &size, out);
}

// Frames of the device's own rate between a time stamp and the sound.
static uint32_t latency_of(AudioDeviceID of) {
    AudioObjectPropertyAddress at = {kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    AudioStreamID streams[16];
    UInt32 own = 0, more = 0, size = sizeof own;
    if (AudioObjectGetPropertyData(of, &at, 0, NULL, &size, &own) != noErr) own = 0;
    at.mSelector = kAudioDevicePropertyStreams;
    size = sizeof streams;
    if (AudioObjectGetPropertyData(of, &at, 0, NULL, &size, streams) != noErr || size < sizeof *streams) return own;
    return read_property(streams[0], kAudioStreamPropertyLatency, &more, sizeof more) == noErr ? own + more : own;
}

AudioDeviceID output_device(void) { return device; }

bool output_shares_clock(AudioDeviceID other) {
    AudioDeviceID mine = atomic_load(&clock_of);
    if (mine == kAudioObjectUnknown || atomic_load(&timer_renders)) return false;
    if (mine == other) return true;
    UInt32 a = 0, b = 0; // devices of one domain are locked to each other; 0 says nothing
    return read_property(mine, kAudioDevicePropertyClockDomain, &a, sizeof a) == noErr && read_property(other, kAudioDevicePropertyClockDomain, &b, sizeof b) == noErr && a != 0 && a == b;
}

static OSStatus default_device(AudioDeviceID *out) {
    *out = kAudioObjectUnknown;
    OSStatus st = read_property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice, out, sizeof *out);
    return st == noErr && *out == kAudioObjectUnknown ? kAudioHardwareBadDeviceError : st;
}

static void close_device(void) {
    if (!unit) return;
    listen(device, of_device, false);
    OSStatus st = AudioOutputUnitStop(unit);
    if (st != noErr) daw_log("warn", "output.stop", st, "");
    st = AudioComponentInstanceDispose(unit);
    if (st != noErr) daw_log("warn", "output.dispose", st, "");
    unit = NULL;
    device = kAudioObjectUnknown;
    atomic_store(&clock_of, kAudioObjectUnknown);
}

// Everything but starting it.
static OSStatus set_up(AudioDeviceID chosen) {
    AudioComponentDescription want = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &want);
    if (!comp) return kAudioUnitErr_FailedInitialization;
    OSStatus st = AudioComponentInstanceNew(comp, &unit);
    if (st != noErr) {
        unit = NULL;
        return st;
    }
    device = chosen;
    listen(device, of_device, true);
    if ((st = read_property(device, kAudioDevicePropertyNominalSampleRate, &rate, sizeof rate)) != noErr) return st;
    if ((st = read_property(device, kAudioDevicePropertyBufferFrameSize, &buffer, sizeof buffer)) != noErr) return st;
    atomic_store(&delay, rate > 0 ? AudioConvertNanosToHostTime((uint64_t)(latency_of(device) * 1e9 / rate)) : 0);
    atomic_store(&clock_of, device);
    AudioStreamBasicDescription fmt = {DAW_SAMPLE_RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
                                       8, 1, 8, 2, 32, 0};
    AURenderCallbackStruct cb = {on_render, NULL};
    // As much as the device can ask for at once, converted from its rate to ours.
    UInt32 most = rate > 0 ? (UInt32)(buffer * (DAW_SAMPLE_RATE / rate)) + 64 : 0;
    if (most < 4096) most = 4096;
    st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr) st = AudioUnitInitialize(unit);
    return st;
}

static void wait_longer(void) {
    wait_ms = wait_ms ? (wait_ms * 2 < LONGEST_WAIT_MS ? wait_ms * 2 : LONGEST_WAIT_MS) : FIRST_WAIT_MS;
    retry_ms = now_ms() + wait_ms;
}

// Opens the default device or leaves the timer running. Failing again the same way is not logged again.
static void open_device(const char *why) {
    OSStatus was = status;
    AudioDeviceID chosen;
    OSStatus st = default_device(&chosen);
    if (st == noErr) st = set_up(chosen);
    if (st == noErr) {
        start_timer();
        opened_calls = atomic_load(&device_calls);
        st = AudioOutputUnitStart(unit);
    }
    status = st;
    if (st != noErr) {
        close_device();
        start_timer();
        wait_longer();
        if (st != was) daw_log("warn", "output.start", st, "no output device: using the software transport (silent) and trying again");
        return;
    }
    opened_ms = now_ms();
    seen_ms = 0;
    char line[160];
    snprintf(line, sizeof line, "%s: 48000 Hz stereo on the default output device, which runs at %.0f Hz with %u frames", why, rate, buffer);
    daw_log("info", "output.start", 0, line);
}

int32_t output_start(void) {
    listen(kAudioObjectSystemObject, of_system, true);
    started = true;
    status = noErr;
    open_device("starting");
    return status;
}

void output_stop(void) {
    if (started) listen(kAudioObjectSystemObject, of_system, false);
    started = false;
    close_device();
    stop_timer();
}

// Why an open device has to be opened again, or NULL if what was noted makes no difference to it.
static const char *what_changed(uint32_t seen) {
    AudioDeviceID chosen;
    UInt32 alive = 1, frames = buffer;
    Float64 hz = rate;
    if (seen & DIED && (read_property(device, kAudioDevicePropertyDeviceIsAlive, &alive, sizeof alive) != noErr || !alive)) return "the device went away";
    if (seen & (OTHER_DEFAULT | DEVICES) && default_device(&chosen) == noErr && chosen != device) return "another default device";
    if (seen & RATE && read_property(device, kAudioDevicePropertyNominalSampleRate, &hz, sizeof hz) == noErr && hz != rate) return "another sample rate";
    if (seen & BUFFER && read_property(device, kAudioDevicePropertyBufferFrameSize, &frames, sizeof frames) == noErr && frames != buffer) return "another buffer size";
    return NULL;
}

static bool has_gone_quiet(uint64_t now) {
    uint64_t calls = atomic_load(&device_calls);
    if (calls != seen_calls || seen_ms == 0) {
        seen_calls = calls;
        seen_ms = now;
    }
    return now - seen_ms > (calls == opened_calls ? STARTING_MS : SILENT_MS);
}

void output_watch(void) {
    if (!started) return;
    uint64_t now = now_ms();
    if (asleep) {
        if (now - slept_ms > NAP_MS) output_wake();
        return;
    }
    uint32_t seen = atomic_load(&noted) && now - atomic_load(&noted_ms) >= SETTLE_MS ? atomic_exchange(&noted, 0) : 0;
    if (!unit) {
        if (!seen && now < retry_ms) return;
        diag_add(DIAG_RESTARTS, 1);
        open_device(seen & WOKE ? "awake again" : "trying again");
        return;
    }
    if (wait_ms && now - opened_ms > PROVEN_MS) wait_ms = 0;
    if (has_gone_quiet(now)) {
        status = kAudioHardwareNotRunningError;
        daw_log("warn", "output.watch", status, "the device stopped asking for audio: using the software transport (silent) and trying again");
        close_device();
        start_timer();
        wait_longer();
        return;
    }
    const char *why = seen ? what_changed(seen) : NULL;
    if (!why) return;
    close_device();
    diag_add(DIAG_RESTARTS, 1);
    open_device(why);
}

// Nothing is heard until it wakes up, so the transport stops instead of losing its place.
void output_sleep(void) {
    if (!started || asleep) return;
    asleep = true;
    slept_ms = now_ms();
    engine_interrupt();
    daw_log("info", "output.sleep", 0, "the device is let go until the computer wakes up");
    close_device();
    start_timer();
}

void output_wake(void) {
    if (!started || !asleep) return;
    asleep = false;
    wait_ms = 0;
    note(WOKE);
}

int32_t output_status(void) { return status; }
