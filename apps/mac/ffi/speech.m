// Speech to text, on this Mac: what the chosen input hears goes to Apple's recognizer, which is told never to send it
// anywhere, and what it has understood so far comes back as text. The sound is not kept.
//
// All of it is on the main thread but for the tap, which only hands buffers on.
#include "input.h"
#include "internal.h"
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Speech/Speech.h>

void app_wake_ui(void); // window.m

enum { TAP_FRAMES = 1024, LONGEST_S = 120, LAST_WORDS_MS = 1500, TAP_MS = 400 };

static int32_t state = DAW_SPEECH_IDLE, status;
static uint64_t run;
static NSString *heard = @"";
static AVAudioEngine *engine;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request;
static SFSpeechRecognitionTask *task;
static _Atomic float level;

static void change(int32_t to, int32_t why) {
    state = to;
    status = why;
    if (why) daw_log("warn", "speech", why, "speech recognition stopped");
    app_wake_ui();
}

static void close_mic(void) {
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
    request = nil;
    run++;
    change(why ? DAW_SPEECH_IDLE : DAW_SPEECH_DONE, why);
}

static void start_listening(NSArray<NSString *> *terms) {
    recognizer = recognizer ?: [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
    if (!recognizer.supportsOnDeviceRecognition) return end(DAW_ERR_SPEECH_MODEL);
    if (!recognizer.available) return end(DAW_ERR_SPEECH_MODEL);
    engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    AudioDeviceID device = input_device_chosen();
    if (device == kAudioObjectUnknown) return end(DAW_ERR_NO_INPUT);
    if (input.audioUnit) AudioUnitSetProperty(input.audioUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device);
    AVAudioFormat *format = [input outputFormatForBus:0];
    if (format.sampleRate <= 0 || !format.channelCount) return end(DAW_ERR_NO_INPUT);
    SFSpeechAudioBufferRecognitionRequest *asked = [SFSpeechAudioBufferRecognitionRequest new];
    asked.requiresOnDeviceRecognition = YES;
    asked.shouldReportPartialResults = YES;
    asked.addsPunctuation = NO;
    asked.contextualStrings = terms;
    request = asked;
    uint64_t mine = run;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // its successor is only in macOS 27
    [input installTapOnBus:0 bufferSize:TAP_FRAMES format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        (void)when;
        [asked appendAudioPCMBuffer:buffer];
        float peak = 0;
        const float *x = buffer.floatChannelData ? buffer.floatChannelData[0] : NULL;
        for (AVAudioFrameCount i = 0; x && i < buffer.frameLength; i++) peak = fmaxf(peak, fabsf(x[i * buffer.stride]));
        atomic_store(&level, peak);
    }];
#pragma clang diagnostic pop
    NSError *error = nil;
    if (![engine startAndReturnError:&error]) return end(DAW_ERR_NO_INPUT);
    task = [recognizer recognitionTaskWithRequest:asked resultHandler:^(SFSpeechRecognitionResult *result, NSError *trouble) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (run != mine) return;
            if (result) {
                heard = result.bestTranscription.formattedString ?: heard;
                app_wake_ui();
            }
            // Silence is reported as an error too, and then there is simply no text.
            if (result.isFinal || trouble) end(trouble && !heard.length && state == DAW_SPEECH_LISTENING ? DAW_ERR_SPEECH_MODEL : 0);
        });
    }];
    change(DAW_SPEECH_LISTENING, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)LONGEST_S * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (run == mine && state == DAW_SPEECH_LISTENING) daw_speech_stop();
    });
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

int32_t daw_speech_start(const uint8_t *terms, size_t len) {
    @autoreleasepool {
        if (state == DAW_SPEECH_ASKING || state == DAW_SPEECH_LISTENING || state == DAW_SPEECH_ENDING) return DAW_ERR_BUSY;
        // Without these texts the system ends the app instead of asking. A bare build/crimsound has none.
        for (NSString *key in @[ @"NSSpeechRecognitionUsageDescription", @"NSMicrophoneUsageDescription" ])
            if (![NSBundle.mainBundle objectForInfoDictionaryKey:key]) return DAW_ERR_SPEECH_BUNDLE;
        NSString *text = [[NSString alloc] initWithBytes:terms length:len encoding:NSUTF8StringEncoding] ?: @"";
        heard = @"";
        run++;
        change(DAW_SPEECH_ASKING, 0);
        permitted(run, [text componentsSeparatedByString:@"\n"]);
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
        request = nil;
        run++;
        heard = @"";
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

int32_t daw_speech_state(int32_t *why, float *peak) {
    *why = status;
    *peak = atomic_load(&level);
    return state;
}

int64_t daw_speech_text(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *text = [heard dataUsingEncoding:NSUTF8StringEncoding];
        if (out && text.length <= cap) memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}
