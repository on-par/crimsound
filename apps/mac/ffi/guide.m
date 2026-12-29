// The voice of a guide track: texts become WAV files, spoken by the voice of this Mac and heard by nobody. macOS hands
// over the sound in pieces, on the main thread and only while that is free, so whoever asks waits for it by asking again.
#include "daw_mac.h"
#include "mac.h"
#import <AVFoundation/AVFoundation.h>

void app_wake_ui(void); // window.m

enum { WAITS_S = 15 }; // and a second for each text, which takes a fraction of that
static const float COUNT_RATE = 0.58f; // numbers have only a beat

static NSArray<AVSpeechSynthesizer *> *voices;
static NSURL *folder;
static NSUInteger left;
static int32_t status;
static uint64_t run;

static NSURL *file_of(NSUInteger ix) { return [folder URLByAppendingPathComponent:[NSString stringWithFormat:@"%lu.wav", (unsigned long)ix]]; }

static void finish(int32_t why) {
    run++;
    left = 0;
    status = why;
    voices = nil;
    daw_log(why ? "warn" : "info", "guide.speak", why, why ? "the voice did not answer" : "spoken");
    app_wake_ui();
}

void daw_speech_render_cancel(void) {
    @autoreleasepool {
        run++;
        left = 0;
        status = 0;
        voices = nil;
        if (folder) [NSFileManager.defaultManager removeItemAtURL:folder error:nil];
        folder = nil;
    }
}

static AVSpeechSynthesizer *speak(NSString *text, NSURL *to, uint64_t mine) {
    AVSpeechSynthesizer *voice = [AVSpeechSynthesizer new];
    AVSpeechUtterance *words = [AVSpeechUtterance speechUtteranceWithString:text];
    words.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"en-US"];
    if (text.integerValue > 0) words.rate = COUNT_RATE;
    __block AVAudioFile *file;
    __block bool over = false;
    [voice writeUtterance:words toBufferCallback:^(AVAudioBuffer *piece) {
        if (over || ![piece isKindOfClass:AVAudioPCMBuffer.class]) return;
        AVAudioPCMBuffer *sound = (AVAudioPCMBuffer *)piece;
        if (sound.frameLength) {
            if (!file) file = [[AVAudioFile alloc] initForWriting:to settings:sound.format.settings commonFormat:sound.format.commonFormat interleaved:sound.format.interleaved error:nil];
            [file writeFromBuffer:sound error:nil];
            return;
        }
        // An empty one is the last. Letting go of the file closes it.
        over = true;
        file = nil;
        dispatch_async(dispatch_get_main_queue(), ^{ if (run == mine && --left == 0) finish(0); });
    }];
    return voice;
}

int32_t daw_speech_render(const uint8_t *texts, size_t len) {
    @autoreleasepool {
        daw_speech_render_cancel();
        NSString *all = [[NSString alloc] initWithBytes:texts length:len encoding:NSUTF8StringEncoding];
        NSURL *fresh = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"CrimSound-guide-" stringByAppendingString:NSUUID.UUID.UUIDString]];
        if (!all.length || ![NSFileManager.defaultManager createDirectoryAtURL:fresh withIntermediateDirectories:YES attributes:nil error:nil]) return DAW_ERR_SPEECH_RENDER;
        folder = fresh;
        NSArray<NSString *> *lines = [all componentsSeparatedByString:@"\n"];
        uint64_t mine = run;
        left = lines.count;
        NSMutableArray<AVSpeechSynthesizer *> *speaking = [NSMutableArray array];
        for (NSUInteger i = 0; i < lines.count; i++) [speaking addObject:speak(lines[i], file_of(i), mine)];
        voices = speaking; // one that nobody holds falls silent
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (WAITS_S + (int64_t)lines.count) * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (run == mine) finish(DAW_ERR_SPEECH_RENDER); });
        return 0;
    }
}

int32_t daw_speech_rendered(void) { return left ? 1 : status; }

int64_t daw_speech_render_file(uint32_t ix, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (!folder || ![NSFileManager.defaultManager fileExistsAtPath:file_of(ix).path]) return 0;
        NSData *path = [file_of(ix).path dataUsingEncoding:NSUTF8StringEncoding];
        if (path.length > cap) return 0;
        memcpy(out, path.bytes, path.length);
        return (int64_t)path.length;
    }
}
