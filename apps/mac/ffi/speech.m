// Speech to text, on this Mac: what the chosen input hears goes to Apple's recognizer, which is told never to send it
// anywhere, and what it has understood so far comes back as text. The sound is not kept.
//
// All of that is on the main thread but for the tap, which only hands buffers on.
//
// Answers are read out too, never into a microphone of ours. That has a queue of its own, so that it falls silent even
// while the main thread waits for an input to open.
#include "../../../packages/listen/ffi/heard.h"
#include "mac_input.h"
#include "mac.h"
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Speech/Speech.h>
#include <os/lock.h>

void app_wake_ui(void); // window.m

enum { TAP_FRAMES = 1024, LAST_WORDS_MS = 1500, TAP_MS = 400, MOST_MOVES = 20 };

static int32_t state = DAW_SPEECH_IDLE, status;
static uint64_t run;
static AVAudioEngine *engine;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request; // the tap reads it too, so under `swap`
static os_unfair_lock swap = OS_UNFAIR_LOCK_INIT;
static SFSpeechRecognitionTask *task;
static int quick; // recognizers in a row that ended as soon as they were there
static int moves; // how often the input has changed under it
static id moved;
static _Atomic float level;
static _Atomic bool hears, saying, sounds; // `sounds` until the voice is sure to be silent
enum { EAR_MS = 5, BEGINS_MS = 500, FADES_MS = 200 };
// The queue's: what should be read out, what the voice was given last, and when.
static NSString *words, *said;
static AVSpeechSynthesizer *voice;
static uint64_t since;
static dispatch_source_t ear;

static void change(int32_t to, int32_t why) {
    state = to;
    atomic_store(&hears, to == DAW_SPEECH_ASKING || to == DAW_SPEECH_LISTENING || to == DAW_SPEECH_ENDING);
    status = why;
    if (why) daw_log("warn", "speech", why, "speech recognition stopped");
    app_wake_ui();
}

static void set_request(SFSpeechAudioBufferRecognitionRequest *to) {
    os_unfair_lock_lock(&swap);
    request = to;
    os_unfair_lock_unlock(&swap);
}

static void close_mic(void) {
    if (moved) [NSNotificationCenter.defaultCenter removeObserver:moved];
    moved = nil;
    if (!engine) return;
    [engine.inputNode removeTapOnBus:0];
    [engine stop];
    engine = nil;
    atomic_store(&level, 0);
}

static void end(int32_t why) {
    close_mic();
    [task cancel];
    task = nil;
    set_request(nil);
    run++;
    change(why ? DAW_SPEECH_IDLE : DAW_SPEECH_DONE, why);
}

// Listens with a recognizer of its own, until that ends by itself. It does so when it likes, after a pause for one, but
// only the person says when they are done: then another one goes on where it left off.
static void recognize(NSArray<NSString *> *terms) {
    SFSpeechAudioBufferRecognitionRequest *asked = [SFSpeechAudioBufferRecognitionRequest new];
    asked.requiresOnDeviceRecognition = YES;
    asked.shouldReportPartialResults = YES;
    asked.addsPunctuation = NO;
    asked.contextualStrings = terms;
    set_request(asked);
    uint64_t mine = run, began = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    task = [recognizer recognitionTaskWithRequest:asked resultHandler:^(SFSpeechRecognitionResult *result, NSError *trouble) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (run != mine || request != asked) return;
            if (result) {
                heard_take(result.bestTranscription.formattedString, result.speechRecognitionMetadata != nil);
                app_wake_ui();
            }
            if (!result.isFinal && !trouble) return;
            if (state != DAW_SPEECH_LISTENING) return end(0);
            // Silence is reported as an error too.
            quick = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - began < HEARD_SHORT_MS * NSEC_PER_MSEC ? quick + 1 : 0;
            if (quick >= HEARD_TRIES) return end(heard_text().length ? DAW_ERR_SPEECH_CUT : DAW_ERR_SPEECH_MODEL);
            daw_log("info", "speech.again", (int32_t)trouble.code, "the recognizer ended by itself");
            heard_keep();
            recognize(terms);
        });
    }];
}

static void input_moved(NSArray<NSString *> *terms);

// Opens the chosen input, whose sound goes to `request`, whichever that is.
static int32_t open_mic(NSArray<NSString *> *terms) {
    engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    AudioDeviceID device = input_device_chosen();
    if (device == kAudioObjectUnknown) return DAW_ERR_NO_INPUT;
    if (input.audioUnit) AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device);
    AVAudioFormat *format = [input outputFormatForBus:0];
    if (format.sampleRate <= 0 || !format.channelCount) return DAW_ERR_NO_INPUT;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // its successor is only in macOS 27
    [input installTapOnBus:0 bufferSize:TAP_FRAMES format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        (void)when;
        os_unfair_lock_lock(&swap);
        SFSpeechAudioBufferRecognitionRequest *asked = request;
        os_unfair_lock_unlock(&swap);
        [asked appendAudioPCMBuffer:buffer];
        float peak = 0;
        const float *x = buffer.floatChannelData ? buffer.floatChannelData[0] : NULL;
        for (AVAudioFrameCount i = 0; x && i < buffer.frameLength; i++) peak = fmaxf(peak, fabsf(x[i * buffer.stride]));
        atomic_store(&level, peak);
    }];
#pragma clang diagnostic pop
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) return DAW_ERR_NO_INPUT;
    AVAudioEngine *open = engine;
    moved = [NSNotificationCenter.defaultCenter addObserverForName:AVAudioEngineConfigurationChangeNotification object:open queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        if (engine == open && !open.running && state == DAW_SPEECH_LISTENING) input_moved(terms);
    }];
    return 0;
}

// The input was unplugged or has another format, which stops the engine: it is opened anew, and nothing said is lost.
static void input_moved(NSArray<NSString *> *terms) {
    close_mic();
    [task cancel];
    heard_keep();
    if (++moves > MOST_MOVES || open_mic(terms)) return end(heard_text().length ? DAW_ERR_SPEECH_CUT : DAW_ERR_NO_INPUT);
    recognize(terms);
}

static void start_listening(NSArray<NSString *> *terms) {
    recognizer = recognizer ?: [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
    if (!recognizer.supportsOnDeviceRecognition || !recognizer.available) {
        recognizer = nil; // the next try asks anew, after Dictation was turned on
        return end(DAW_ERR_SPEECH_MODEL);
    }
    int32_t err = open_mic(terms);
    if (err) return end(err);
    quick = moves = 0;
    change(DAW_SPEECH_LISTENING, 0);
    recognize(terms);
}

// Both permissions, one question after the other, then listens if nobody has changed their mind.
static void permitted(uint64_t mine, NSArray<NSString *> *terms) {
    if (run != mine || state != DAW_SPEECH_ASKING) return;
    if (SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
        [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus said) {
            (void)said;
            dispatch_async(dispatch_get_main_queue(), ^{ permitted(mine, terms); });
        }];
        return;
    }
    if (SFSpeechRecognizer.authorizationStatus != SFSpeechRecognizerAuthorizationStatusAuthorized) return end(DAW_ERR_SPEECH_DENIED);
    AVAuthorizationStatus mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (mic == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            (void)ok;
            dispatch_async(dispatch_get_main_queue(), ^{ permitted(mine, terms); });
        }];
        return;
    }
    if (mic != AVAuthorizationStatusAuthorized) return end(DAW_ERR_MIC_DENIED);
    start_listening(terms);
}

static dispatch_queue_t mouth(void) {
    static dispatch_queue_t queue;
    if (!queue) queue = dispatch_queue_create("dev.blood.daw.speech", DISPATCH_QUEUE_SERIAL); // first on the main thread
    return queue;
}

// Whether something would hear it: an open input, a take, or the recognizer.
static bool overheard(void) { return input_now() || engine_take_open() || atomic_load(&hears); }

// Every EAR_MS while there is something to say or to silence. A voice that is told to stop before it has begun begins all
// the same, so it is told again until it has been silent for long enough.
static void look_after(void) {
    if (overheard()) words = nil;
    atomic_store(&saying, words != nil);
    bool other = said != words;
    if (other && voice.speaking) [voice stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    if (voice.speaking || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - since < BEGINS_MS * NSEC_PER_MSEC) return;
    if (other && words) {
        voice = [AVSpeechSynthesizer new];
        AVSpeechUtterance *text = [AVSpeechUtterance speechUtteranceWithString:words];
        text.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"]; // what the recognizer hears
        said = words;
        since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        [voice speakUtterance:text];
        return;
    }
    words = said = nil;
    dispatch_source_cancel(ear);
    ear = nil;
    atomic_store(&saying, false);
    atomic_store(&sounds, false);
}

static void want(NSString *text) {
    words = text;
    if (text && !ear) {
        atomic_store(&sounds, true);
        ear = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, mouth());
        dispatch_source_set_timer(ear, dispatch_time(DISPATCH_TIME_NOW, EAR_MS * NSEC_PER_MSEC), EAR_MS * NSEC_PER_MSEC, NSEC_PER_MSEC);
        dispatch_source_set_event_handler(ear, ^{ look_after(); });
        dispatch_resume(ear);
    }
    if (ear) look_after();
}

void daw_speech_say(const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSString *next = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!next.length || overheard()) return;
        atomic_store(&saying, true);
        dispatch_async(mouth(), ^{ want(next); });
    }
}

void daw_speech_hush(void) {
    if (atomic_load(&saying)) dispatch_sync(mouth(), ^{ want(nil); });
}

uint32_t daw_speech_saying(void) { return atomic_load(&saying); }

int32_t daw_speech_start(const uint8_t *terms, size_t len) {
    @autoreleasepool {
        if (state == DAW_SPEECH_ASKING || state == DAW_SPEECH_LISTENING || state == DAW_SPEECH_ENDING) return DAW_ERR_BUSY;
        // Without these texts the system ends the app instead of asking. A bare build/crimsound has none.
        for (NSString *key in @[ @"NSSpeechRecognitionUsageDescription", @"NSMicrophoneUsageDescription" ])
            if (![NSBundle.mainBundle objectForInfoDictionaryKey:key]) return DAW_ERR_SPEECH_BUNDLE;
        NSString *text = [[NSString alloc] initWithBytes:terms length:len encoding:NSUTF8StringEncoding] ?: @"";
        heard_forget();
        run++;
        bool late = atomic_load(&sounds);
        change(DAW_SPEECH_ASKING, 0);
        daw_speech_hush();
        uint64_t mine = run;
        NSArray<NSString *> *all = [text componentsSeparatedByString:@"\n"];
        if (!late) permitted(mine, all);
        // Its last sound is still in the room.
        else dispatch_after(dispatch_time(DISPATCH_TIME_NOW, FADES_MS * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ permitted(mine, all); });
        return status;
    }
}

void daw_speech_stop(void) {
    @autoreleasepool {
        if (state == DAW_SPEECH_ASKING) return end(0);
        if (state != DAW_SPEECH_LISTENING) return;
        close_mic();
        [request endAudio];
        change(DAW_SPEECH_ENDING, 0);
        uint64_t mine = run;
        // It may never say that it is finished.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LAST_WORDS_MS * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (run == mine && state == DAW_SPEECH_ENDING) end(0);
        });
    }
}

void daw_speech_cancel(void) {
    @autoreleasepool {
        if (state == DAW_SPEECH_IDLE) return;
        close_mic();
        [task cancel];
        task = nil;
        set_request(nil);
        run++;
        heard_forget();
        atomic_store(&hears, false);
        state = DAW_SPEECH_IDLE;
        status = 0;
    }
}

// The UI shell reports key presses but not releases, so the key is looked at until it is up.
int32_t daw_speech_hold(void) {
    @autoreleasepool {
        static dispatch_source_t watch;
        if (watch) return 0; // the key repeats
        NSEvent *e = NSApp.currentEvent;
        CGKeyCode code = e.type == NSEventTypeKeyDown ? e.keyCode : 9; // V
        uint64_t since = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(watch, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_MSEC), 15 * NSEC_PER_MSEC, 2 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(watch, ^{
            if (CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, code)) return;
            dispatch_source_cancel(watch);
            watch = nil;
            if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - since > TAP_MS * NSEC_PER_MSEC) daw_speech_stop();
        });
        dispatch_resume(watch);
        return 1;
    }
}

void daw_speech_settings(int32_t why) {
    @autoreleasepool {
        NSString *page = why == DAW_ERR_SPEECH_MODEL ? @"com.apple.Keyboard-Settings.extension?Dictation" :
                         why == DAW_ERR_SPEECH_DENIED ? @"com.apple.preference.security?Privacy_SpeechRecognition" :
                         why == DAW_ERR_MIC_DENIED ? @"com.apple.preference.security?Privacy_Microphone" : nil;
        if (!page) return;
        NSURL *url = [NSURL URLWithString:[@"x-apple.systempreferences:" stringByAppendingString:page]];
        if (![NSWorkspace.sharedWorkspace openURL:url]) daw_log("warn", "speech.settings", why, "System Settings did not open");
    }
}

int32_t daw_speech_state(int32_t *why, float *peak) {
    *why = status;
    *peak = atomic_load(&level);
    return state;
}

int64_t daw_speech_text(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *text = [heard_text() dataUsingEncoding:NSUTF8StringEncoding];
        if (out && text.length <= cap) memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}
