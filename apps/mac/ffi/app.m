// What the UI needs of macOS besides its window: name, icon, folder chooser, Finder, and staying awake.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#include <CoreGraphics/CoreGraphics.h>
#include <string.h>

static NSString *chosen[2]; // not collected yet, by DAW_FOLDER_*
static NSOpenPanel *panel;

void daw_app_setup(void) {
    @autoreleasepool {
        NSProcessInfo.processInfo.processName = @"CrimSound"; // menus are built from it
        app_take_files();
        app_take_title_bar();
        if ([NSBundle.mainBundle pathForResource:@"CrimSound" ofType:@"icns"]) {
            daw_log("info", "app.icon", 0, "the bundle's");
            return;
        }
        NSString *beside = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
        NSArray<NSString *> *places = @[@"apps/mac/assets", [beside stringByAppendingPathComponent:@"../apps/mac/assets"]];
        for (NSString *place in places) {
            NSImage *icon = [[NSImage alloc] initWithContentsOfFile:[place stringByAppendingPathComponent:@"crimsound-icon-1024.png"]];
            if (!icon) continue;
            NSApplication.sharedApplication.applicationIconImage = icon;
            daw_log("info", "app.icon", 0, place.UTF8String);
            return;
        }
        daw_log("warn", "app.icon", 0, "apps/mac/assets/crimsound-icon-1024.png was not found: the system's icon stays");
    }
}

// Not modal: the panel has its own window, and the choice is picked up by the next poll.
void daw_app_choose_folder(uint32_t what) {
    if (what > DAW_FOLDER_SOUNDS) return;
    @autoreleasepool {
        if (panel) {
            [panel makeKeyAndOrderFront:nil];
            return;
        }
        panel = [NSOpenPanel openPanel];
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.canCreateDirectories = YES;
        panel.prompt = @"Choose";
        panel.message = what == DAW_FOLDER_SOUNDS ? @"Choose a folder of sounds for the browser" : @"Choose the folder CrimSound exports to";
        [panel beginWithCompletionHandler:^(NSModalResponse answer) {
            if (answer == NSModalResponseOK) chosen[what] = panel.URL.path;
            else daw_log("debug", "app.folder", (int32_t)answer, "no folder was chosen");
            panel = nil;
        }];
    }
}

int64_t daw_app_chosen_folder(uint32_t what, uint8_t *out, size_t cap) {
    if (what > DAW_FOLDER_SOUNDS) return 0;
    @autoreleasepool {
        NSData *bytes = [chosen[what] dataUsingEncoding:NSUTF8StringEncoding];
        chosen[what] = nil;
        if (bytes.length > cap) {
            daw_log("warn", "app.folder", DAW_ERR_LIMIT, "the folder's path is too long");
            return 0;
        }
        if (bytes.length) memcpy(out, bytes.bytes, bytes.length);
        return (int64_t)bytes.length;
    }
}

void daw_app_reveal(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
        NSURL *url = text.length ? [NSURL fileURLWithPath:text] : nil;
        if (!url) {
            daw_log("warn", "app.reveal", kAudio_ParamError, "path is not usable");
            return;
        }
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    }
}

void app_keep_awake(Awake why, bool on) {
    static uint32_t holds;
    static id<NSObject> activity;
    uint32_t now = on ? holds | why : holds & ~(uint32_t)why;
    if (now == holds) return;
    holds = now;
    @autoreleasepool {
        id<NSObject> before = activity;
        NSActivityOptions how = NSActivityUserInitiated | (now & AWAKE_TRANSPORT ? NSActivityLatencyCritical : 0);
        activity = now ? [NSProcessInfo.processInfo beginActivityWithOptions:how reason:now & AWAKE_TRANSPORT ? @"Playing or recording audio" : @"Exporting audio"] : nil;
        // Only now, so that there is no moment without one.
        if (before) [NSProcessInfo.processInfo endActivity:before];
    }
}

bool app_mouse_down(void) { return CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft); }

void app_watch_power(void) {
    static bool watching;
    if (watching) return;
    watching = true;
    @autoreleasepool {
        NSNotificationCenter *news = NSWorkspace.sharedWorkspace.notificationCenter;
        [news addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; output_sleep(); }];
        [news addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; output_wake(); }];
    }
}
