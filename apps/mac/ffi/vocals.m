// One local render at a time. What it sang waits here until the UI asks for it. The UI gave the job its number, and
// with it tells whether the song that asked is still open. Everything here belongs to the main thread.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

bool vocals_ready(void); // vocals_setup.m
NSURL *vocals_home(void);
void vocals_set_up(dispatch_block_t then);
void vocals_renew(void);
NSPopUpButton *vocals_voice_menu(NSRect frame); // vocals_voices.m
NSString *vocals_voice(void);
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

// `score` has a line for each note: start, end and pitch; or, with `wav`, which frames of it to convert.
// `voice` is nil until it is chosen, and the same for all of a batch. `wav` is what to convert, if that is known.
static void start_vocal(uint64_t job, NSString *score, NSString *wav, NSString *voice, NSArray *batch, NSUInteger index, NSURL *folder, NSArray<SungPart *> *done) {
    NSString *preset = batch[index][@"words"];
    if (batch) score = batch[index][@"score"];
    if (render) {
        NSAlert *busy = notice(@"Rendering a local vocal", @"It goes on a track, in time with the song, when it is ready.");
        [busy addButtonWithTitle:@"Keep Rendering"];
        [busy addButtonWithTitle:@"Cancel Render"];
        if (busy.runModal == NSAlertSecondButtonReturn && render.running) [render terminate];
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (!vocals_ready()) {
        vocals_set_up(^{ start_vocal(job, score, wav, voice, batch, index, folder, done); });
        return;
    }
    NSURL *home = vocals_home();
    NSURL *python = [home URLByAppendingPathComponent:@"env/bin/python"];
    NSString *script = [home URLByAppendingPathComponent:@"render.py"].path;
    vocals_renew();
    NSString *lyrics = @"";
    if (preset) {
        lyrics = preset;
        if (!voice) voice = vocals_voice();
    } else if (score.length && !wav.length) {
        NSUInteger count = [score componentsSeparatedByString:@"\n"].count - 1;
        NSAlert *ask = notice(@"Sing the selected melody", [NSString stringWithFormat:
            @"Enter %lu English syllables: spaces between words, hyphens inside them (to-mor-row). Use + to hold a vowel or leave blank for la.\n\nCredit CHiAKi as “Vocal: CHiAKi (DiffSinger)”, or as guide vocal if converted.", (unsigned long)count]);
        NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 350, 58)];
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 34, 350, 24)];
        field.placeholderString = @"One syllable per note";
        NSTextField *label = [NSTextField labelWithString:@"Voice"];
        label.frame = NSMakeRect(0, 5, 44, 18);
        [panel addSubview:field];
        [panel addSubview:label];
        [panel addSubview:vocals_voice_menu(NSMakeRect(44, 0, 308, 26))];
        ask.accessoryView = panel;
        ask.window.initialFirstResponder = field;
        [ask addButtonWithTitle:@"Sing"];
        [ask addButtonWithTitle:@"Cancel"];
        if (ask.runModal != NSAlertFirstButtonReturn) return;
        lyrics = field.stringValue;
        voice = vocals_voice();
    } else {
        if (!wav.length) wav = choose(@"Select a dry vocal WAV up to 30 seconds. The result goes to the playhead. To sing a melody or convert audio in its place, cancel and select its clip.", UTTypeWAV, nil);
        if (!wav) return;
        // Only a converter can do this. The one chosen last is taken after asking.
        voice = vocals_voice();
        if (![voice hasPrefix:@"sing:"]) {
            NSAlert *ask = notice([NSString stringWithFormat:@"Convert to “%@”?", voice.lastPathComponent.stringByDeletingPathExtension], @"The audio keeps its words, pitch and timing.");
            [ask addButtonWithTitle:@"Convert"];
            [ask addButtonWithTitle:@"Other Voice…"];
            [ask addButtonWithTitle:@"Cancel"];
            NSModalResponse answer = ask.runModal;
            if (answer == NSAlertThirdButtonReturn) return;
            if (answer == NSAlertSecondButtonReturn) voice = vocals_add_converter();
        } else voice = vocals_add_converter();
        if (!voice) return;
    }
    NSURL *root = folder ?: [home URLByAppendingPathComponent:[@"Renders/" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSURL *dir = batch ? [root URLByAppendingPathComponent:[NSString stringWithFormat:@"%03lu - frame %@", (unsigned long)index+1, batch[index][@"frame"]]] : root;
    NSError *error = nil;
    if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
        [[NSAlert alertWithError:error] runModal];
        return;
    }
    render = [NSTask new];
    render.executableURL = python;
    render.arguments = @[@"-I", script, dir.path, score ?: @"", lyrics, voice, wav ?: @""];
    render.currentDirectoryURL = dir;
    NSURL *log = [dir URLByAppendingPathComponent:@"render.log"];
    [fm createFileAtPath:log.path contents:nil attributes:nil];
    render.standardError = [NSFileHandle fileHandleForWritingAtPath:log.path] ?: NSFileHandle.fileHandleWithNullDevice;
    render.terminationHandler = ^(NSTask *task) {
        dispatch_async(dispatch_get_main_queue(), ^{
            render = nil;
            if (task.terminationReason == NSTaskTerminationReasonUncaughtSignal) return;
            NSURL *result = [dir URLByAppendingPathComponent:@"Vocal.wav"];
            if (task.terminationStatus || ![fm fileExistsAtPath:result.path]) {
                NSString *reason = [NSString stringWithContentsOfURL:log encoding:NSUTF8StringEncoding error:nil];
                if (reason.length > 600) reason = [reason substringFromIndex:reason.length - 600];
                hand_over(done);
                [notice(@"Vocal render failed", reason.length ? reason : @"Check the local voice installation.") runModal];
                return;
            }
            SungPart *p = [SungPart new];
            p->path = result.path;
            p->job = job;
            p->part = index;
            NSArray *all = [done arrayByAddingObject:p];
            if (index + 1 < batch.count) start_vocal(job, nil, nil, voice, batch, index+1, root, all);
            else hand_over(all);
        });
    };
    if (![render launchAndReturnError:&error]) {
        render = nil;
        [[NSAlert alertWithError:error] runModal];
    }
}

void daw_app_vocal(uint64_t job, const uint8_t *bytes, size_t len, const uint8_t *path, size_t path_len) {
    NSString *score = len ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] : @"";
    NSString *wav = path_len ? [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{ start_vocal(job, score, wav, nil, nil, 0, nil, @[]); });
}

void daw_app_sing_phrases(uint64_t job, const uint8_t *bytes, size_t len) {
    NSData *data = [NSData dataWithBytes:bytes length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *batch = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (batch.count) start_vocal(job, nil, nil, nil, batch, 0, nil, @[]);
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
