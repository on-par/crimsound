// Drives `engine_render` on iPhone: RemoteIO while there is something to hear, otherwise a thread that renders blocks
// of no length, so that the engine takes over what it is told and lets go of what it no longer needs.
//
// The audio session is active only while RemoteIO runs. Opening a project therefore does not stop another app's music;
// pressing play does. All of this is on the main thread, but for the two that render, of which only one runs at a time.
#import "player.h"
#import "microphone.h"
#include "../../../packages/engine/ffi/internal.h"
#include "../../../packages/engine/ffi/host_time.h"
#import <AVFAudio/AVFAudio.h>
#include <pthread.h>
#include <unistd.h>

#define TAIL_MS 4000    // the device stays open after a stop for what rings on
#define SILENT_MS 3000  // without a callback, and the device counts as lost
#define UNWATCHED_MS 250 // the UI has not polled for this long, as in the background

static AudioUnit unit;
static pthread_t idler;
static _Atomic bool idling, greeted;
static _Atomic uint64_t calls;
static uint64_t seen_calls, seen_ms, quiet_ms, polled_ms, last_frame;
static _Atomic uint64_t delay; // host ticks from a block's time stamp until it is heard
static bool resumes, started, listens; // `resumes`: an interruption stopped what was playing. `listens`: the unit brings the microphone too
static dispatch_source_t watch;
static void (^on_news)(void);

static uint64_t now_ms(void) { return AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000; }

static OSStatus on_render(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)ctx, (void)flags, (void)bus;
    atomic_fetch_add_explicit(&calls, 1, memory_order_relaxed);
    if (!atomic_exchange(&greeted, true)) buses_greet();
    uint64_t host = ts->mFlags & kAudioTimeStampHostTimeValid ? ts->mHostTime : AudioGetCurrentHostTime();
    engine_render(io->mBuffers[0].mData, frames, host + atomic_load_explicit(&delay, memory_order_relaxed));
    return noErr;
}

static void *idle(void *ctx) {
    (void)ctx;
    buses_greet();
    while (atomic_load(&idling)) {
        engine_render(NULL, 0, AudioGetCurrentHostTime());
        usleep(10000);
    }
    return NULL;
}

static void start_idler(void) {
    if (atomic_exchange(&idling, true)) return;
    int err = pthread_create(&idler, NULL, idle, NULL);
    if (!err) return;
    atomic_store(&idling, false);
    daw_log("error", "player.idle", err, "the engine will not take changes until it plays");
}

static void stop_idler(void) {
    if (atomic_exchange(&idling, false)) pthread_join(idler, NULL);
}

static void close_device(bool give_back) {
    if (!unit) return;
    if (watch) dispatch_source_cancel(watch);
    watch = nil;
    OSStatus st = AudioOutputUnitStop(unit);
    if (st != noErr) daw_log("warn", "output.stop", st, "");
    st = AudioComponentInstanceDispose(unit);
    if (st != noErr) daw_log("warn", "output.dispose", st, "");
    unit = NULL;
    listens = false;
    mic_detach();
    // Blocks of no length do not reach the clips. What was playing when a call closed this would stay in use, and be
    // faded out at the next play, when another project may have taken its place. Nothing renders at this moment.
    clips_reset();
    start_idler();
    DawDiag d;
    daw_audio_diag(&d);
    char line[160];
    snprintf(line, sizeof line, "after %llu blocks: the longest took %.2f ms, %u underruns, %u allocations", d.callbacks, d.longest_ms, d.underruns, d.allocations);
    daw_log("info", "output.close", 0, line);
    NSError *error = nil;
    if (give_back && ![AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error])
        daw_log("warn", "session.release", (int32_t)error.code, "");
}

static OSStatus set_up(bool listen) {
    AudioComponentDescription want = {kAudioUnitType_Output, kAudioUnitSubType_RemoteIO, kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &want);
    if (!comp) return kAudioUnitErr_FailedInitialization;
    OSStatus st = AudioComponentInstanceNew(comp, &unit);
    if (st != noErr) {
        unit = NULL;
        return st;
    }
    // RemoteIO converts to whatever rate the route has, and goes on when that changes.
    AudioStreamBasicDescription fmt = {engine_rate(), kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 8, 1, 8, 2, 32, 0};
    AURenderCallbackStruct cb = {on_render, NULL};
    UInt32 most = 4096; // what a locked iPhone asks for at once
    st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr && listen) {
        st = mic_attach(unit);
        listens = st == noErr;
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
    pool_set_group(st == noErr ? (__bridge void *)group : NULL, block_seconds);
}

static void poll_in_background(void) {
    if (now_ms() - polled_ms < UNWATCHED_MS) return;
    DawStatus unseen;
    crimsound_player_poll(&unseen);
}

static void note_latency(void) { atomic_store(&delay, AudioConvertNanosToHostTime((uint64_t)(fmax(AVAudioSession.sharedInstance.outputLatency, 0) * 1e9))); }

// To play alone any other app may keep the microphone. With `listen` it is taken as well, and the speaker is asked for:
// iOS would else play to the ear, as in a call. Bluetooth headphones only play, as their own microphone would take the
// quality of a call to both.
static bool take_session(AVAudioSession *session, bool listen, NSError **error) {
    AVAudioSessionCategoryOptions options = listen ? AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetoothA2DP : 0;
    return [session setCategory:listen ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:options error:error] && [session setActive:YES error:error];
}

static int32_t open_device(bool listen) {
    if (unit && listens == listen) return 0;
    close_device(false);
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (!take_session(session, listen, &error)) {
        daw_log("warn", "session.activate", (int32_t)error.code, "");
        return (int32_t)error.code;
    }
    // Only a wish.
    [session setPreferredSampleRate:engine_rate() error:NULL];
    if (listen && !session.inputAvailable) {
        [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
        return DAW_ERR_NO_INPUT;
    }
    OSStatus st = set_up(listen);
    if (st == noErr) {
        note_latency();
        if (listen) mic_time(session.inputLatency);
        share_group(session.IOBufferDuration);
        stop_idler();
        atomic_store(&greeted, false);
        st = AudioOutputUnitStart(unit);
    }
    if (st != noErr) {
        daw_log("error", "output.start", st, "");
        if (unit) close_device(true);
        start_idler();
        return st;
    }
    seen_ms = quiet_ms = polled_ms = now_ms();
    seen_calls = atomic_load(&calls);
    // Nothing else polls while the app is in the background.
    watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(watch, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 20 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(watch, ^{ poll_in_background(); });
    dispatch_resume(watch);
    char line[120];
    snprintf(line, sizeof line, "%d Hz stereo, on a route at %.0f Hz with %.1f ms at a time", engine_rate(), session.sampleRate, session.IOBufferDuration * 1000);
    daw_log("info", "output.start", 0, line);
    return 0;
}

static void listen(NSNotificationName name, void (^then)(NSDictionary *info)) {
    [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { then(note.userInfo); }];
}

static void hear_from_system(void) {
    listen(AVAudioSessionInterruptionNotification, ^(NSDictionary *info) {
        if ([info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan) {
            resumes = engine_rolling() && !listens; // a take that was cut off is over
            daw_log("info", "session.interrupted", resumes, "");
            daw_audio_stop();
            close_device(false); // the system has already taken the session
            return;
        }
        bool wanted = [info[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue] & AVAudioSessionInterruptionOptionShouldResume;
        daw_log("info", "session.interruption_over", wanted, "");
        if (wanted && resumes && crimsound_player_play() == 0 && on_news) on_news();
        resumes = false;
    });
    listen(AVAudioSessionRouteChangeNotification, ^(NSDictionary *info) {
        note_latency();
        // Headphones were unplugged or went out of reach: it must not go on aloud. Any other change plays on.
        if ([info[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue] != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;
        daw_log("info", "session.route_gone", engine_rolling(), "");
        daw_audio_stop();
    });
    // The system's audio server crashed, so the unit is dead. The next play makes a new one.
    void (^lost)(NSDictionary *) = ^(NSDictionary *info) {
        (void)info;
        daw_log("warn", "session.services_lost", 0, "");
        resumes = false;
        daw_audio_stop();
        close_device(false);
    };
    listen(AVAudioSessionMediaServicesWereLostNotification, lost);
    listen(AVAudioSessionMediaServicesWereResetNotification, lost);
}

int32_t output_start(void) {
    if (!started) hear_from_system();
    started = true;
    start_idler();
    return 0;
}

void output_stop(void) {
    close_device(true);
    stop_idler();
}

// The next play opens it again.
void output_rate_changed(void) { if (unit) close_device(true); }

int32_t output_status(void) { return 0; }

void output_watch(void) {
    if (!unit) return;
    uint64_t now = now_ms(), count = atomic_load(&calls);
    if (count != seen_calls) {
        seen_calls = count;
        seen_ms = now;
    } else if (now - seen_ms > SILENT_MS) {
        daw_log("warn", "output.watch", 0, "the device stopped asking for audio");
        daw_audio_stop();
        close_device(true);
        return;
    }
    if (engine_rolling()) quiet_ms = now;
    if (now - quiet_ms > TAIL_MS) close_device(true);
}

int32_t crimsound_player_play(void) {
    int32_t st = open_device(false);
    if (st == 0) daw_audio_play();
    return st;
}

int32_t crimsound_player_record(void) {
    int32_t st = mic_permission();
    if (st != 0) return st;
    daw_audio_stop();
    st = open_device(true);
    if (st != 0) return st;
    st = daw_audio_record_start(false);
    if (st != 0) close_device(true);
    return st;
}

// The orange light goes out at once.
void crimsound_player_record_end(void) { if (listens) close_device(true); }

uint32_t crimsound_player_aloud(void) {
    for (AVAudioSessionPortDescription *port in AVAudioSession.sharedInstance.currentRoute.outputs)
        if ([port.portType isEqual:AVAudioSessionPortBuiltInSpeaker]) return 1;
    return 0;
}

// It stops there and goes back to the beginning, also in the background.
void crimsound_player_set_end(uint64_t frame) { last_frame = frame; }

void crimsound_player_poll(DawStatus *out) {
    polled_ms = now_ms();
    daw_audio_poll(out);
    if (!out->playing || last_frame == 0 || out->position < last_frame) return;
    daw_audio_stop();
    daw_audio_seek(0);
    out->playing = 0;
    out->position = 0;
}

void player_begin(void (^news)(void)) { on_news = [news copy]; }

// The two below are for trying things out in the simulator. A build for an iPhone does not look at the environment.
static NSString *setting(NSString *name) {
#if TARGET_OS_SIMULATOR
    return NSProcessInfo.processInfo.environment[name];
#else
    (void)name;
    return nil;
#endif
}

static NSString *folder(void) { return setting(@"CRIMSOUND_PROJECT") ?: NSBundle.mainBundle.resourcePath; }

BOOL player_project_is_named(void) { return setting(@"CRIMSOUND_PROJECT") != nil; }

NSURL *player_project(void) { return [NSURL fileURLWithPath:[folder() stringByAppendingPathComponent:@"project.json"]]; }

static int64_t copy_path(NSString *path, uint8_t *out, size_t cap) {
    const char *text = path.fileSystemRepresentation;
    size_t n = path.length ? strlen(text) : 0;
    if (n > cap) return -1;
    if (n) memcpy(out, text, n);
    return (int64_t)n;
}

int64_t crimsound_player_folder(uint8_t *out, size_t cap) { return copy_path(folder(), out, cap); }
int64_t crimsound_player_export(uint8_t *out, size_t cap) { return copy_path(setting(@"CRIMSOUND_EXPORT"), out, cap); }

int64_t crimsound_player_mix_path(const uint8_t *name, size_t name_len, uint8_t *out, size_t cap) {
    NSString *title = [[NSString alloc] initWithBytes:name length:name_len encoding:NSUTF8StringEncoding];
    title = [title stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    NSURL *file = [[NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:title.length ? title : @"Mix"] URLByAppendingPathExtension:@"wav"];
    [NSFileManager.defaultManager removeItemAtURL:file error:NULL];
    return copy_path(file.path, out, cap);
}
