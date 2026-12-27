// What the UI package does not pass on: files dropped on the window and pinches on a trackpad. Also
// the chooser for audio files. Everything waits here until the UI asks, and a pipe wakes it.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <unistd.h>

@interface DroppedFile : NSObject {
@public
    NSString *path;
    DawPlace place;
}
@end
@implementation DroppedFile
@end

NSView *app_view(NSWindow *window); // both are for shell.m too
void app_wake_ui(void);

static NSMutableArray<DroppedFile *> *files; // not collected yet
static NSOpenPanel *panel;
static DawPinch pinch = {0, 0, 1};
static int wake[2] = {-1, -1};

void app_wake_ui(void) {
    char byte = 0;
    if (wake[1] >= 0) (void)!write(wake[1], &byte, 1); // full means that it wakes anyway
}

static void queue_files(NSArray<NSURL *> *urls, DawPlace place) {
    if (!files) files = [NSMutableArray array];
    for (NSURL *url in urls) {
        DroppedFile *f = [DroppedFile new];
        f->path = url.path;
        f->place = place;
        [files addObject:f];
    }
    app_wake_ui();
}

static DawPlace place_of(NSView *view, NSPoint in_window) {
    NSPoint p = [view convertPoint:in_window fromView:nil];
    return (DawPlace){(float)p.x, (float)(view.isFlipped ? p.y : view.bounds.size.height - p.y), 1};
}

// Lies over the window's content, lets every click through and takes only files.
@interface DropView : NSView
@end
@implementation DropView
- (BOOL)mouseDownCanMoveWindow { return NO; }
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    (void)info;
    return NSDragOperationCopy;
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    (void)info;
    return NSDragOperationCopy;
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    if (urls.count == 0) {
        daw_log("warn", "app.drop", DAW_ERR_EMPTY_TAKE, "what was dropped holds no files");
        return NO;
    }
    queue_files(urls, place_of(self, info.draggingLocation));
    return YES;
}
@end

NSView *app_view(NSWindow *window) {
    Class shell = NSClassFromString(@"UiMetalView");
    if (!shell || !window) return nil;
    if ([window.contentView isKindOfClass:shell]) return window.contentView;
    for (NSView *v in window.contentView.subviews) if ([v isKindOfClass:shell]) return v;
    return nil;
}

// Holds the UI's view, and ends presses that it has seen. Those near the window's top would go on to the
// window, which moves with them and keeps the release from the button.
@interface PressStop : NSView
@end
@implementation PressStop
- (void)mouseDown:(NSEvent *)event { (void)event; }
- (BOOL)mouseDownCanMoveWindow { return NO; }
@end

// Makes the app's window take files, once there is one.
static void accept_drops(void) {
    static __weak NSView *over;
    if (over.window) return;
    for (NSWindow *w in NSApp.windows) {
        NSView *content = app_view(w);
        if (!content) continue;
        DropView *drop = [[DropView alloc] initWithFrame:content.bounds];
        drop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [drop registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        [content addSubview:drop];
        over = drop;
        // It is the UI package's, so it can only change its class, which adds no fields.
        if ([content.superview isMemberOfClass:NSView.class]) object_setClass(content.superview, PressStop.class);
        else daw_log("warn", "app.titlebar", 0, "buttons near the window's top may not take clicks");
        return;
    }
}

int32_t daw_app_wake_fd(void) {
    @autoreleasepool {
        if (wake[0] >= 0) return wake[0];
        if (pipe(wake) != 0) {
            daw_log("warn", "app.wake", errno, "drops and pinches are noticed late");
            wake[0] = wake[1] = -1;
            return -1;
        }
        for (int i = 0; i < 2; i++) {
            fcntl(wake[i], F_SETFL, O_NONBLOCK);
            fcntl(wake[i], F_SETFD, FD_CLOEXEC);
        }
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMagnify handler:^NSEvent *(NSEvent *e) {
            NSView *view = app_view(e.window);
            if (!view) return e;
            DawPlace at = place_of(view, e.locationInWindow);
            pinch.x = at.x;
            pinch.y = at.y;
            pinch.scale *= (float)fmax(1 + e.magnification, 0.1);
            app_wake_ui();
            return nil;
        }];
        return wake[0];
    }
}

uint32_t daw_app_take_pinch(DawPinch *out) {
    char bytes[64];
    while (wake[0] >= 0 && read(wake[0], bytes, sizeof bytes) > 0) {}
    *out = pinch;
    pinch.scale = 1;
    return out->scale != 1;
}

// Of the UI package, whose views know the right button, but whose window tells them of the left one only.
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
float blood_ui_ui_scale(uint64_t host);

void daw_app_take_right_clicks(uint64_t window) {
    static bool taken;
    if (taken) return;
    taken = true;
    enum { DOWN = 4, UP = 5, RIGHT = 1 << 16 }; // as its host/ui_host_abi.h and window/core.blood have them
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown | NSEventMaskLeftMouseDown handler:^NSEvent *(NSEvent *e) {
        if (e.type == NSEventTypeLeftMouseDown && !(e.modifierFlags & NSEventModifierFlagControl)) return e;
        NSView *view = app_view(e.window);
        // The window's own buttons lie over the view, and stay with macOS.
        if (!view || ![[e.window.contentView.superview hitTest:e.locationInWindow] isDescendantOf:e.window.contentView]) return e;
        DawPlace at = place_of(view, e.locationInWindow);
        double unit = 16.0 / blood_ui_ui_scale(window);
        // Let go at once: a menu opens on the press, and nothing is dragged with this button.
        for (uint64_t kind = DOWN; kind <= UP; kind++) {
            if (!blood_ui_post_event(window, kind, RIGHT, lround(at.x * unit), lround(at.y * unit))) daw_log("warn", "app.click", 0, "a right click was lost");
        }
        return nil;
    }];
}

// Not modal, like the folder chooser.
void daw_app_choose_audio(void) {
    @autoreleasepool {
        if (panel) {
            [panel makeKeyAndOrderFront:nil];
            return;
        }
        panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = YES;
        panel.allowedContentTypes = @[UTTypeAudio];
        panel.prompt = @"Import";
        panel.message = @"Choose audio files to put on the selected track";
        [panel beginWithCompletionHandler:^(NSModalResponse answer) {
            if (answer == NSModalResponseOK) queue_files(panel.URLs, (DawPlace){0, 0, 0});
            else daw_log("debug", "app.import", (int32_t)answer, "no file was chosen");
            panel = nil;
        }];
    }
}

int64_t daw_app_next_file(DawPlace *place, uint8_t *out, size_t cap) {
    @autoreleasepool {
        accept_drops();
        while (files.count > 0) {
            DroppedFile *f = files.firstObject;
            [files removeObjectAtIndex:0];
            NSData *bytes = [f->path dataUsingEncoding:NSUTF8StringEncoding];
            if (bytes.length == 0 || bytes.length > cap) {
                daw_log("warn", "app.import", DAW_ERR_LIMIT, "a file's path is too long");
                continue;
            }
            *place = f->place;
            memcpy(out, bytes.bytes, bytes.length);
            return (int64_t)bytes.length;
        }
        return 0;
    }
}
