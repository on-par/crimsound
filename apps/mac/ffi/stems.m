// Splitting a song into stems with stems/split.py, a process of its own: one at a time, in the background. What is done
// waits here until the UI asks for it. Everything here belongs to the main thread.
#include "mac.h"
#include "local_setup.h"
#include <signal.h>
#include <stdlib.h>

void app_wake_ui(void); // window.m

@interface SplitSong : NSObject {
  @public
    NSString *folder;
    uint64_t job;
}
@end
@implementation SplitSong
@end

static NSTask *task;
static _Atomic pid_t running; // it, for the end of the app
static NSURL *work; // its folder
static int32_t percent;
static NSMutableArray<SplitSong *> *songs; // not collected yet

static LocalKit *stems_kit(void) {
    static LocalKit *kit;
    if (kit) return kit;
    kit = [LocalKit new];
    kit.slot = LOCAL_STEMS;
    kit.folder = @"Stems";
    kit.runner = @"split.py";
    kit.event = @"stems.setup";
    kit.room = 3000000000;
    kit.title = @"Stems";
    kit.name = @"stem splitting";
    kit.asks = @"To split songs on this Mac, CrimSound needs to install Demucs, a model that recognizes instruments, and the software that runs them. This happens once. It downloads about 700 MB and takes about 1.3 GB of space.\n\nYou can keep working while it installs. Your songs stay on this Mac.";
    kit.broken = @"Stem splitting could not be set up";
    kit.missing = @"Stem splitting is not set up yet";
    kit.ready = @"Stem splitting is ready";
    kit.goes_on = @"Everything is installed. Go on with the song you wanted to split?";
    kit.how = @"Select a song on the timeline, or none to choose a file, and choose File > Split into Stems.";
    return kit;
}

static void drop_folder(NSURL *folder) {
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtURL:folder error:&error]) daw_log("warn", "stems.folder", (int32_t)error.code, "what was split so far stays in the temporary folder");
}

static void stop_split(void) {
    pid_t pid = running;
    if (pid <= 0) return;
    kill(pid, SIGTERM);
    drop_folder(work);
}

static void failed(NSString *reason) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"The song could not be split";
    if (reason.length > 600) reason = [reason substringFromIndex:reason.length - 600];
    alert.informativeText = reason.length ? reason : @"The splitter stopped before it was done.";
    app_ask(alert, nil);
}

static void start_split(uint64_t job, NSString *path) {
    if (task) {
        NSAlert *busy = [NSAlert new];
        busy.messageText = @"A song is being split";
        busy.informativeText = @"Its stems go on tracks below it when they are ready.";
        [busy addButtonWithTitle:@"Keep Splitting"];
        [busy addButtonWithTitle:@"Stop"];
        NSTask *it = task;
        app_ask(busy, ^(NSInteger answer) { if (answer == NSAlertSecondButtonReturn && it.running) [it terminate]; });
        return;
    }
    LocalKit *kit = stems_kit();
    if (!local_ready(kit)) {
        local_set_up(kit, ^{ start_split(job, path); });
        return;
    }
    local_renew(kit);
    NSURL *home = local_home(kit);
    NSURL *folder = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[@"CrimSound-stems-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:&error]) {
        failed(error.localizedDescription);
        return;
    }
    NSURL *log = [folder URLByAppendingPathComponent:@"split.log"];
    [NSFileManager.defaultManager createFileAtPath:log.path contents:nil attributes:nil];
    NSPipe *said = [NSPipe pipe];
    NSTask *t = [NSTask new];
    t.executableURL = [home URLByAppendingPathComponent:@"env/bin/python"];
    t.arguments = @[@"-I", [home URLByAppendingPathComponent:kit.runner].path, folder.path, path];
    t.currentDirectoryURL = folder;
    t.standardInput = NSFileHandle.fileHandleWithNullDevice;
    t.standardOutput = said;
    t.standardError = [NSFileHandle fileHandleForWritingAtPath:log.path] ?: NSFileHandle.fileHandleWithNullDevice;
    said.fileHandleForReading.readabilityHandler = ^(NSFileHandle *from) {
        NSData *data = from.availableData;
        if (!data.length) { from.readabilityHandler = nil; return; }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        NSString *last = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        last = [last componentsSeparatedByString:@"\n"].lastObject;
        dispatch_async(dispatch_get_main_queue(), ^{ if (task == t && last.length && percent != last.intValue) { percent = last.intValue; app_wake_ui(); } });
    };
    t.terminationHandler = ^(NSTask *ended) {
        running = 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            task = nil;
            if (ended.terminationReason == NSTaskTerminationReasonUncaughtSignal || ended.terminationStatus) {
                NSString *reason = [NSString stringWithContentsOfURL:log encoding:NSUTF8StringEncoding error:nil];
                // One that was stopped was meant to be.
                bool stopped = ended.terminationReason == NSTaskTerminationReasonUncaughtSignal && ended.terminationStatus == SIGTERM;
                daw_log(stopped ? "info" : "error", "stems.split", ended.terminationStatus, stopped ? "stopped" : "failed");
                drop_folder(folder);
                app_wake_ui();
                if (!stopped) failed(reason);
                return;
            }
            SplitSong *song = [SplitSong new];
            song->folder = folder.path;
            song->job = job;
            if (!songs) songs = [NSMutableArray array];
            [songs addObject:song];
            app_wake_ui();
        });
    };
    if (![t launchAndReturnError:&error]) {
        said.fileHandleForReading.readabilityHandler = nil;
        drop_folder(folder);
        failed(error.localizedDescription);
        return;
    }
    task = t;
    work = folder;
    percent = 0;
    running = t.processIdentifier;
    if (!t.running) running = 0; // it ended before we could say so
    static dispatch_once_t once;
    dispatch_once(&once, ^{ atexit(stop_split); });
}

void daw_app_split(uint64_t job, const uint8_t *path, size_t len) {
    NSString *song = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    if (![song hasPrefix:@"/"]) song = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:song ?: @""];
    dispatch_async(dispatch_get_main_queue(), ^{ start_split(job, song); });
}

int64_t daw_app_next_split(uint64_t *job, int32_t *now, uint8_t *out, size_t cap) {
    @autoreleasepool {
        *now = task ? percent : -1;
        while (songs.count) {
            SplitSong *song = songs.firstObject;
            [songs removeObjectAtIndex:0];
            NSData *bytes = [song->folder dataUsingEncoding:NSUTF8StringEncoding];
            if (!bytes.length || bytes.length > cap) {
                daw_log("warn", "stems.split", DAW_ERR_LIMIT, "the path of the stems is too long");
                continue;
            }
            *job = song->job;
            memcpy(out, bytes.bytes, bytes.length);
            return (int64_t)bytes.length;
        }
        return 0;
    }
}

uint32_t daw_app_stems_state(void) {
    @autoreleasepool { return local_state(stems_kit()); }
}

void daw_app_stems_setup(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ local_set_up(stems_kit(), nil); });
}
