// Says what the control under the pointer is, once the pointer has rested on it. The words are those that a screen
// reader is told, so a control that `tip` in ui/theme.blood gives some shows them here, and nothing else has to know.
#include "mac.h"
#import <Cocoa/Cocoa.h>

NSView *app_view(NSWindow *window); // window.m

static const NSTimeInterval REST = 0.5, LONGEST = 10;
static const CGFloat WIDEST = 280, PAD_X = 8, PAD_Y = 4, UNDER_POINTER = 20;

static NSTimer *timer; // waits for the pointer to rest, or watches over the open tip
static NSPanel *panel;
static NSTextField *words;

// A name that is only a sign, or that the words repeat, is left out.
static NSString *text_of(NSAccessibilityElement *el) {
    if ([el.accessibilityRole isEqualToString:NSAccessibilityTextFieldRole]) return nil;
    id value = el.accessibilityValue;
    // A label has no words but its own, which can be read.
    if (![value isKindOfClass:NSString.class] || [value length] == 0 || [el.accessibilityRole isEqualToString:NSAccessibilityStaticTextRole]) return nil;
    NSString *name = el.accessibilityTitle ?: el.accessibilityLabel;
    if (name.length < 3 || [value localizedCaseInsensitiveContainsString:name]) return value;
    return [NSString stringWithFormat:@"%@: %@", name, value];
}

// The topmost element there that has something to say. The view's own hit test stops at groups that only hold others.
static NSString *text_at(NSArray *elements, NSPoint at) {
    for (NSAccessibilityElement *el in elements.reverseObjectEnumerator) {
        if (![el isKindOfClass:NSAccessibilityElement.class]) continue;
        NSString *text = text_at(el.accessibilityChildren, at);
        if (!text && NSPointInRect(at, el.accessibilityFrame)) text = text_of(el);
        if (text) return text;
    }
    return nil;
}

static void put_away(void) {
    [timer invalidate];
    timer = nil;
    [panel orderOut:nil];
}

static void make_panel(void) {
    panel = [[NSPanel alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:YES];
    panel.releasedWhenClosed = NO;
    panel.level = NSPopUpMenuWindowLevel;
    panel.ignoresMouseEvents = YES;
    panel.hidesOnDeactivate = YES;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    NSView *box = [NSView new];
    box.wantsLayer = YES;
    box.layer.backgroundColor = [NSColor colorWithSRGBRed:0x2a / 255.0 green:0x2e / 255.0 blue:0x36 / 255.0 alpha:1].CGColor;
    box.layer.borderColor = [NSColor colorWithSRGBRed:0x4b / 255.0 green:0x51 / 255.0 blue:0x5c / 255.0 alpha:1].CGColor;
    box.layer.borderWidth = 1;
    box.layer.cornerRadius = 5;
    words = [NSTextField wrappingLabelWithString:@""];
    words.selectable = NO;
    words.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    words.textColor = [NSColor colorWithSRGBRed:0xe6 / 255.0 green:0xe8 / 255.0 blue:0xec / 255.0 alpha:1];
    [box addSubview:words];
    panel.contentView = box;
    // The control has told a screen reader already.
    panel.accessibilityElement = NO;
}

static void show(NSString *text, NSPoint at, NSScreen *screen) {
    if (!panel) make_panel();
    words.stringValue = text;
    NSSize size = [words.cell cellSizeForBounds:NSMakeRect(0, 0, WIDEST, CGFLOAT_MAX)];
    size = NSMakeSize(ceil(size.width), ceil(size.height));
    words.frame = NSMakeRect(PAD_X, PAD_Y, size.width, size.height);
    NSRect room = screen.visibleFrame;
    NSRect to = NSMakeRect(at.x, at.y - UNDER_POINTER - size.height - 2 * PAD_Y, size.width + 2 * PAD_X, size.height + 2 * PAD_Y);
    if (NSMinY(to) < NSMinY(room)) to.origin.y = at.y + PAD_Y;
    to.origin.x = fmax(fmin(to.origin.x, NSMaxX(room) - to.size.width), NSMinX(room));
    [panel setFrame:to display:YES];
    [panel orderFront:nil];
}

static void wait_over(NSView *view);

static void rested(NSView *view) {
    __weak NSView *over = view;
    NSPoint at = NSEvent.mouseLocation;
    NSString *text = NSEvent.pressedMouseButtons ? nil : text_at(view.accessibilityChildren, at);
    if (!text) return;
    show(text, at, view.window.screen);
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:LONGEST];
    // It stays while the pointer is on the control. What is said there next, or by the next control, waits again.
    timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        (void)t;
        NSView *v = over;
        bool here = v.window.visible && NSApp.active;
        bool same = here && [text_at(v.accessibilityChildren, NSEvent.mouseLocation) isEqualToString:text];
        if (same && end.timeIntervalSinceNow > 0) return;
        put_away();
        if (here && !same) wait_over(v);
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

static void wait_over(NSView *view) {
    __weak NSView *over = view;
    put_away();
    timer = [NSTimer timerWithTimeInterval:REST repeats:NO block:^(NSTimer *t) {
        (void)t;
        timer = nil;
        NSView *v = over;
        if (v.window.visible && NSApp.active) rested(v);
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

void daw_app_show_tips(void) {
    static bool shown;
    if (shown) return;
    shown = true;
    // Keys and the wheel do not come by here: the UI package takes them out of the queue itself.
    NSEventMask presses = NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown;
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved | presses handler:^NSEvent *(NSEvent *e) {
        if (e.type != NSEventTypeMouseMoved) put_away();
        else if (!panel.visible) {
            NSView *view = app_view(e.window);
            if (view) wait_over(view);
            else put_away();
        }
        return e;
    }];
}
