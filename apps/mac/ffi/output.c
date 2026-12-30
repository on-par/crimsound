// Drives `engine_render`: from the chosen output device, or from a timer thread without one.
//
// The device is chosen by name, or it is the system's default, which also stands in while the chosen one is not
// connected.
//
// The system tells listeners, on threads of its own, when the device or its settings change. They only
// take a note. `output_watch`, on the main thread, then opens the device again, so nothing is rebuilt
// under the audio thread. As long as no device works the timer keeps the transport moving, silently, and
// opening one is tried again at growing intervals and whenever the list of devices changes. The timer
// also bridges the time until a device that was started asks for its first block, and then leaves to it.
#include "mac.h"
#include <CoreAudio/CoreAudio.h>
#include <CoreAudio/HostTime.h>
#include <dispatch/dispatch.h>
#include <os/workgroup.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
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
#define MOST_DEVICES 64
#define MOST_CHANNELS DAW_OUTS
#define NAP_MS 30000     // awake for this long after a warning of sleep: it never came

typedef struct {
    AudioDeviceID device;
    uint32_t channels;
    char name[256];
} Found;

// Main thread only, as is everything here that is not atomic.
static Found found[MOST_DEVICES];
static uint32_t found_count, setup;
static char chosen[256]; // by name, or empty for the system's default
static uint32_t chosen_first; // the channel of it that gets the left side, from 0

static AudioUnit unit;
static AudioDeviceID device; // the one `unit` plays to, and how it was set up when opened
static int32_t first; // its channel for the left side, or -1 if that is left to the system
static uint32_t there, channels = 2, left_at, right_at = 1; // how many the device has, how many `unit` is given, and which of them are the master's
static Float64 rate;
static UInt32 buffer;
static UInt32 wanted, was_buffer; // frames at a time as chosen, 0 to leave them, and what the device had before
static float latency_ms;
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
    engine_render_wide(io->mBuffers[0].mData, channels, left_at, right_at, frames, host);
    return noErr;
}

static void *software_transport(void *ctx) {
    (void)ctx;
    buses_greet();
    uint64_t begun = AudioGetCurrentHostTime(), rendered = 0;
    while (atomic_load(&timer_on) && !atomic_load(&device_here)) {
        uint64_t now = AudioGetCurrentHostTime();
        uint64_t ns = AudioConvertHostTimeToNanos(now - begun), hz = (uint64_t)engine_rate();
        uint64_t due = ns / 1000000000 * hz + ns % 1000000000 * hz / 1000000000;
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

// How many frames at a time the device can be asked for.
static void frames_of(AudioDeviceID of, uint32_t *least, uint32_t *most) {
    AudioValueRange range = {0, 0};
    if (read_property(of, kAudioDevicePropertyBufferFrameSizeRange, &range, sizeof range) != noErr) range = (AudioValueRange){0, 0};
    *least = (uint32_t)range.mMinimum;
    *most = (uint32_t)range.mMaximum;
}

static OSStatus set_frames(AudioDeviceID of, UInt32 frames) {
    AudioObjectPropertyAddress at = address(kAudioDevicePropertyBufferFrameSize);
    return AudioObjectSetPropertyData(of, &at, 0, NULL, sizeof frames, &frames);
}

// Asks the device for the chosen buffer. One that refuses keeps its own, which still plays.
static OSStatus take_frames(void) {
    OSStatus st = read_property(device, kAudioDevicePropertyBufferFrameSize, &buffer, sizeof buffer);
    if (st != noErr || !wanted) return st;
    uint32_t least, most, want = wanted;
    frames_of(device, &least, &most);
    if (want < least) want = least;
    if (most && want > most) want = most;
    if (want == buffer) return noErr;
    UInt32 had = buffer;
    if ((st = set_frames(device, want)) != noErr) {
        daw_log("warn", "output.frames", st, "the device keeps its own buffer size");
        return noErr;
    }
    was_buffer = had;
    return read_property(device, kAudioDevicePropertyBufferFrameSize, &buffer, sizeof buffer);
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

static uint32_t channels_of(AudioDeviceID of) {
    AudioObjectPropertyAddress at = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(of, &at, 0, NULL, &size) != noErr || size < sizeof(UInt32)) return 0;
    AudioBufferList *list = calloc(1, size > sizeof *list ? size : sizeof *list);
    uint32_t channels = 0;
    if (list && AudioObjectGetPropertyData(of, &at, 0, NULL, &size, list) == noErr)
        for (UInt32 b = 0; b < list->mNumberBuffers; b++) channels += list->mBuffers[b].mNumberChannels;
    free(list);
    return channels < MOST_CHANNELS ? channels : MOST_CHANNELS;
}

static void find_devices(void) {
    AudioObjectPropertyAddress at = address(kAudioHardwarePropertyDevices);
    AudioDeviceID all[256];
    UInt32 size = sizeof all;
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, 0, NULL, &size, all);
    if (st != noErr) {
        daw_log("warn", "output.devices", st, "the list of devices could not be read");
        size = 0;
    }
    found_count = 0;
    for (UInt32 i = 0; i < size / sizeof *all && found_count < MOST_DEVICES; i++) {
        Found *f = &found[found_count];
        CFStringRef name = NULL;
        if (!(f->channels = channels_of(all[i]))) continue;
        f->device = all[i];
        st = read_property(all[i], kAudioObjectPropertyName, &name, sizeof name);
        if (st != noErr || !name || !CFStringGetCString(name, f->name, sizeof f->name, kCFStringEncodingUTF8)) snprintf(f->name, sizeof f->name, "Unnamed output");
        if (name) CFRelease(name);
        found_count++;
    }
    setup++;
}

// The device to play to, and its channel for the left side as in `first`.
static OSStatus pick_device(AudioDeviceID *out, int32_t *left) {
    *left = -1;
    for (uint32_t i = 0; chosen[0] && i < found_count; i++) {
        if (strcmp(found[i].name, chosen)) continue;
        *out = found[i].device;
        // With other settings the device may have fewer channels than when they were chosen.
        if (found[i].channels > 2) *left = chosen_first + 1 < found[i].channels ? (int32_t)chosen_first : 0;
        return noErr;
    }
    return default_device(out);
}

static void close_device(void) {
    if (!unit) return;
    listen(device, of_device, false);
    OSStatus st = AudioOutputUnitStop(unit);
    if (st != noErr) daw_log("warn", "output.stop", st, "");
    st = AudioComponentInstanceDispose(unit);
    if (st != noErr) daw_log("warn", "output.dispose", st, "");
    if (was_buffer) set_frames(device, was_buffer); // fails if it is gone, which is fine
    was_buffer = 0;
    unit = NULL;
    device = kAudioObjectUnknown;
    atomic_store(&clock_of, kAudioObjectUnknown);
}

// All channels of a device are rendered, as tracks may go to any of them. One with fewer than two gets the first of a pair.
static void take_channels(void) {
    there = channels_of(device);
    channels = there > 2 ? there : 2;
    left_at = first >= 0 ? (uint32_t)first : 0;
    right_at = left_at + 1;
    if (first >= 0 || there <= 2) return;
    UInt32 pair[2] = {1, 2}, size = sizeof pair; // the system's choice, from 1
    AudioObjectPropertyAddress at = {kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyData(device, &at, 0, NULL, &size, pair) != noErr || !pair[0] || !pair[1] || pair[0] == pair[1] || pair[0] > there || pair[1] > there) return;
    left_at = pair[0] - 1;
    right_at = pair[1] - 1;
}

// Everything but starting it.
static OSStatus set_up(AudioDeviceID to, int32_t left) {
    AudioComponentDescription want = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &want);
    if (!comp) return kAudioUnitErr_FailedInitialization;
    OSStatus st = AudioComponentInstanceNew(comp, &unit);
    if (st != noErr) {
        unit = NULL;
        return st;
    }
    device = to;
    first = left;
    listen(device, of_device, true);
    if ((st = read_property(device, kAudioDevicePropertyNominalSampleRate, &rate, sizeof rate)) != noErr) return st;
    if ((st = take_frames()) != noErr) return st;
    atomic_store(&delay, rate > 0 ? AudioConvertNanosToHostTime((uint64_t)(latency_of(device) * 1e9 / rate)) : 0);
    AudioObjectPropertyAddress guard = {kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    UInt32 ahead = 0, size = sizeof ahead;
    if (AudioObjectGetPropertyData(device, &guard, 0, NULL, &size, &ahead) != noErr) ahead = 0;
    latency_ms = rate > 0 ? (float)((buffer + ahead + latency_of(device)) * 1000 / rate) : 0;
    atomic_store(&clock_of, device);
    take_channels();
    AudioStreamBasicDescription fmt = {engine_rate(), kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked,
                                       4 * channels, 1, 4 * channels, channels, 32, 0};
    AURenderCallbackStruct cb = {on_render, NULL};
    // As much as the device can ask for at once, converted from its rate to ours.
    UInt32 most = rate > 0 ? (UInt32)(buffer * (engine_rate() / rate)) + 64 : 0;
    if (most < 4096) most = 4096;
    st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr && channels > 2) {
        SInt32 map[MOST_CHANNELS]; // which of ours each of the device's plays: the same
        for (uint32_t c = 0; c < channels; c++) map[c] = (SInt32)c;
        st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, map, channels * (UInt32)sizeof *map);
    }
    if (st == noErr) st = AudioUnitInitialize(unit);
    return st;
}

// The pool's helpers work beside the thread that serves the device.
static void share_group(double block_seconds) {
    os_workgroup_t group = NULL;
    UInt32 size = sizeof group;
    OSStatus st = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_OSWorkgroup, kAudioUnitScope_Global, 0, &group, &size);
    if (st != noErr) daw_log("info", "output.group", st, "the device has no workgroup to share");
    pool_set_group(st == noErr ? group : NULL, block_seconds);
    if (st == noErr && group) os_release(group);
}

static uint32_t index_of(AudioDeviceID of) {
    uint32_t i = 0;
    while (i < found_count && found[i].device != of) i++;
    return i;
}

static bool output_is_chosen(void) {
    uint32_t i = index_of(device);
    return chosen[0] && i < found_count && !strcmp(found[i].name, chosen);
}

static void wait_longer(void) {
    wait_ms = wait_ms ? (wait_ms * 2 < LONGEST_WAIT_MS ? wait_ms * 2 : LONGEST_WAIT_MS) : FIRST_WAIT_MS;
    retry_ms = now_ms() + wait_ms;
}

// Opens the device to play to or leaves the timer running. Failing again the same way is not logged again.
static void open_device(const char *why) {
    OSStatus was = status;
    AudioDeviceID to;
    int32_t left;
    OSStatus st = pick_device(&to, &left);
    if (st == noErr) st = set_up(to, left);
    if (st == noErr) {
        share_group(rate > 0 ? buffer / rate : 0);
        start_timer();
        opened_calls = atomic_load(&device_calls);
        st = AudioOutputUnitStart(unit);
    }
    status = st;
    setup++; // another one may be in use
    if (st != noErr) {
        close_device();
        start_timer();
        wait_longer();
        if (st != was) daw_log("warn", "output.start", st, "no output device: using the software transport (silent) and trying again");
        return;
    }
    opened_ms = now_ms();
    seen_ms = 0;
    char line[200], place[40] = "";
    if (channels > 2) snprintf(place, sizeof place, ", channels %u and %u of %u", left_at + 1, right_at + 1, channels);
    snprintf(line, sizeof line, "%s: %d Hz on the %s output device%s, which runs at %.0f Hz with %u frames", why, engine_rate(), output_is_chosen() ? "chosen" : "default", place, rate, buffer);
    daw_log("info", "output.start", 0, line);
}

int32_t output_start(void) {
    listen(kAudioObjectSystemObject, of_system, true);
    started = true;
    status = noErr;
    find_devices();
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
    AudioDeviceID to;
    int32_t left;
    UInt32 alive = 1, frames = buffer;
    Float64 hz = rate;
    if (seen & DIED && (read_property(device, kAudioDevicePropertyDeviceIsAlive, &alive, sizeof alive) != noErr || !alive)) return "the device went away";
    if (pick_device(&to, &left) == noErr && (to != device || left != first)) return "another device";
    if (seen & (DEVICES | RATE) && channels_of(device) != there) return "another number of channels";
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
    if (seen) find_devices();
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

int32_t daw_audio_output_choose(const uint8_t *name, size_t len, uint32_t left) {
    if (len >= sizeof chosen || left >= MOST_CHANNELS) {
        daw_log("warn", "output.choose", DAW_ERR_LIMIT, "the device's name is too long, or it has no such channel");
        return DAW_ERR_LIMIT;
    }
    if (len) memcpy(chosen, name, len);
    chosen[len] = 0;
    chosen_first = left;
    if (!started || asleep) return 0;
    AudioDeviceID to;
    int32_t at;
    if (unit && pick_device(&to, &at) == noErr && to == device && at == first) return status;
    close_device();
    wait_ms = 0;
    open_device("chosen");
    return status;
}

void daw_audio_output_timing(DawOutputTiming *out) {
    *out = (DawOutputTiming){0};
    if (!unit) return;
    *out = (DawOutputTiming){.rate = (float)rate, .frames = buffer, .latency_ms = latency_ms};
    frames_of(device, &out->least, &out->most);
}

int32_t daw_audio_output_frames(uint32_t frames) {
    if (frames == wanted) return status;
    wanted = frames;
    if (!started || asleep) return 0;
    close_device();
    wait_ms = 0;
    open_device("another buffer size");
    return status;
}

void output_rate_changed(void) {
    daw_app_hush_sound(); // the one being made is at the rate before
    input_rate_changed();
    if (!started) return;
    if (asleep || !unit) {
        start_timer(); // which counts frames from when it began
        return;
    }
    close_device();
    open_device("the project's rate");
}

uint32_t daw_audio_output_setup(void) { return setup; }

int64_t daw_audio_output_name(uint32_t ix, uint8_t *out, size_t cap) {
    if (ix == DAW_LIVE) ix = index_of(device);
    if (ix >= found_count) return -1;
    size_t len = strlen(found[ix].name);
    if (len <= cap) memcpy(out, found[ix].name, len);
    return (int64_t)len;
}

uint32_t daw_audio_output_channels(uint32_t ix) { return ix < found_count ? found[ix].channels : 0; }
