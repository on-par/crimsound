// The input device: which there are, the one that is open, and its callback.
//
// The callback only copies what comes in into a ring and notes when it sounded. The recorder's thread
// (record.c) and the audio thread (monitor.c) read it from there. Like output.c this only takes notes
// when the system says that something has changed; `input_poll`, on the main thread, does the rest.
#include "input.h"
#import <AVFoundation/AVFoundation.h>
#include <CoreAudio/HostTime.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MOST_DEVICES 64
#define RING_SECONDS 2
// Asked of a device that is not also the output, whose block size it would change. With it what is
// monitored arrives 5 ms late instead of 11.
#define SHORT_BLOCK 256u
#define SETTLE_MS 200
#define SILENT_MS 2000   // without a callback, and the device counts as lost
#define STARTING_MS 6000 // wireless ones take their time over the first
#define ASKING_MS 500    // between two looks whether the microphone may be used by now
#define RETRY_MS 3000

// macOS ends a process that asks for the microphone without a usage string, and a bare executable
// has no bundle to hold one, so the Info.plist is linked into the binary.
__attribute__((used, section("__TEXT,__info_plist"))) static const char info_plist[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
    "<key>CFBundleIdentifier</key><string>com.onpar.crimsound</string>"
    "<key>CFBundleName</key><string>CrimSound</string>"
    "<key>NSMicrophoneUsageDescription</key><string>CrimSound records your microphone or audio interface onto a track.</string>"
    "</dict></plist>";

typedef struct {
    AudioDeviceID device;
    uint32_t channels;
    char name[256];
} Found;

static Found found[MOST_DEVICES];
static uint32_t found_count, setup;
static char chosen[256]; // by name, or empty for the system's default
static bool wanted, asked;
static int32_t status;
static bool stale; // it has to be opened again, but a take holds it
static uint64_t retry_ms, seen_calls, seen_ms;
static AudioDeviceIOProcID proc;
static UInt32 old_block; // to be put back, or 0

static _Atomic(Input *) live;
static _Atomic bool delivering;
static _Atomic uint64_t calls;
static _Atomic uint32_t track_inputs[DAW_MAX_TRACKS]; // see input_of

enum { DIED = 1, OTHER_DEFAULT = 2, FORMAT = 4, DEVICES = 8 };
static _Atomic uint32_t noted;
static _Atomic uint64_t noted_ms;

static struct {
    _Atomic float peak, rms;
    float mean_sq;     // callback only
    float shown;       // UI thread only: the highest peak between the last two polls
} levels[INPUT_CHANNELS];

static uint64_t now_ms(void) { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000; }

// The callback

static void add_levels(const Input *in, uint64_t at, uint32_t frames) {
    float smooth = 1 - expf(-(float)frames / (0.1f * (float)in->rate));
    for (uint32_t c = 0; c < in->channels; c++) {
        float peak = 0, sum = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float v = in->ring[((at + i) & (in->size - 1)) * in->channels + c];
            peak = fmaxf(peak, fabsf(v));
            sum += v * v;
        }
        float seen = atomic_load_explicit(&levels[c].peak, memory_order_relaxed);
        while (peak > seen && !atomic_compare_exchange_weak_explicit(&levels[c].peak, &seen, peak, memory_order_relaxed, memory_order_relaxed)) {}
        levels[c].mean_sq += (sum / (float)frames - levels[c].mean_sq) * smooth;
        if (!(levels[c].mean_sq > 1e-10f)) levels[c].mean_sq = 0;
        atomic_store_explicit(&levels[c].rms, sqrtf(levels[c].mean_sq), memory_order_relaxed);
    }
}

// A device has a buffer per stream, with that stream's channels interleaved.
static void copy_in(Input *in, const AudioBufferList *list, uint64_t at, uint32_t frames) {
    uint32_t first = 0;
    for (UInt32 b = 0; b < list->mNumberBuffers && first < in->channels; b++) {
        const AudioBuffer *from = &list->mBuffers[b];
        uint32_t there = from->mNumberChannels, use = there < in->channels - first ? there : in->channels - first;
        uint32_t have = from->mData ? from->mDataByteSize / (4 * there) : 0;
        for (uint32_t i = 0; i < frames; i++) {
            float *to = in->ring + ((at + i) & (in->size - 1)) * in->channels + first;
            if (i < have) memcpy(to, (const float *)from->mData + (size_t)i * there, use * sizeof *to);
            else memset(to, 0, use * sizeof *to);
        }
        first += use;
    }
    for (uint32_t i = 0; first < in->channels && i < frames; i++)
        memset(in->ring + ((at + i) & (in->size - 1)) * in->channels + first, 0, (in->channels - first) * sizeof *in->ring);
}

static void deliver(Input *in, const AudioBufferList *list, const AudioTimeStamp *ts) {
    uint32_t frames = 0;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        uint32_t n = list->mBuffers[b].mNumberChannels ? list->mBuffers[b].mDataByteSize / (4 * list->mBuffers[b].mNumberChannels) : 0;
        if (n > frames) frames = n;
    }
    if (frames == 0 || frames > in->size / 4) return;
    uint64_t at = atomic_load_explicit(&in->head, memory_order_relaxed), kept = atomic_load_explicit(&in->kept, memory_order_acquire);
    uint32_t block = atomic_load_explicit(&in->block_head, memory_order_relaxed);
    bool timed = ts->mFlags & kAudioTimeStampSampleTimeValid;
    double skipped = timed && in->next_sample >= 0 ? ts->mSampleTime - in->next_sample : 0;
    in->next_sample = timed ? ts->mSampleTime + frames : -1;
    // Beyond ten seconds it is another count, not a gap.
    uint32_t lost = in->dropped + (skipped >= 1 && skipped < 10 * in->rate ? (uint32_t)lround(skipped) : 0);
    if (lost > in->dropped) diag_add(DIAG_INPUT, 1);
    if (kept != NOTHING_KEPT && (at + frames - kept > in->size || block - atomic_load_explicit(&in->block_kept, memory_order_relaxed) >= INPUT_BLOCKS)) {
        in->dropped = lost + frames;
        diag_add(DIAG_INPUT, 1);
        return;
    }
    in->dropped = 0;
    uint64_t host = ts->mHostTime;
    if (!(ts->mFlags & kAudioTimeStampHostTimeValid)) host = AudioGetCurrentHostTime() - AudioConvertNanosToHostTime((uint64_t)(frames * 1e9 / in->rate));
    copy_in(in, list, at, frames);
    add_levels(in, at, frames);
    in->blocks[block % INPUT_BLOCKS] = (InputBlock){.at = at, .host = host - in->late, .frames = frames, .lost = lost};
    atomic_store_explicit(&in->head, at + frames, memory_order_release);
    atomic_store_explicit(&in->block_head, block + 1, memory_order_release);
}

static OSStatus on_input(AudioObjectID device, const AudioTimeStamp *now, const AudioBufferList *list, const AudioTimeStamp *ts,
                         AudioBufferList *out, const AudioTimeStamp *out_ts, void *ctx) {
    (void)device, (void)now, (void)out, (void)out_ts, (void)ctx;
    atomic_store(&delivering, true); // announced first, so that `close_input` can tell when it is alone
    Input *in = atomic_load(&live);
    if (in && list) deliver(in, list, ts);
    atomic_fetch_add_explicit(&calls, 1, memory_order_relaxed);
    atomic_store(&delivering, false);
    return noErr;
}

// Which devices there are

static OSStatus on_change(AudioObjectID object, UInt32 count, const AudioObjectPropertyAddress *what, void *ctx) {
    (void)object, (void)ctx;
    uint32_t seen = 0;
    for (UInt32 i = 0; i < count; i++) {
        switch (what[i].mSelector) {
        case kAudioHardwarePropertyDefaultInputDevice: seen |= OTHER_DEFAULT; break;
        case kAudioHardwarePropertyDevices: seen |= DEVICES; break;
        case kAudioDevicePropertyDeviceIsAlive: seen |= DIED; break;
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyStreamConfiguration: seen |= FORMAT; break;
        }
    }
    if (!seen) return noErr;
    atomic_store(&noted_ms, now_ms());
    atomic_fetch_or(&noted, seen);
    return noErr;
}

static AudioObjectPropertyAddress address(AudioObjectPropertySelector what, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){what, scope, kAudioObjectPropertyElementMain};
}

static const AudioObjectPropertyAddress of_system[] = {
    {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
};
static const AudioObjectPropertyAddress of_device[] = {
    {kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
    {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain},
};

static void watch(AudioObjectID object, const AudioObjectPropertyAddress *to, size_t count, bool on) {
    for (size_t i = 0; i < count; i++) {
        OSStatus st = on ? AudioObjectAddPropertyListener(object, &to[i], on_change, NULL) : AudioObjectRemovePropertyListener(object, &to[i], on_change, NULL);
        // A device that is gone has no listeners to remove.
        if (st != noErr && (on || st != kAudioHardwareBadObjectError)) daw_log("warn", on ? "input.listen" : "input.unlisten", st, "");
    }
}

static OSStatus read_property(AudioObjectID object, AudioObjectPropertySelector what, AudioObjectPropertyScope scope, void *out, UInt32 size) {
    AudioObjectPropertyAddress at = address(what, scope);
    return AudioObjectGetPropertyData(object, &at, 0, NULL, &size, out);
}

static uint32_t channels_of(AudioDeviceID device) {
    AudioObjectPropertyAddress at = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &at, 0, NULL, &size) != noErr || size < sizeof(UInt32)) return 0;
    AudioBufferList *list = calloc(1, size > sizeof *list ? size : sizeof *list);
    uint32_t channels = 0;
    if (list && AudioObjectGetPropertyData(device, &at, 0, NULL, &size, list) == noErr)
        for (UInt32 b = 0; b < list->mNumberBuffers; b++) channels += list->mBuffers[b].mNumberChannels;
    free(list);
    return channels < INPUT_CHANNELS ? channels : INPUT_CHANNELS;
}

static void name_of(AudioDeviceID device, char *out, size_t cap) {
    CFStringRef name = NULL;
    OSStatus st = read_property(device, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, &name, sizeof name);
    if (st != noErr || !name || !CFStringGetCString(name, out, (CFIndex)cap, kCFStringEncodingUTF8)) snprintf(out, cap, "Unnamed input");
    if (name) CFRelease(name);
}

static void find_devices(void) {
    AudioObjectPropertyAddress at = address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    AudioDeviceID all[256];
    UInt32 size = sizeof all;
    OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &at, 0, NULL, &size, all);
    if (st != noErr) {
        daw_log("warn", "input.devices", st, "the list of devices could not be read");
        size = 0;
    }
    found_count = 0;
    for (UInt32 i = 0; i < size / sizeof *all && found_count < MOST_DEVICES; i++) {
        uint32_t channels = channels_of(all[i]);
        if (!channels) continue;
        found[found_count].device = all[i];
        found[found_count].channels = channels;
        name_of(all[i], found[found_count].name, sizeof found->name);
        found_count++;
    }
    setup++;
}

// The chosen device, or kAudioObjectUnknown if it is not connected.
static AudioDeviceID chosen_device(void) {
    for (uint32_t i = 0; chosen[0] && i < found_count; i++)
        if (!strcmp(found[i].name, chosen)) return found[i].device;
    AudioDeviceID device = kAudioObjectUnknown;
    if (chosen[0] || read_property(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, &device, sizeof device) != noErr) return kAudioObjectUnknown;
    return device;
}

AudioDeviceID input_device_chosen(void) { return chosen_device(); }

// The same as an index into `found`, or `found_count`.
static uint32_t chosen_index(void) {
    AudioDeviceID device = chosen_device();
    uint32_t i = 0;
    while (i < found_count && found[i].device != device) i++;
    return i;
}

uint32_t input_channels_there(void) {
    uint32_t i = chosen_index();
    return i < found_count ? found[i].channels : 0;
}

// Opening and closing

static int32_t check_permission(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]) {
    case AVAuthorizationStatusAuthorized: return 0;
    case AVAuthorizationStatusNotDetermined:
        if (asked) return DAW_ERR_MIC_PENDING;
        asked = true;
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            daw_log(ok ? "info" : "warn", "input.permission", ok ? 0 : DAW_ERR_MIC_DENIED, ok ? "granted" : "refused");
        }];
        return DAW_ERR_MIC_PENDING;
    default: return DAW_ERR_MIC_DENIED;
    }
}

// Frames that the converter and the device's stream need. The time stamps leave these out, while they do
// count the safety offset and the block.
static uint32_t latency_of(AudioDeviceID device) {
    UInt32 own = 0, more = 0;
    AudioStreamID streams[INPUT_CHANNELS];
    UInt32 size = sizeof streams;
    AudioObjectPropertyAddress at = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
    if (read_property(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, &own, sizeof own) != noErr) own = 0;
    if (AudioObjectGetPropertyData(device, &at, 0, NULL, &size, streams) != noErr || size < sizeof *streams) return own;
    if (read_property(streams[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, &more, sizeof more) != noErr) more = 0;
    return own + more;
}

static bool delivers_floats(AudioDeviceID device) {
    AudioStreamBasicDescription f = {0};
    OSStatus st = read_property(device, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeInput, &f, sizeof f);
    return st != noErr || (f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat && f.mBitsPerChannel == 32);
}

static void shorten_blocks(AudioDeviceID device, UInt32 *block) {
    AudioObjectPropertyAddress at = address(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
    AudioValueRange range;
    UInt32 want = SHORT_BLOCK;
    if (device == output_device() || *block <= want) return;
    if (read_property(device, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal, &range, sizeof range) != noErr) return;
    if (range.mMinimum > want) want = (UInt32)range.mMinimum;
    if (want >= *block) return;
    OSStatus st = AudioObjectSetPropertyData(device, &at, 0, NULL, sizeof want, &want);
    if (st != noErr) return daw_log("warn", "input.block", st, "the device keeps its longer blocks: monitoring is later");
    old_block = *block;
    *block = want;
}

// Otherwise the device's outputs would be run as well, only to be given silence.
static void use_input_only(AudioDeviceID device) {
    AudioObjectPropertyAddress at = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeOutput);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &at, 0, NULL, &size) != noErr || size < sizeof(AudioHardwareIOProcStreamUsage)) return;
    AudioHardwareIOProcStreamUsage *use = calloc(1, size);
    if (!use) return;
    use->mIOProc = (void *)proc;
    if (AudioObjectGetPropertyData(device, &at, 0, NULL, &size, use) == noErr) {
        for (UInt32 i = 0; i < use->mNumberStreams; i++) use->mStreamIsOn[i] = 0;
        OSStatus st = AudioObjectSetPropertyData(device, &at, 0, NULL, size, use);
        if (st != noErr) daw_log("debug", "input.usage", st, "its outputs run along");
    }
    free(use);
}

static void close_input(void) {
    Input *in = atomic_load(&live);
    if (!in) return;
    watch(in->device, of_device, sizeof of_device / sizeof *of_device, false);
    OSStatus st = proc ? AudioDeviceStop(in->device, proc) : noErr;
    if (st != noErr && st != kAudioHardwareBadObjectError && st != kAudioHardwareBadDeviceError) daw_log("warn", "input.stop", st, "");
    st = proc ? AudioDeviceDestroyIOProcID(in->device, proc) : noErr;
    if (st != noErr && st != kAudioHardwareBadObjectError && st != kAudioHardwareBadDeviceError) daw_log("warn", "input.dispose", st, "");
    proc = NULL;
    if (old_block) {
        AudioObjectPropertyAddress at = address(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
        AudioObjectSetPropertyData(in->device, &at, 0, NULL, sizeof old_block, &old_block); // fails if it is gone, which is fine
        old_block = 0;
    }
    atomic_store(&live, NULL);
    while (atomic_load(&delivering)) usleep(100);
    for (uint32_t c = 0; c < INPUT_CHANNELS; c++) {
        levels[c].mean_sq = levels[c].shown = 0;
        atomic_store(&levels[c].rms, 0);
        atomic_store(&levels[c].peak, 0);
    }
    stale = false;
    if (!engine_wait_quiescent()) return daw_log("warn", "input.close", DAW_ERR_BUSY, "the renderer may still monitor it: its memory is kept");
    free(in->kernel);
    free(in);
}

static int32_t start(AudioDeviceID device) {
    Float64 rate = 0;
    UInt32 block = 0;
    uint32_t channels = channels_of(device);
    OSStatus st = read_property(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof rate);
    if (st == noErr) st = read_property(device, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, &block, sizeof block);
    if (st != noErr) return st;
    if (!channels || !(rate >= 8000)) return DAW_ERR_NO_INPUT;
    if (!delivers_floats(device)) return kAudioDeviceUnsupportedFormatError;
    shorten_blocks(device, &block);
    uint32_t size = 1;
    while (size < RING_SECONDS * rate || size < 8 * block) size *= 2;
    Input *in = alloc_touched(sizeof *in + (size_t)size * channels * sizeof(float));
    if (in) in->kernel = kernel_new(rate);
    if (!in || !in->kernel) {
        free(in);
        return DAW_ERR_NO_MEMORY;
    }
    uint32_t late = latency_of(device);
    in->device = device;
    in->rate = rate;
    in->channels = channels;
    in->block = block;
    in->size = size;
    in->late = AudioConvertNanosToHostTime((uint64_t)(late * 1e9 / rate));
    in->next_sample = -1;
    atomic_store(&in->kept, NOTHING_KEPT);
    atomic_store(&live, in);
    watch(device, of_device, sizeof of_device / sizeof *of_device, true);
    st = AudioDeviceCreateIOProcID(device, on_input, NULL, &proc);
    if (st == noErr) {
        use_input_only(device);
        st = AudioDeviceStart(device, proc);
    }
    if (st != noErr) {
        close_input();
        return st;
    }
    seen_ms = 0;
    char name[256], line[400];
    name_of(device, name, sizeof name);
    snprintf(line, sizeof line, "%s: %u channel(s) at %.0f Hz, %u frames at a time, %u frames late", name, channels, rate, block, late);
    daw_log("info", "input.start", 0, line);
    return 0;
}

static int32_t open_input(void) {
    int32_t was = status;
    status = check_permission();
    AudioDeviceID device = status == 0 ? chosen_device() : kAudioObjectUnknown;
    if (status == 0) status = device == kAudioObjectUnknown ? DAW_ERR_NO_INPUT : start(device);
    retry_ms = now_ms() + (status == DAW_ERR_MIC_PENDING ? ASKING_MS : RETRY_MS);
    // Failing again the same way is not logged again.
    if (status == 0 || status == was) return status;
    const char *why = status == DAW_ERR_MIC_PENDING ? "asked for microphone access" :
                      status == DAW_ERR_MIC_DENIED ? "allow it in System Settings > Privacy & Security > Microphone" :
                      status == DAW_ERR_NO_INPUT ? (chosen[0] ? chosen : "there is no input device") : "the input device did not start";
    daw_log("warn", "input.start", status, why);
    return status;
}

void input_start(void) {
    watch(kAudioObjectSystemObject, of_system, 2, true);
    find_devices();
}

void input_stop(void) {
    watch(kAudioObjectSystemObject, of_system, 2, false);
    wanted = false;
    close_input();
}

// Why an open device has to be opened again, or NULL.
static const char *what_changed(const Input *in, uint32_t seen, bool *broken) {
    UInt32 alive = 1;
    Float64 rate = in->rate;
    *broken = true;
    if (seen & (DIED | DEVICES) && (read_property(in->device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, &alive, sizeof alive) != noErr || !alive)) return "the input device went away";
    if (seen & FORMAT && read_property(in->device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, &rate, sizeof rate) == noErr && rate != in->rate) return "the input device runs at another rate";
    if (seen & FORMAT && channels_of(in->device) != in->channels) return "the input device has other channels";
    uint64_t now = now_ms(), count = atomic_load(&calls);
    if (count != seen_calls || seen_ms == 0) {
        seen_calls = count;
        seen_ms = now;
    }
    if (now - seen_ms > (atomic_load(&in->head) ? SILENT_MS : STARTING_MS)) return "the input device stopped delivering";
    *broken = false; // a take may go on with what it has
    AudioDeviceID device = chosen_device();
    if (seen & (OTHER_DEFAULT | DEVICES) && device != kAudioObjectUnknown && device != in->device) return "another input device is chosen";
    return NULL;
}

void input_poll(void) {
    for (uint32_t c = 0; c < INPUT_CHANNELS; c++) levels[c].shown = atomic_exchange(&levels[c].peak, 0);
    uint64_t now = now_ms();
    uint32_t seen = atomic_load(&noted) && now - atomic_load(&noted_ms) >= SETTLE_MS ? atomic_exchange(&noted, 0) : 0;
    if (seen & (DEVICES | OTHER_DEFAULT | FORMAT)) find_devices();
    Input *in = atomic_load(&live);
    if (in) {
        bool broken = false;
        const char *why = stale ? NULL : what_changed(in, seen, &broken);
        if (why) daw_log(broken ? "warn" : "info", "input.watch", 0, why);
        stale = stale || why != NULL;
        if (broken && why && record_open()) record_fail(DAW_ERR_INPUT_LOST);
        atomic_store(&in->one_clock, output_shares_clock(in->device));
        if ((!stale && wanted) || record_open()) return;
        bool again = wanted;
        close_input();
        if (again) open_input();
    } else if (wanted && (seen || now >= retry_ms)) open_input();
}

Input *input_now(void) { return atomic_load(&live); }
bool input_is_open(void) { return atomic_load(&live) != NULL; }
int32_t input_status(void) { return wanted && !input_is_open() ? status : 0; }

int32_t daw_audio_input_open(void) {
    if (stale && !record_open()) close_input();
    bool was = wanted;
    wanted = true;
    if (input_is_open()) return 0;
    // Denied or missing it has been a moment ago as well.
    return was && status != 0 && now_ms() < retry_ms ? status : open_input();
}

void daw_audio_input_close(void) {
    wanted = false;
    status = 0;
    if (!record_open()) close_input(); // else once the take is over
}

int32_t daw_audio_input_choose(const uint8_t *name, size_t len) {
    if (len >= sizeof chosen) {
        daw_log("warn", "input.choose", DAW_ERR_LIMIT, "the device's name is too long");
        return DAW_ERR_LIMIT;
    }
    if (strlen(chosen) == len && !memcmp(chosen, name, len)) return 0;
    if (len) memcpy(chosen, name, len);
    chosen[len] = 0;
    if (!input_is_open() && !wanted) return 0;
    stale = input_is_open();
    if (record_open()) return 0;
    close_input();
    status = 0;
    return open_input();
}

uint32_t daw_audio_input_setup(void) { return setup; }

int64_t daw_audio_input_name(uint32_t ix, uint8_t *out, size_t cap) {
    if (ix == DAW_LIVE) ix = chosen_index();
    if (ix >= found_count) return -1;
    size_t len = strlen(found[ix].name);
    if (len <= cap) memcpy(out, found[ix].name, len);
    return (int64_t)len;
}

uint32_t daw_audio_input_channels(uint32_t ix) { return ix == DAW_LIVE ? input_channels_there() : ix < found_count ? found[ix].channels : 0; }

TrackInput input_of(uint32_t track) {
    uint32_t w = atomic_load_explicit(&track_inputs[track], memory_order_relaxed);
    return (TrackInput){.channel = w & 0xff, .stereo = w >> 8 & 1, .armed = w >> 9 & 1, .monitor = (Monitor)(w >> 10 & 3)};
}

void daw_audio_set_track_input(uint32_t track, uint32_t channel, uint32_t stereo, uint32_t armed, uint32_t monitor) {
    if (track >= DAW_MAX_TRACKS || channel >= INPUT_CHANNELS || monitor > MONITOR_ON) return daw_log("warn", "input.track", DAW_ERR_LIMIT, "no such track, channel or way to monitor");
    atomic_store(&track_inputs[track], channel | (stereo != 0) << 8 | (armed != 0) << 9 | monitor << 10);
}

void daw_audio_input_levels(uint32_t channel, uint32_t stereo, DawLevels *out) {
    *out = (DawLevels){0};
    if (channel >= INPUT_CHANNELS) return;
    uint32_t right = stereo && channel + 1 < INPUT_CHANNELS ? channel + 1 : channel;
    out->peak_l = levels[channel].shown;
    out->peak_r = levels[right].shown;
    out->rms_l = atomic_load(&levels[channel].rms);
    out->rms_r = atomic_load(&levels[right].rms);
}
