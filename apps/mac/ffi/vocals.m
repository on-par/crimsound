// One local render at a time. Never attach a late result to a different project.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSTask *render;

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

static void start_vocal(NSString *score, NSArray *batch, NSUInteger index, NSURL *folder) {
    NSString *preset = batch[index][@"words"];
    if (batch) score = batch[index][@"score"];
    if (render) {
        NSAlert *busy = notice(@"Rendering a local vocal", @"The WAV will open in Finder when ready.");
        [busy addButtonWithTitle:@"Keep Rendering"];
        [busy addButtonWithTitle:@"Cancel Render"];
        if (busy.runModal == NSAlertSecondButtonReturn && render.running) [render terminate];
        return;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *base = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *home = [base URLByAppendingPathComponent:@"CrimSound/Vocals"];
    NSURL *python = [home URLByAppendingPathComponent:@"env/bin/python"];
    NSString *script = [home URLByAppendingPathComponent:@"render.py"].path;
    if (![fm isExecutableFileAtPath:python.path] || ![fm fileExistsAtPath:script]) {
        [notice(@"Local vocals need setup", @"Run apps/mac/vocals/setup.sh from the CrimSound checkout first.") runModal];
        return;
    }
    NSString *lyrics = @"", *voice = @"", *wav = @"";
    BOOL convert = YES;
    if (preset) {
        lyrics = preset;
        convert = NO;
    } else if (score.length) {
        NSUInteger count = [score componentsSeparatedByString:@"\n"].count - 1;
        NSAlert *ask = notice(@"Sing the selected melody", [NSString stringWithFormat:
            @"Enter %lu English syllables separated by spaces. Use + to hold a vowel or leave blank for la.\n\nVocal: CHiAKi (DiffSinger). Credit as guide vocal if converted.", (unsigned long)count]);
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 350, 24)];
        field.placeholderString = @"One syllable per note";
        ask.accessoryView = field;
        ask.window.initialFirstResponder = field;
        [ask addButtonWithTitle:@"Sing"];
        [ask addButtonWithTitle:@"Sing + Convert…"];
        [ask addButtonWithTitle:@"Cancel"];
        NSModalResponse answer = ask.runModal;
        if (answer != NSAlertFirstButtonReturn && answer != NSAlertSecondButtonReturn) return;
        lyrics = field.stringValue;
        convert = answer == NSAlertSecondButtonReturn;
    } else {
        wav = choose(@"Select a dry vocal WAV up to 30 seconds, or cancel and select a MIDI clip to sing lyrics.", UTTypeWAV, nil);
        if (!wav) return;
    }
    if (convert) {
        voice = choose(@"Choose a trusted RVC v2 ONNX voice you have permission to use.", [UTType typeWithFilenameExtension:@"onnx"], home);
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
    render.arguments = @[@"-I", script, dir.path, score, lyrics, voice, wav];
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
                [notice(@"Vocal render failed", reason.length ? reason : @"Check the local voice installation.") runModal];
                return;
            }
            if (index + 1 < batch.count) {
                start_vocal(nil, batch, index+1, root);
                return;
            }
            if (batch.count > 1) [NSWorkspace.sharedWorkspace openURL:root];
            else [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[result]];
        });
    };
    if (![render launchAndReturnError:&error]) {
        render = nil;
        [[NSAlert alertWithError:error] runModal];
    }
}

void daw_app_vocal(const uint8_t *bytes, size_t len) {
    NSString *score = len ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{ start_vocal(score, nil, 0, nil); });
}

void daw_app_sing_phrases(const uint8_t *bytes, size_t len) {
    NSData *data = [NSData dataWithBytes:bytes length:len];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *batch = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (batch.count) start_vocal(nil, batch, 0, nil);
    });
}
