// Getting the software and voices of local vocals: asks once, runs vocals/setup.sh out of sight, and shows how far it
// is in a small window that is not modal, so that work goes on. Everything here belongs to the main thread.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

bool vocals_ready(void); // all four are for vocals.m too
void vocals_refresh(void);
NSURL *vocals_home(void);
void vocals_set_up(dispatch_block_t then);

static const long long ROOM = 2500000000; // what it takes at its peak, with some to spare
static _Atomic pid_t running;             // the script, and with it its process group

NSURL *vocals_home(void) {
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [base URLByAppendingPathComponent:@"CrimSound/Vocals"];
}

bool vocals_ready(void) {
    NSString *home = vocals_home().path;
    // setup.sh puts render.py there last.
    return [NSFileManager.defaultManager isExecutableFileAtPath:[home stringByAppendingPathComponent:@"env/bin/python"]]
        && [NSFileManager.defaultManager fileExistsAtPath:[home stringByAppendingPathComponent:@"render.py"]];
}

static NSString *setup_script(void);

// An app that was updated brings a newer render.py than the one its setup once installed.
void vocals_refresh(void) {
    NSString *script = setup_script();
    if (!script || !vocals_ready()) return;
    NSString *there = [vocals_home().path stringByAppendingPathComponent:@"render.py"];
    NSData *ours = [NSData dataWithContentsOfFile:[script.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"render.py"]];
    if (!ours.length || [ours isEqualToData:[NSData dataWithContentsOfFile:there]]) return;
    NSError *error = nil;
    if (![ours writeToFile:there options:NSDataWritingAtomic error:&error]) daw_log("warn", "vocals.setup", (int32_t)error.code, "render.py could not be updated");
}

// In the bundle, or in the checkout that the program was built or started in.
static NSString *setup_script(void) {
    NSString *beside = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
    NSArray<NSString *> *places = @[
        [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Vocals"],
        [beside stringByAppendingPathComponent:@"../apps/mac/vocals"], [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"apps/mac/vocals"]
    ];
    for (NSString *place in places) {
        NSString *script = [place stringByAppendingPathComponent:@"setup.sh"];
        if ([NSFileManager.defaultManager fileExistsAtPath:script]) return script;
    }
    return nil;
}

// Bash alone would leave the download it waits for. NSTask gives each task a group of its own.
static void stop_script(void) {
    pid_t pid = running;
    if (pid <= 0) return;
    if (getpgid(pid) == pid) killpg(pid, SIGTERM);
    else kill(pid, SIGTERM);
}

@interface VocalSetup : NSObject <NSWindowDelegate>
@property NSPanel *panel;
@property NSTextField *title, *detail;
@property NSProgressIndicator *bar;
@property NSButton *yes, *no;
@property NSTimer *timer;
@property NSTask *task;
@property id<NSObject> activity;
@property (copy) dispatch_block_t then; // what the user wanted to do when it turned out to be missing
@property NSString *step, *grows;
@property long long whole;
@property BOOL cancelled, failed;
@end

@implementation VocalSetup
- (void)open {
    if (!self.panel) {
        NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 132) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        p.title = @"Local Vocals";
        p.releasedWhenClosed = NO;
        p.floatingPanel = YES;
        p.delegate = self;
        self.title = [NSTextField labelWithString:@""];
        self.title.font = [NSFont boldSystemFontOfSize:13];
        self.title.frame = NSMakeRect(20, 100, 380, 18);
        self.detail = [NSTextField wrappingLabelWithString:@""];
        self.detail.font = [NSFont systemFontOfSize:11];
        self.detail.textColor = NSColor.secondaryLabelColor;
        self.bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 76, 380, 20)];
        self.yes = [NSButton buttonWithTitle:@"" target:self action:@selector(accept)];
        self.no = [NSButton buttonWithTitle:@"" target:self action:@selector(refuse)];
        self.yes.frame = NSMakeRect(294, 10, 112, 30);
        self.no.frame = NSMakeRect(182, 10, 112, 30);
        for (NSView *v in @[self.title, self.detail, self.bar, self.yes, self.no]) [p.contentView addSubview:v];
        [p center];
        self.panel = p;
    }
    // Not the key window: it may come up while someone plays or types.
    [self.panel orderFront:nil];
}

- (void)say:(NSString *)title detail:(NSString *)detail yes:(NSString *)yes no:(NSString *)no {
    self.title.stringValue = title;
    self.detail.stringValue = detail;
    self.detail.frame = self.task ? NSMakeRect(20, 46, 380, 28) : NSMakeRect(20, 46, 380, 48);
    self.bar.hidden = !self.task;
    self.yes.hidden = !yes;
    self.yes.title = yes ?: @"";
    self.no.hidden = !no;
    self.no.title = no ?: @"";
    // A cancel button stands where the only button would.
    self.no.frame = NSMakeRect(yes ? 182 : 294, 10, 112, 30);
}

- (void)start {
    NSString *script = setup_script();
    NSURL *home = vocals_home();
    NSURL *log = [home URLByAppendingPathComponent:@"setup.log"];
    NSError *error = nil;
    self.failed = self.cancelled = NO;
    self.step = @"Preparing";
    self.grows = nil;
    [NSFileManager.defaultManager createDirectoryAtURL:home withIntermediateDirectories:YES attributes:nil error:&error];
    [NSFileManager.defaultManager createFileAtPath:log.path contents:nil attributes:nil];
    NSTask *task = [NSTask new];
    NSPipe *steps = [NSPipe pipe];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/bash"];
    task.arguments = @[script ?: @""];
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = steps;
    task.standardError = [NSFileHandle fileHandleForWritingAtPath:log.path] ?: NSFileHandle.fileHandleWithNullDevice;
    steps.fileHandleForReading.readabilityHandler = ^(NSFileHandle *from) {
        NSData *data = from.availableData;
        if (!data.length) { from.readabilityHandler = nil; return; }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        dispatch_async(dispatch_get_main_queue(), ^{ [self take:text]; });
    };
    task.terminationHandler = ^(NSTask *ended) {
        running = 0;
        dispatch_async(dispatch_get_main_queue(), ^{ [self end:ended]; });
    };
    if (!script || ![task launchAndReturnError:&error]) {
        steps.fileHandleForReading.readabilityHandler = nil;
        daw_log("error", "vocals.setup", (int32_t)error.code, script ? "the setup did not start" : "the app has no setup.sh");
        self.failed = YES;
        [self open];
        [self say:@"Local vocals could not be set up" detail:error.localizedDescription ?: @"A part of CrimSound is missing. Install CrimSound again." yes:@"Close" no:nil];
        return;
    }
    running = task.processIdentifier;
    if (!task.running) running = 0; // it ended before we could say so
    static dispatch_once_t once;
    dispatch_once(&once, ^{ atexit(stop_script); });
    self.task = task;
    self.activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Setting up local vocals"];
    daw_log("info", "vocals.setup", 0, "started");
    [self open];
    self.timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(show) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
    [self show];
}

// "What to say", or "What to say<tab>the file that grows<tab>its size at the end".
- (void)take:(NSString *)text {
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
        self.step = parts[0];
        self.grows = parts.count == 3 ? [vocals_home().path stringByAppendingPathComponent:parts[1]] : nil;
        self.whole = parts.count == 3 ? parts[2].longLongValue : 0;
    }
    if (self.task) [self show];
}

- (void)show {
    NSString *step = [self.step stringByAppendingString:@"…"];
    self.bar.indeterminate = self.whole <= 0;
    if (self.whole > 0) {
        long long there = (long long)[NSFileManager.defaultManager attributesOfItemAtPath:self.grows error:nil].fileSize;
        self.bar.maxValue = (double)self.whole;
        self.bar.doubleValue = (double)there;
        step = [NSString stringWithFormat:@"%@: %lld of %lld MB", self.step, there / 1000000, self.whole / 1000000];
    } else [self.bar startAnimation:nil];
    [self say:@"Setting up local vocals" detail:[step stringByAppendingString:@"\nYou can keep working. Closing this window does not stop it."] yes:nil no:@"Cancel"];
}

- (void)end:(NSTask *)ended {
    [self.timer invalidate];
    self.timer = nil;
    self.task = nil;
    [NSProcessInfo.processInfo endActivity:self.activity];
    self.activity = nil;
    if (self.cancelled) {
        daw_log("info", "vocals.setup", 0, "cancelled");
        self.then = nil;
        [self.panel orderOut:nil];
        return;
    }
    self.failed = ended.terminationStatus != 0 || !vocals_ready();
    daw_log(self.failed ? "error" : "info", "vocals.setup", ended.terminationStatus, self.failed ? "failed: see setup.log in Application Support/CrimSound/Vocals" : "ready");
    if (self.failed) {
        [self say:@"Local vocals are not set up yet" detail:@"Setup stopped before it was done. Check your internet connection and try again. It keeps the voice files that it has downloaded so far." yes:@"Try Again" no:@"Show Log"];
    } else if (self.then) {
        [self say:@"Local vocals are ready" detail:@"Everything is installed. Go on with the vocal you wanted to render?" yes:@"Continue" no:@"Not Now"];
    } else {
        [self say:@"Local vocals are ready" detail:@"Select a MIDI melody and choose File > Render Local Vocal to hear it sung." yes:@"Done" no:nil];
    }
    [self open];
    [NSApp requestUserAttention:NSInformationalRequest];
}

- (void)accept {
    if (self.failed && [self.yes.title isEqualToString:@"Try Again"]) { [self start]; return; }
    dispatch_block_t then = self.failed ? nil : self.then;
    [self.panel close];
    if (then) dispatch_async(dispatch_get_main_queue(), then);
}

- (void)refuse {
    if (self.task) {
        self.cancelled = YES;
        self.detail.stringValue = @"Stopping…";
        stop_script();
    } else if (self.failed) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[vocals_home() URLByAppendingPathComponent:@"setup.log"]]];
    } else [self.panel close];
}

- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    if (!self.task) self.then = nil;
}
@end

static VocalSetup *setup;

// Asks, and installs if the answer is yes. `then` is offered once it is done, and may be nil.
void vocals_set_up(dispatch_block_t then) {
    if (setup.task) {
        if (then) setup.then = then;
        [setup open];
        return;
    }
    if (vocals_ready()) return;
    NSAlert *ask = [NSAlert new];
    NSNumber *room = nil;
    [[vocals_home() URLByDeletingLastPathComponent].URLByDeletingLastPathComponent getResourceValue:&room forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (room.longLongValue > 0 && room.longLongValue < ROOM) {
        ask.messageText = @"Not enough space for local vocals";
        ask.informativeText = [NSString stringWithFormat:@"Setup needs 2.5 GB of free space, and this Mac has %.1f GB. Free up some space and try again.", room.doubleValue / 1e9];
        [ask runModal];
        return;
    }
    ask.messageText = @"Set up local vocals?";
    ask.informativeText = @"To sing on this Mac, CrimSound needs to install a singer and the software that runs it. This happens once. It downloads about 1 GB and takes about 1.5 GB of space.\n\nYou can keep working while it installs. Your lyrics and recordings stay on this Mac.";
    [ask addButtonWithTitle:@"Install"];
    [ask addButtonWithTitle:@"Not Now"];
    if (ask.runModal != NSAlertFirstButtonReturn) return;
    if (!setup) setup = [VocalSetup new];
    setup.then = then;
    [setup start];
}

uint32_t daw_app_vocals_state(void) {
    @autoreleasepool { return setup.task ? DAW_VOCALS_INSTALLING : vocals_ready() ? DAW_VOCALS_READY : DAW_VOCALS_MISSING; }
}

void daw_app_vocals_setup(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ vocals_set_up(nil); });
}
