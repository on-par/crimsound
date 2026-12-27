// Speech to text, on this iPhone: what the microphone hears goes to Apple's recognizer, which is told never to send it
// anywhere, and only the text comes back. The sound is not kept. If the iPhone cannot do that by itself, it does not
// listen at all.
//
// All of it is on the main thread but for the tap, which only hands buffers on.
#import "speech.h"
#include "../../../packages/engine/ffi/internal.h"
#include "../../../packages/listen/ffi/heard.h"
#import <AVFAudio/AVFAudio.h>
#import <AVFoundation/AVFoundation.h>
#import <Speech/Speech.h>
#import <UIKit/UIKit.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <time.h>

enum { TAP_FRAMES = 1024, LAST_WORDS_MS = 1500 };

static int32_t state = SPEECH_IDLE, status;
static uint64_t run;
static AVAudioEngine *engine;
static SFSpeechRecognizer *recognizer;
static SFSpeechAudioBufferRecognitionRequest *request; // the tap reads it too, so under `swap`
static os_unfair_lock swap = OS_UNFAIR_LOCK_INIT;
static SFSpeechRecognitionTask *task;
static int quick; // recognizers in a row that ended as soon as they were there
static NSTimer *meter;
static _Atomic float level;
static void (^on_news)(void);

static void change(int32_t to, int32_t why) {
    state = to;
    status = why;
    // Not at once: the app may be asking for this in the middle of an event.
    dispatch_async(dispatch_get_main_queue(), ^{ if (on_news) on_news(); });
}

static void set_request(SFSpeechAudioBufferRecognitionRequest *to) {
    os_unfair_lock_lock(&swap);
    request = to;
    os_unfair_lock_unlock(&swap);
}

static void close_mic(void) {
    [meter invalidate];
    meter = nil;
    if (!engine) return;
    [engine.inputNode removeTapOnBus:0];
    [engine stop];
    engine = nil;
    atomic_store(&level, 0);
    NSError *error = nil;
    if (![AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error])
        daw_log("warn", "speech.release", (int32_t)error.code, "");
}

static void end(int32_t why) {
    close_mic();
    [task cancel];
    task = nil;
    set_request(nil);
    run++;
    if (why && why != SPEECH_PERMITTED) daw_log("warn", "speech", why, "speech recognition stopped");
    change(why ? SPEECH_IDLE : SPEECH_DONE, why);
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
                if (on_news) on_news();
            }
            if (!result.isFinal && !trouble) return;
            if (state != SPEECH_LISTENING) return end(0);
            // Silence is reported as an error too.
            quick = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - began < HEARD_SHORT_MS * NSEC_PER_MSEC ? quick + 1 : 0;
            if (quick >= HEARD_TRIES) return end(heard_text().length ? 0 : SPEECH_NO_MODEL);
            daw_log("info", "speech.again", (int32_t)trouble.code, "the recognizer ended by itself");
            heard_keep();
            recognize(terms);
        });
    }];
}

static void start_listening(NSArray<NSString *> *terms) {
    recognizer = recognizer ?: [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
    if (!recognizer.supportsOnDeviceRecognition || !recognizer.available) return end(SPEECH_NO_MODEL);
    // The player keeps its device open for a while after a stop, and gives the audio session back when it closes it.
    daw_audio_stop();
    output_stop();
    output_start();
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *error = nil;
    if (![session setCategory:AVAudioSessionCategoryRecord error:&error] || ![session setActive:YES error:&error]) {
        daw_log("warn", "speech.activate", (int32_t)error.code, "");
        return end(SPEECH_NO_INPUT);
    }
    engine = [AVAudioEngine new];
    AVAudioInputNode *input = engine.inputNode;
    AVAudioFormat *format = [input outputFormatForBus:0];
    if (format.sampleRate <= 0 || !format.channelCount) return end(SPEECH_NO_INPUT);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations" // its successor is only in iOS 27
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
    if (![engine startAndReturnError:&error]) {
        daw_log("warn", "speech.start", (int32_t)error.code, "");
        return end(SPEECH_NO_INPUT);
    }
    meter = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { (void)t; if (on_news) on_news(); }];
    quick = 0;
    change(SPEECH_LISTENING, 0);
    recognize(terms);
}

// Asks for what has not been asked yet, one question after the other. The button is no longer held after that, so it
// does not begin to listen by itself.
static void ask(uint64_t mine) {
    if (run != mine || state != SPEECH_ASKING) return;
    if (SFSpeechRecognizer.authorizationStatus == SFSpeechRecognizerAuthorizationStatusNotDetermined) {
        [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus said) {
            (void)said;
            dispatch_async(dispatch_get_main_queue(), ^{ ask(mine); });
        }];
        return;
    }
    if (SFSpeechRecognizer.authorizationStatus != SFSpeechRecognizerAuthorizationStatusAuthorized) return end(SPEECH_DENIED);
    AVAuthorizationStatus mic = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (mic == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL ok) {
            (void)ok;
            dispatch_async(dispatch_get_main_queue(), ^{ ask(mine); });
        }];
        return;
    }
    end(mic == AVAuthorizationStatusAuthorized ? SPEECH_PERMITTED : SPEECH_NO_MIC);
}

void crimsound_speech_start(const uint8_t *terms, size_t len) {
    @autoreleasepool {
        if (state == SPEECH_ASKING || state == SPEECH_LISTENING || state == SPEECH_ENDING) return;
        heard_forget();
        run++;
        change(SPEECH_ASKING, 0);
        if (SFSpeechRecognizer.authorizationStatus != SFSpeechRecognizerAuthorizationStatusAuthorized ||
            [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) return ask(run);
        NSString *text = [[NSString alloc] initWithBytes:terms length:len encoding:NSUTF8StringEncoding] ?: @"";
        start_listening([text componentsSeparatedByString:@"\n"]);
    }
}

void crimsound_speech_stop(void) {
    @autoreleasepool {
        // While iOS asks, there is nothing to stop.
        if (state != SPEECH_LISTENING) return;
        close_mic();
        [request endAudio];
        change(SPEECH_ENDING, 0);
        uint64_t mine = run;
        // It may never say that it is finished.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LAST_WORDS_MS * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (run == mine && state == SPEECH_ENDING) end(0);
        });
    }
}

void crimsound_speech_cancel(void) {
    @autoreleasepool {
        if (state != SPEECH_LISTENING && state != SPEECH_ENDING) return;
        close_mic();
        [task cancel];
        task = nil;
        set_request(nil);
        run++;
        heard_forget();
        change(SPEECH_IDLE, 0);
    }
}

int32_t crimsound_speech_state(int32_t *why, float *peak) {
    *why = status;
    *peak = atomic_load(&level);
    return state;
}

int64_t crimsound_speech_text(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *text = [heard_text() dataUsingEncoding:NSUTF8StringEncoding];
        if (out && text.length <= cap) memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}

uint64_t crimsound_speech_clock(void) { return (uint64_t)(NSDate.date.timeIntervalSince1970 * 1000); }
uint32_t crimsound_speech_random(void) { return arc4random(); }

void speech_begin(void (^news)(void)) {
    on_news = [news copy];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    // Nobody is listened to out of sight, nor during a call. What was said until then is kept.
    void (^leave)(NSNotification *) = ^(NSNotification *n) { (void)n; crimsound_speech_stop(); };
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:leave];
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if ([n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan) crimsound_speech_stop();
    }];
    // The microphone's format changes with headphones, and the tap has the old one.
    [nc addObserverForName:AVAudioEngineConfigurationChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (n.object == engine) crimsound_speech_stop();
    }];
}
