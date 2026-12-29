// One local render at a time. What it sang waits here until the UI asks for it. The UI gave the job its number, and
// with it tells whether the song that asked is still open. Everything here belongs to the main thread.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

bool vocals_ready(void); // vocals_setup.m
NSURL *vocals_home(void);
void vocals_set_up(dispatch_block_t then);
void vocals_renew(void);
NSString *vocals_voice(void); // vocals_voices.m
NSString *vocals_add_converter(void);
void app_wake_ui(void); // window.m

@interface SungPart : NSObject {
  @public
    NSString *path;
    uint64_t job, part;
}
@end
@implementation SungPart
@end

static NSTask *render;
static NSMutableArray<SungPart *> *sung; // not collected yet

// All parts of a job at once, so that they become one step of undo.
static void hand_over(NSArray<SungPart *> *done) {
    if (!sung) sung = [NSMutableArray array];
    [sung addObjectsFromArray:done];
    if (done.count) app_wake_ui();
}

static NSAlert *notice(NSString *title, NSString *detail) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = detail;
    return alert;
}

static NSString *choose(NSString *message, UTType *type, NSURL *folder) {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = message;
    panel.allowedContentTypes = @[type];
    if (folder) panel.directoryURL = folder;
    return panel.runModal == NSModalResponseOK ? panel.URL.path : nil;
}

// The voice for a recording, after asking. Only a converter can do this. The one chosen last is offered first.
static NSString *converter(void) {
    NSString *voice = vocals_voice();
    if ([voice hasPrefix:@"sing:"]) return vocals_add_converter();
    NSAlert *ask = notice([NSString stringWithFormat:@"Convert to “%@”?", voice.lastPathComponent.stringByDeletingPathExtension], @"The audio keeps its words, pitch and timing.");
    [ask addButtonWithTitle:@"Convert"];
    [ask addButtonWithTitle:@"Other Voice…"];
    [ask addButtonWithTitle:@"Cancel"];
    NSModalResponse answer = ask.runModal;
    if (answer == NSAlertThirdButtonReturn) return nil;
    return answer == NSAlertSecondButtonReturn ? vocals_add_converter() : voice;
}

// `job` is what render.py reads as job.json, without the voice: phrases to sing, or `wav`, which may be missing, to convert.
static void start_vocal(uint64_t number, NSDictionary *job) {
    if (render) {
        NSAlert *busy = notice(@"A vocal is being rendered", @"It goes on a track, in time with the song, when it is ready.");
        [busy addButtonWithTitle:@"Keep Rendering"];
        [busy addButtonWithTitle:@"Cancel Render"];
        if (busy.runModal == NSAlertSecondButtonReturn && render.running) [render terminate];
        return;
    }
    if (!vocals_ready()) {
        vocals_set_up(^{ start_vocal(number, job); });
        return;
    }
    NSURL *home = vocals_home();
    vocals_renew();
    NSMutableDictionary *full = [job mutableCopy];
    NSUInteger count = [job[@"phrases"] count];
    if (!count) {
        count = 1;
        if (![job[@"wav"] length]) full[@"wav"] = choose(@"Select a dry vocal WAV up to 30 seconds. The result goes to the playhead. To sing a melody or convert audio in its place, cancel and select its clip.", UTTypeWAV, nil);
        if (!full[@"wav"]) return;
        full[@"voice"] = converter();
    } else full[@"voice"] = vocals_voice();
    if (!full[@"voice"]) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *dir = [home URLByAppendingPathComponent:[@"Renders/" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *error = nil;
    if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&error]
        || ![[NSJSONSerialization dataWithJSONObject:full options:0 error:&error] writeToURL:[dir URLByAppendingPathComponent:@"job.json"] options:0 error:&error]) {
        [[NSAlert alertWithError:error] runModal];
        return;
    }
    render = [NSTask new];
    render.executableURL = [home URLByAppendingPathComponent:@"env/bin/python"];
    render.arguments = @[@"-I", [home URLByAppendingPathComponent:@"render.py"].path, dir.path];
    render.currentDirectoryURL = dir;
    NSURL *log = [dir URLByAppendingPathComponent:@"render.log"];
    [fm createFileAtPath:log.path contents:nil attributes:nil];
    render.standardError = [NSFileHandle fileHandleForWritingAtPath:log.path] ?: NSFileHandle.fileHandleWithNullDevice;
    render.terminationHandler = ^(NSTask *task) {
        dispatch_async(dispatch_get_main_queue(), ^{
            render = nil;
            if (task.terminationReason == NSTaskTerminationReasonUncaughtSignal) return;
            // If one fails, those before it are there.
            NSMutableArray<SungPart *> *done = [NSMutableArray array];
            for (NSUInteger i = 0; i < count; i++) {
                NSString *path = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%lu.wav", (unsigned long)i + 1]].path;
                if (![fm fileExistsAtPath:path]) break;
                SungPart *p = [SungPart new];
                p->path = path;
                p->job = number;
                p->part = i;
                [done addObject:p];
            }
            hand_over(done);
            if (!task.terminationStatus && done.count == count) return;
            NSString *reason = [NSString stringWithContentsOfURL:log encoding:NSUTF8StringEncoding error:nil];
            if (reason.length > 600) reason = [reason substringFromIndex:reason.length - 600];
            [notice(done.count ? @"Only a part of the vocal was rendered" : @"Vocal render failed", reason.length ? reason : @"Check the local voice installation.") runModal];
        });
    };
    if (![render launchAndReturnError:&error]) {
        render = nil;
        [[NSAlert alertWithError:error] runModal];
    }
}

void daw_app_vocal(uint64_t job, const uint8_t *bytes, size_t len, const uint8_t *path, size_t path_len) {
    NSString *part = len ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] : nil;
    NSString *wav = path_len ? [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{ start_vocal(job, @{@"part": part ?: @"", @"wav": wav ?: @""}); });
}

void daw_app_sing_phrases(uint64_t job, const uint8_t *bytes, size_t len) {
    NSData *data = [NSData dataWithBytes:bytes length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSDictionary *all = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([all[@"phrases"] count]) start_vocal(job, all);
    });
}

int64_t daw_app_next_vocal(uint64_t *job, uint64_t *part, uint8_t *out, size_t cap) {
    @autoreleasepool {
        while (sung.count) {
            SungPart *p = sung.firstObject;
            [sung removeObjectAtIndex:0];
            NSData *bytes = [p->path dataUsingEncoding:NSUTF8StringEncoding];
            if (!bytes.length || bytes.length > cap) {
                daw_log("warn", "app.vocal", DAW_ERR_LIMIT, "the path of a vocal is too long");
                continue;
            }
            *job = p->job;
            *part = p->part;
            memcpy(out, bytes.bytes, bytes.length);
            return (int64_t)bytes.length;
        }
        return 0;
    }
}
