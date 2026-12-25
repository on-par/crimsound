// What the UI needs of macOS besides its window: name, icon, folder chooser, Finder, and staying awake.
#include "internal.h"
#import <Cocoa/Cocoa.h>
#include <string.h>

static NSString *chosen; // not collected yet
static NSOpenPanel *panel;
static id<NSObject> activity;

void daw_app_setup(void) {
    @autoreleasepool {
        NSProcessInfo.processInfo.processName = @"CrimSound"; // menus are built from it
        NSString *beside = NSBundle.mainBundle.executablePath.stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
        NSArray<NSString *> *places = @[@"assets", [beside stringByAppendingPathComponent:@"../assets"], [beside stringByAppendingPathComponent:@"../Resources"]];
        for (NSString *place in places) {
            NSImage *icon = [[NSImage alloc] initWithContentsOfFile:[place stringByAppendingPathComponent:@"crimsound-icon-1024.png"]];
            if (!icon) continue;
            NSApplication.sharedApplication.applicationIconImage = icon;
            daw_log("info", "app.icon", 0, place.UTF8String);
            return;
        }
        daw_log("warn", "app.icon", 0, "assets/crimsound-icon-1024.png was not found: the system's icon stays");
    }
}

// Not modal: the panel has its own window, and the choice is picked up by the next poll.
void daw_app_choose_folder(void) {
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
        panel.message = @"Choose the folder CrimSound exports to";
        [panel beginWithCompletionHandler:^(NSModalResponse answer) {
            if (answer == NSModalResponseOK) chosen = panel.URL.path;
            else daw_log("debug", "app.folder", (int32_t)answer, "no folder was chosen");
            panel = nil;
        }];
    }
}

int64_t daw_app_chosen_folder(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSData *bytes = [chosen dataUsingEncoding:NSUTF8StringEncoding];
        chosen = nil;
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

void app_keep_awake(bool on) {
    @autoreleasepool {
        if (activity) [NSProcessInfo.processInfo endActivity:activity];
        activity = on ? [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated reason:@"Exporting audio"] : nil;
    }
}
