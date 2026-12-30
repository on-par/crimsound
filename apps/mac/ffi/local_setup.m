// Getting the software and models of something that runs on this Mac beside the app: asks once, runs its setup.sh out of
// sight, and shows how far it is in a small window that is not modal, so that work goes on. Everything here belongs to
// the main thread.
#include "mac.h"
#include "local_setup.h"
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>

static _Atomic pid_t running[LOCAL_KITS]; // the scripts, and with each its process group

@implementation LocalKit
@end

NSURL *local_home(LocalKit *kit) {
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [[base URLByAppendingPathComponent:@"CrimSound"] URLByAppendingPathComponent:kit.folder];
}

bool local_ready(LocalKit *kit) {
    NSString *home = local_home(kit).path;
    // setup.sh puts the runner there last.
    return [NSFileManager.defaultManager isExecutableFileAtPath:[home stringByAppendingPathComponent:@"env/bin/python"]]
        && [NSFileManager.defaultManager fileExistsAtPath:[home stringByAppendingPathComponent:kit.runner]];
}

// In the bundle, or in the checkout that the program was built or started in.
static NSString *setup_script(LocalKit *kit) {
    NSString *beside = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
    NSArray<NSString *> *places = @[
        [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:kit.folder],
        [[beside stringByAppendingPathComponent:@"../apps/mac"] stringByAppendingPathComponent:kit.folder.lowercaseString],
        [[NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"apps/mac"] stringByAppendingPathComponent:kit.folder.lowercaseString]
    ];
    for (NSString *place in places) {
        NSString *script = [place stringByAppendingPathComponent:@"setup.sh"];
        if ([NSFileManager.defaultManager fileExistsAtPath:script]) return script;
    }
    return nil;
}

// An installation of an earlier CrimSound has that one's runner.
void local_renew(LocalKit *kit) {
    NSString *script = setup_script(kit);
    NSData *ours = script ? [NSData dataWithContentsOfFile:[script.stringByDeletingLastPathComponent stringByAppendingPathComponent:kit.runner]] : nil;
    NSString *there = [local_home(kit).path stringByAppendingPathComponent:kit.runner];
    if (!ours.length || [ours isEqualToData:[NSData dataWithContentsOfFile:there]]) return;
    if (![ours writeToFile:there atomically:YES]) daw_log("warn", kit.event.UTF8String, 0, "the runner of an earlier version stays");
}

// Bash alone would leave the download it waits for. NSTask gives each task a group of its own.
static void stop_script(uint32_t slot) {
    pid_t pid = running[slot];
    if (pid <= 0) return;
    if (getpgid(pid) == pid) killpg(pid, SIGTERM);
    else kill(pid, SIGTERM);
}

static void stop_scripts(void) {
    for (uint32_t i = 0; i < LOCAL_KITS; i++) stop_script(i);
}

@interface LocalSetup : NSObject <NSWindowDelegate>
@property LocalKit *kit;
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

@implementation LocalSetup
- (void)open {
    if (!self.panel) {
        NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 132) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
        p.title = self.kit.title;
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
    NSString *script = setup_script(self.kit);
    NSURL *home = local_home(self.kit);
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
    uint32_t slot = self.kit.slot;
    task.terminationHandler = ^(NSTask *ended) {
        running[slot] = 0;
        dispatch_async(dispatch_get_main_queue(), ^{ [self end:ended]; });
    };
    if (!script || ![task launchAndReturnError:&error]) {
        steps.fileHandleForReading.readabilityHandler = nil;
        daw_log("error", self.kit.event.UTF8String, (int32_t)error.code, script ? "the setup did not start" : "the app has no setup.sh");
        self.failed = YES;
        [self open];
        [self say:self.kit.broken detail:error.localizedDescription ?: @"A part of CrimSound is missing. Install CrimSound again." yes:@"Close" no:nil];
        return;
    }
    running[slot] = task.processIdentifier;
    if (!task.running) running[slot] = 0; // it ended before we could say so
    static dispatch_once_t once;
    dispatch_once(&once, ^{ atexit(stop_scripts); });
    self.task = task;
    self.activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:[@"Setting up " stringByAppendingString:self.kit.name]];
    daw_log("info", self.kit.event.UTF8String, 0, "started");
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
        self.grows = parts.count == 3 ? [local_home(self.kit).path stringByAppendingPathComponent:parts[1]] : nil;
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
    [self say:[@"Setting up " stringByAppendingString:self.kit.name] detail:[step stringByAppendingString:@"\nYou can keep working. Closing this window does not stop it."] yes:nil no:@"Cancel"];
}

- (void)end:(NSTask *)ended {
    [self.timer invalidate];
    self.timer = nil;
    self.task = nil;
    [NSProcessInfo.processInfo endActivity:self.activity];
    self.activity = nil;
    if (self.cancelled) {
        daw_log("info", self.kit.event.UTF8String, 0, "cancelled");
        self.then = nil;
        [self.panel orderOut:nil];
        return;
    }
    self.failed = ended.terminationStatus != 0 || !local_ready(self.kit);
    daw_log(self.failed ? "error" : "info", self.kit.event.UTF8String, ended.terminationStatus, self.failed ? "failed: see setup.log in its folder in Application Support/CrimSound" : "ready");
    if (self.failed) {
        [self say:self.kit.missing detail:@"Setup stopped before it was done. Check your internet connection and try again. It keeps the files that it has downloaded so far." yes:@"Try Again" no:@"Show Log"];
    } else if (self.then) {
        [self say:self.kit.ready detail:self.kit.goes_on yes:@"Continue" no:@"Not Now"];
    } else {
        [self say:self.kit.ready detail:self.kit.how yes:@"Done" no:nil];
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
        stop_script(self.kit.slot);
    } else if (self.failed) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[local_home(self.kit) URLByAppendingPathComponent:@"setup.log"]]];
    } else [self.panel close];
}

- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    if (!self.task) self.then = nil;
}
@end

static LocalSetup *setups[LOCAL_KITS];

void local_set_up(LocalKit *kit, dispatch_block_t then) {
    LocalSetup *setup = setups[kit.slot];
    if (setup.task) {
        if (then) setup.then = then;
        [setup open];
        return;
    }
    if (local_ready(kit)) return;
    NSAlert *ask = [NSAlert new];
    NSNumber *room = nil;
    [[local_home(kit) URLByDeletingLastPathComponent].URLByDeletingLastPathComponent getResourceValue:&room forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    if (room.longLongValue > 0 && room.longLongValue < kit.room) {
        ask.messageText = [@"Not enough space for " stringByAppendingString:kit.name];
        ask.informativeText = [NSString stringWithFormat:@"Setup needs %.1f GB of free space, and this Mac has %.1f GB. Free up some space and try again.", kit.room / 1e9, room.doubleValue / 1e9];
        app_ask(ask, nil);
        return;
    }
    ask.messageText = [NSString stringWithFormat:@"Set up %@?", kit.name];
    ask.informativeText = kit.asks;
    [ask addButtonWithTitle:@"Install"];
    [ask addButtonWithTitle:@"Not Now"];
    app_ask(ask, ^(NSInteger answer) {
        LocalSetup *setup = setups[kit.slot];
        // It may have been asked twice.
        if (answer != NSAlertFirstButtonReturn || setup.task) return;
        if (!setup) {
            setup = setups[kit.slot] = [LocalSetup new];
            setup.kit = kit;
        }
        setup.then = then;
        [setup start];
    });
}

uint32_t local_state(LocalKit *kit) { return setups[kit.slot].task ? DAW_LOCAL_INSTALLING : local_ready(kit) ? DAW_LOCAL_READY : DAW_LOCAL_MISSING; }
