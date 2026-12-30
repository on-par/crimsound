// What the UI needs of macOS for projects and menus: panels that ask for a project, the menu bar, the
// window's edited mark and place, the folders of the user, and a tick for every frame of the display.
// Everything here belongs to the main thread. What the user chose waits until the UI asks for it.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>

NSView *app_view(NSWindow *window); // window.m
void app_wake_ui(void);

static NSString *text_of(const uint8_t *bytes, size_t len) { return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @""; }

static int64_t hand_over(NSString *text, uint8_t *out, size_t cap, const char *op) {
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (bytes.length > cap) {
        daw_log("warn", op, DAW_ERR_LIMIT, "a path is too long");
        return 0;
    }
    if (bytes.length) memcpy(out, bytes.bytes, bytes.length);
    return (int64_t)bytes.length;
}

static NSWindow *app_window(void) {
    static __weak NSWindow *known;
    NSWindow *window = known;
    if (window) return window;
    for (NSWindow *w in NSApp.windows) if (app_view(w)) return known = w;
    return nil;
}

// Folders

int64_t daw_app_place(uint32_t which, uint8_t *out, size_t cap) {
    @autoreleasepool {
        switch (which) {
        case DAW_PLACE_SUPPORT:
        case DAW_PLACE_MUSIC: {
            NSString *dir = NSSearchPathForDirectoriesInDomains(which == DAW_PLACE_MUSIC ? NSMusicDirectory : NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
            return dir ? hand_over([dir stringByAppendingPathComponent:@"CrimSound"], out, cap, "app.place") : 0;
        }
        case DAW_PLACE_BUNDLE:
            return [NSBundle.mainBundle.bundlePath hasSuffix:@".app"] ? hand_over(NSBundle.mainBundle.bundlePath, out, cap, "app.place") : 0;
        case DAW_PLACE_ARGUMENT: {
            NSArray<NSString *> *words = NSProcessInfo.processInfo.arguments;
            if (words.count < 2 || [words[1] hasPrefix:@"-"]) return 0;
            return hand_over([NSURL fileURLWithPath:words[1]].path.stringByStandardizingPath, out, cap, "app.place");
        }
        default: return 0;
        }
    }
}

uint32_t daw_app_within(const uint8_t *path, size_t path_len, const uint8_t *folder, size_t folder_len) {
    @autoreleasepool {
        struct stat it, at;
        if (stat(text_of(folder, folder_len).fileSystemRepresentation, &it) != 0) return 0;
        NSString *p = text_of(path, path_len);
        for (uint32_t depth = 0; p.length > 0; depth++, p = p.stringByDeletingLastPathComponent) {
            if (stat(p.fileSystemRepresentation, &at) == 0 && at.st_dev == it.st_dev && at.st_ino == it.st_ino) return depth == 0 ? 1 : 2;
            if ([p isEqualToString:@"/"]) break;
        }
        return 0;
    }
}

int32_t daw_app_trash(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSError *error = nil;
        NSString *text = text_of(path, path_len);
        if ([NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:text] resultingItemURL:nil error:&error]) return 0;
        daw_log("warn", "app.trash", (int32_t)error.code, text.UTF8String);
        return error.code ? (int32_t)error.code : DAW_ERR_LIMIT;
    }
}

// Held until the process ends, however it ends. That is how a crashed session is told from one that runs.
int32_t daw_app_lock(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        int fd = open(text_of(path, path_len).fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        if (fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
        if (errno != EWOULDBLOCK) daw_log("warn", "app.lock", errno, "a session's folder cannot be locked");
        if (fd >= 0) close(fd);
        return -1;
    }
}

void daw_app_unlock(int32_t lock) {
    if (lock >= 0) close(lock);
}

// Where a sheet goes, or nil without a window. One behind a file panel waits until that is gone.
static NSWindow *sheet_place(void) {
    NSWindow *w = app_window();
    if (w.miniaturized) [w deminiaturize:nil];
    while (w.attachedSheet && ![w.attachedSheet isKindOfClass:NSSavePanel.class]) w = w.attachedSheet;
    return w;
}

void app_ask(NSAlert *alert, void (^then)(NSInteger answer)) {
    void (^done)(NSModalResponse) = ^(NSModalResponse answer) {
        [alert.window orderOut:nil];
        // Later, as the same one cannot come up again while it goes.
        if (then) dispatch_async(dispatch_get_main_queue(), ^{ then(answer); });
    };
    NSWindow *w = sheet_place();
    if (w) [alert beginSheetModalForWindow:w completionHandler:done];
    else done(alert.runModal);
}

void app_ask_file(NSOpenPanel *chooser, void (^then)(NSURL *file)) {
    void (^done)(NSModalResponse) = ^(NSModalResponse answer) {
        [chooser orderOut:nil];
        NSURL *file = answer == NSModalResponseOK ? chooser.URL : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ then(file); });
    };
    NSWindow *w = sheet_place();
    if (w) [chooser beginSheetModalForWindow:w completionHandler:done];
    else [chooser beginWithCompletionHandler:done];
}

// Panels, which are not modal: the choice is picked up by the next poll.

typedef struct {
    __strong NSString *path;
    uint32_t kind;
} Answer;
static Answer answers[8]; // not collected yet
static uint32_t answer_count;
static NSSavePanel *panel;

static void answer(uint32_t kind, NSString *path) {
    if (answer_count == 8) {
        daw_log("warn", "app.answer", DAW_ERR_LIMIT, "too many projects were chosen at once");
        return;
    }
    answers[answer_count++] = (Answer){path, kind};
    app_wake_ui();
}

static void show_panel(NSSavePanel *p, uint32_t kind) {
    panel = p;
    p.canCreateDirectories = YES;
    [p beginWithCompletionHandler:^(NSModalResponse reply) {
        answer(reply == NSModalResponseOK ? kind : DAW_ANSWER_CANCEL, reply == NSModalResponseOK ? panel.URL.path : @"");
        panel = nil;
    }];
}

static void start_in(NSSavePanel *p, NSString *dir) {
    BOOL folder = NO;
    if ([NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&folder] && folder) p.directoryURL = [NSURL fileURLWithPath:dir];
}

void daw_app_ask_open(const uint8_t *dir, size_t dir_len) {
    @autoreleasepool {
        if (panel) {
            [panel makeKeyAndOrderFront:nil];
            return;
        }
        NSOpenPanel *p = [NSOpenPanel openPanel];
        p.canChooseDirectories = YES;
        p.allowedContentTypes = @[UTTypeFolder, UTTypeJSON];
        p.message = @"Choose a project: its folder, or the project.json in it";
        start_in(p, text_of(dir, dir_len));
        show_panel(p, DAW_ANSWER_OPEN);
    }
}

void daw_app_ask_live(void) {
    @autoreleasepool {
        if (panel) {
            [panel makeKeyAndOrderFront:nil];
            return;
        }
        NSOpenPanel *p = [NSOpenPanel openPanel];
        UTType *set = [UTType typeWithFilenameExtension:@"als"];
        if (set) p.allowedContentTypes = @[set];
        p.prompt = @"Import";
        p.message = @"Choose an Ableton Live Set to make a new project of. The set stays as it is";
        show_panel(p, DAW_ANSWER_OPEN);
    }
}

void daw_app_ask_save(const uint8_t *dir, size_t dir_len, const uint8_t *name, size_t name_len) {
    @autoreleasepool {
        if (panel) {
            [panel makeKeyAndOrderFront:nil];
            return;
        }
        NSSavePanel *p = [NSSavePanel savePanel];
        p.message = @"The project becomes a folder of this name, with its audio inside";
        p.nameFieldLabel = @"Project:";
        p.nameFieldStringValue = text_of(name, name_len);
        start_in(p, text_of(dir, dir_len));
        show_panel(p, DAW_ANSWER_SAVE);
    }
}

int64_t daw_app_next_answer(uint32_t *kind, uint8_t *out, size_t cap) {
    @autoreleasepool {
        *kind = DAW_ANSWER_NONE;
        if (answer_count == 0) return 0;
        Answer a = answers[0];
        answer_count--;
        for (uint32_t i = 0; i < answer_count; i++) answers[i] = answers[i + 1];
        answers[answer_count].path = nil;
        int64_t len = hand_over(a.path, out, cap, "app.answer");
        *kind = len || a.kind == DAW_ANSWER_CANCEL ? a.kind : DAW_ANSWER_CANCEL;
        return len;
    }
}

// The Finder opens projects by dropping them on the app's icon.
static void open_urls(id self, SEL cmd, NSApplication *app, NSArray<NSURL *> *urls) {
    (void)self, (void)cmd, (void)app;
    if (urls.firstObject.isFileURL) answer(DAW_ANSWER_FINDER, urls.firstObject.path);
}

// Before the UI package makes its delegate, which does not know of files.
void app_take_files(void) {
    Class delegate = NSClassFromString(@"UiAppDelegate");
    if (!delegate || !class_addMethod(delegate, @selector(application:openURLs:), (IMP)open_urls, "v@:@@")) daw_log("warn", "app.open", 0, "projects cannot be opened from the Finder");
}

// The window

void daw_app_attention(void) { [NSApp requestUserAttention:NSInformationalRequest]; }

void daw_app_mark(uint32_t edited) { app_window().documentEdited = edited != 0; }

// In the screen's points, from its bottom left. Nothing in full screen, whose size is not the window's own.
uint32_t daw_app_frame(DawFrame *out) {
    NSWindow *w = app_window();
    if (!w || w.miniaturized || w.styleMask & NSWindowStyleMaskFullScreen) return 0;
    NSRect r = w.frame;
    *out = (DawFrame){(float)r.origin.x, (float)r.origin.y, (float)r.size.width, (float)r.size.height};
    return 1;
}

// Puts the window back where it was, or as near as the screens there are now let it.
void daw_app_set_frame(const DawFrame *f) {
    @autoreleasepool {
        NSWindow *w = app_window();
        NSRect r = NSMakeRect(f->x, f->y, f->w, f->h);
        NSScreen *best = nil;
        double most = 0;
        for (NSScreen *s in NSScreen.screens) {
            NSRect shared = NSIntersectionRect(s.visibleFrame, r);
            if (shared.size.width * shared.size.height > most) most = shared.size.width * shared.size.height, best = s;
        }
        NSRect room = (best ?: NSScreen.mainScreen).visibleFrame;
        r.size.width = fmin(fmax(r.size.width, w.minSize.width), fmax(room.size.width, w.minSize.width));
        r.size.height = fmin(fmax(r.size.height, w.minSize.height), fmax(room.size.height, w.minSize.height));
        r.origin.x = fmax(NSMinX(room), fmin(r.origin.x, NSMaxX(room) - r.size.width));
        r.origin.y = fmax(NSMinY(room), fmin(r.origin.y, NSMaxY(room) - r.size.height));
        [w setFrame:r display:YES];
    }
}

uint64_t blood_ui_set_cursor(uint64_t host, uint32_t kind); // of the UI package
void daw_app_cursor(uint64_t window, uint32_t kind) { blood_ui_set_cursor(window, kind); }

// The title bar

static NSEvent *last_press;

static BOOL stays_put(id self, SEL cmd) {
    (void)self, (void)cmd;
    return NO;
}

// Our own bar lies under the title bar. macOS would take each press there for a move of the window, and
// the buttons would never hear of it. So the view keeps its presses, and says which of them were on nothing.
void app_take_title_bar(void) {
    Class shell = NSClassFromString(@"UiMetalView");
    if (!shell || !class_addMethod(shell, @selector(mouseDownCanMoveWindow), (IMP)stays_put, "c@:")) daw_log("warn", "app.titlebar", 0, "buttons near the window's top may not take clicks");
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp handler:^NSEvent *(NSEvent *e) {
        last_press = e.type == NSEventTypeLeftMouseDown && e.window && e.window == app_window() ? e : nil;
        return e;
    }];
}

void daw_app_title_bar(uint32_t twice) {
    @autoreleasepool {
        NSWindow *w = app_window();
        if (!w) return;
        if (twice) {
            NSString *action = [NSUserDefaults.standardUserDefaults stringForKey:@"AppleActionOnDoubleClick"];
            if ([action isEqualToString:@"Minimize"]) [w performMiniaturize:nil];
            else if (![action isEqualToString:@"None"]) [w performZoom:nil];
            return;
        }
        NSEvent *press = last_press; // gone if the button is up again already
        if (!press || w.styleMask & NSWindowStyleMaskFullScreen) return;
        [w performWindowDragWithEvent:press];
    }
}

// Frames

@interface FrameTicker : NSObject
@end
@implementation FrameTicker
- (void)tick:(CADisplayLink *)link {
    (void)link;
    app_wake_ui();
}
@end

uint32_t daw_app_animate(uint32_t on) {
    static CADisplayLink *link;
    static FrameTicker *ticker;
    @autoreleasepool {
        if (@available(macOS 14.0, *)) {
            NSWindow *w = app_window();
            if (!link && w) {
                ticker = [FrameTicker new];
                link = [w displayLinkWithTarget:ticker selector:@selector(tick:)];
                link.paused = YES;
                // 60 a second where the display can choose, else its own rate. More would only cost more.
                link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
                [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
            }
            if (link && link.paused != !on) link.paused = !on;
            return link != nil;
        }
        return 0;
    }
}

// Menus. An item is one line: its number, title, key, and flags.

static int32_t picked[32]; // not collected yet
static uint32_t picked_count;

// Items that text elsewhere may take instead.
static SEL edit_action(NSInteger edit) {
    switch (edit) {
    case 1: return @selector(undo:);
    case 2: return @selector(redo:);
    case 3: return @selector(cut:);
    case 4: return @selector(copy:);
    case 5: return @selector(paste:);
    case 6: return @selector(selectAll:);
    case 7: return @selector(delete:);
    default: return NULL;
    }
}

// Who takes an item of the Edit menu in place of the arrangement: a text in a sheet, a panel or a plugin's window that
// has the keyboard, or nil. A text does not undo by itself, its window does that for it.
static id edit_taker(NSInteger edit) {
    NSWindow *key = NSApp.keyWindow;
    SEL action = edit_action(edit);
    if (!action || !key || app_view(key) || key.firstResponder == key) return nil;
    if ([key.firstResponder respondsToSelector:action]) return key.firstResponder;
    return edit <= 2 && [key.firstResponder isKindOfClass:NSText.class] ? key : nil;
}

@interface MenuPicker : NSObject <NSMenuItemValidation>
@end

// The keys an item stands for: `key` is like cmd+shift+z.
static void give_key(NSMenuItem *item, NSString *key) {
    static NSDictionary<NSString *, NSString *> *named;
    if (!named) {
        unichar arrows[] = {NSLeftArrowFunctionKey, NSRightArrowFunctionKey, NSUpArrowFunctionKey, NSDownArrowFunctionKey, NSHomeFunctionKey, NSEndFunctionKey, NSPageUpFunctionKey, NSPageDownFunctionKey, NSDeleteFunctionKey};
        NSArray<NSString *> *names = @[@"left", @"right", @"up", @"down", @"home", @"end", @"pageup", @"pagedown", @"delete"];
        NSMutableDictionary *all = [@{@"space": @" ", @"return": @"\r", @"backspace": @"\b", @"tab": @"\t"} mutableCopy];
        for (NSUInteger i = 0; i < names.count; i++) all[names[i]] = [NSString stringWithCharacters:&arrows[i] length:1];
        named = all;
    }
    NSEventModifierFlags flags = 0;
    NSArray<NSString *> *parts = [key componentsSeparatedByString:@"+"];
    NSString *last = parts.lastObject;
    for (NSString *part in parts) {
        if ([part isEqualToString:@"cmd"]) flags |= NSEventModifierFlagCommand;
        if ([part isEqualToString:@"shift"]) flags |= NSEventModifierFlagShift;
        if ([part isEqualToString:@"opt"]) flags |= NSEventModifierFlagOption;
        if ([part isEqualToString:@"ctrl"]) flags |= NSEventModifierFlagControl;
    }
    NSString *text = named[last];
    if (!text && last.length > 1 && [last hasPrefix:@"f"]) {
        unichar f = (unichar)(NSF1FunctionKey + [last substringFromIndex:1].intValue - 1);
        text = [NSString stringWithCharacters:&f length:1];
    }
    if (!text) text = last;
    // A capital with Shift is what matches every kind of event.
    if (flags & NSEventModifierFlagShift && text.length == 1) text = text.uppercaseString;
    if (![item.keyEquivalent isEqualToString:text]) item.keyEquivalent = text;
    if (item.keyEquivalentModifierMask != flags) item.keyEquivalentModifierMask = flags;
}

@implementation MenuPicker
- (void)pick:(NSMenuItem *)item {
    NSInteger edit = [item.representedObject integerValue];
    NSWindow *key = NSApp.keyWindow;
    bool typed = NSApp.currentEvent.type == NSEventTypeKeyDown;
    if (key && !app_view(key)) {
        // A panel, or a plugin's window: what is typed or selected there comes first.
        SEL action = edit_action(edit);
        id taker = edit_taker(edit);
        if (taker || [key isKindOfClass:NSSavePanel.class]) {
            if (action) [NSApp sendAction:action to:taker from:item];
            return;
        }
        // A plugin that ignores Delete must not lose us a clip.
        if (typed && edit > 2) return;
    }
    if (app_window().attachedSheet) return;
    if (picked_count == 32) {
        daw_log("warn", "app.menu", DAW_ERR_LIMIT, "too many commands wait");
        return;
    }
    picked[picked_count++] = (int32_t)item.tag;
    app_wake_ui();
}
// A text field of ours takes the keys of the Edit menu, so its items become keys again.
- (void)type:(NSMenuItem *)item {
    NSWindow *w = app_window();
    if (w.attachedSheet || edit_taker([item.representedObject integerValue])) {
        [self pick:item];
        return;
    }
    static const struct { const char *key; uint16_t code; } keys[] = {{"z", 6}, {"Z", 6}, {"x", 7}, {"c", 8}, {"v", 9}, {"a", 0}};
    NSInteger edit = [item.representedObject integerValue];
    if (NSApp.currentEvent.type == NSEventTypeKeyDown || edit < 1 || edit > 6) return;
    NSString *key = @(keys[edit - 1].key);
    NSEventModifierFlags flags = NSEventModifierFlagCommand | (edit == 2 ? NSEventModifierFlagShift : 0);
    for (int up = 0; up < 2; up++) {
        [NSApp postEvent:[NSEvent keyEventWithType:up ? NSEventTypeKeyUp : NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:keys[edit - 1].code] atStart:NO];
    }
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    // While a panel or a plugin with text of its own is in front, the Edit menu is for that.
    if (edit_taker([item.representedObject integerValue])) return YES;
    // What a sheet asks comes first.
    return item.tag >= 0 && !app_window().attachedSheet;
}
@end

static MenuPicker *picker;
static NSMutableArray<NSMenuItem *> *ours; // one for every line that is an item, or nothing yet
static NSMutableArray<NSArray<NSString *> *> *our_lines; // and these lines

// The menu bar gets every key before a plugin's window or a panel does, and what it takes is lost to
// them. So while one of those is in front, only keys with Command or Control are ours.
static bool elsewhere(void) { return NSApp.keyWindow && !app_view(NSApp.keyWindow); }

// The key that an item has now. One that is off would still swallow it, so it has none, unless a text takes the
// item: what the arrangement can do says nothing about that. Delete is no key of a text's menu.
static NSString *key_now(NSArray<NSString *> *line) {
    NSString *key = line[3];
    NSInteger edit = line[5].integerValue;
    if (!(line[4].intValue & 1) && !(edit < 7 && edit_taker(edit))) return @"";
    return elsewhere() && ![key containsString:@"cmd+"] && ![key containsString:@"ctrl+"] ? @"" : key;
}

static void give_keys(void) {
    for (NSUInteger i = 0; i < ours.count && i < our_lines.count; i++) give_key(ours[i], key_now(our_lines[i]));
}

static void follow_key_window(void) {
    static bool known;
    if (known) return;
    known = true;
    for (NSNotificationName name in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            (void)note;
            give_keys();
        }];
    // The keyboard can go to a text, or leave it, inside a window. This is before the menu bar looks at the key.
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        if (elsewhere() && e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) give_keys();
        return e;
    }];
}

// `line` is: number, title, key, flags (1 enabled, 2 ticked, 4 for a text field), and the place in the
// Edit menu that a text field knows, from 1.
static void fill_item(NSMenuItem *item, NSArray<NSString *> *line) {
    int flags = line[4].intValue;
    bool on = flags & 1;
    if (![item.title isEqualToString:line[2]]) item.title = line[2];
    give_key(item, key_now(line));
    item.tag = on ? line[1].integerValue : -1;
    item.state = flags & 2 ? NSControlStateValueOn : NSControlStateValueOff;
    item.representedObject = @(line[5].integerValue);
    item.target = picker;
    item.action = flags & 4 ? @selector(type:) : @selector(pick:);
}

static NSMenu *menu_named(NSString *title) {
    NSMenu *bar = NSApp.mainMenu;
    if ([title isEqualToString:@"App"]) return bar.itemArray.firstObject.submenu;
    for (NSMenuItem *top in bar.itemArray) if ([top.submenu.title isEqualToString:title]) return top.submenu;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    top.submenu = menu;
    // They come in the order of the bar: File before Edit, Help last, the others before View.
    NSInteger at = bar.numberOfItems;
    for (NSInteger i = 0; i < bar.numberOfItems; i++) {
        NSString *there = bar.itemArray[(NSUInteger)i].submenu.title;
        if ([title isEqualToString:@"File"] ? [there isEqualToString:@"Edit"] : ![title isEqualToString:@"Help"] && [there isEqualToString:@"View"]) {
            at = i;
            break;
        }
    }
    [bar insertItem:top atIndex:at];
    if ([title isEqualToString:@"Help"]) NSApp.helpMenu = menu;
    return menu;
}

int32_t daw_app_set_menus(const uint8_t *spec, size_t spec_len) {
    static NSString *shape;
    @autoreleasepool {
        follow_key_window();
        if (!NSApp.mainMenu || !app_window()) return DAW_ERR_LIMIT; // too early
        if (!picker) picker = [MenuPicker new];
        NSMutableArray<NSArray<NSString *> *> *lines = [NSMutableArray array];
        NSMutableString *form = [NSMutableString string];
        for (NSString *text in [text_of(spec, spec_len) componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *line = [text componentsSeparatedByString:@"\t"];
            if ([line[0] isEqualToString:@"I"] && line.count != 6) return DAW_ERR_LIMIT;
            [lines addObject:line];
            [form appendString:[line[0] isEqualToString:@"I"] ? @"I" : text];
        }
        our_lines = [NSMutableArray array];
        for (NSArray<NSString *> *line in lines) if ([line[0] isEqualToString:@"I"]) [our_lines addObject:line];
        if ([form isEqualToString:shape]) {
            NSUInteger n = 0;
            for (NSArray<NSString *> *line in lines) if ([line[0] isEqualToString:@"I"]) fill_item(ours[n++], line);
            return 0;
        }
        for (NSMenuItem *item in ours) [item.menu removeItem:item];
        static NSMutableArray<NSMenuItem *> *rest; // separators and submenus
        for (NSMenuItem *item in rest) [item.menu removeItem:item];
        ours = [NSMutableArray array];
        rest = [NSMutableArray array];
        if (!shape) {
            // Ours take the place of the package's, but not of what macOS adds.
            NSMenu *edit = menu_named(@"Edit");
            while (edit.numberOfItems > 0 && (edit.itemArray[0].separatorItem || edit.itemArray[0].action == @selector(undo:) || edit.itemArray[0].action == @selector(redo:) || edit.itemArray[0].action == @selector(cut:) || edit.itemArray[0].action == @selector(copy:) || edit.itemArray[0].action == @selector(paste:) || edit.itemArray[0].action == @selector(selectAll:))) [edit removeItemAtIndex:0];
        }
        shape = form;
        NSMenu *menu = nil, *outer = nil;
        NSInteger at = 0, outer_at = 0;
        for (NSArray<NSString *> *line in lines) {
            NSString *kind = line[0];
            if ([kind isEqualToString:@"M"]) {
                menu = menu_named(line[1]);
                at = 0;
            } else if ([kind isEqualToString:@"S"]) {
                NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:line[1] action:nil keyEquivalent:@""];
                item.submenu = [[NSMenu alloc] initWithTitle:line[1]];
                [menu insertItem:item atIndex:at++];
                [rest addObject:item];
                outer = menu;
                outer_at = at;
                menu = item.submenu;
                at = 0;
            } else if ([kind isEqualToString:@"E"]) {
                menu = outer;
                at = outer_at;
            } else if ([kind isEqualToString:@"-"]) {
                NSMenuItem *item = [NSMenuItem separatorItem];
                [menu insertItem:item atIndex:at++];
                [rest addObject:item];
            } else if ([kind isEqualToString:@"I"]) {
                NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:line[2] action:nil keyEquivalent:@""];
                [menu insertItem:item atIndex:at++];
                [ours addObject:item];
                fill_item(item, line);
            }
        }
        return 0;
    }
}

int32_t daw_app_next_command(void) {
    if (picked_count == 0) return -1;
    int32_t first = picked[0];
    picked_count--;
    memmove(picked, picked + 1, picked_count * sizeof *picked);
    return first;
}

void daw_app_about(void) {
    @autoreleasepool {
        [NSApp orderFrontStandardAboutPanelWithOptions:@{
            NSAboutPanelOptionApplicationName: @"CrimSound",
            NSAboutPanelOptionApplicationIcon: NSApp.applicationIconImage ?: [NSImage new],
            @"Copyright": @"A multitrack recorder and sequencer for the Mac",
        }];
    }
}

void daw_app_copy(const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSString *copied = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!copied) return;
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:copied forType:NSPasteboardTypeString];
    }
}
