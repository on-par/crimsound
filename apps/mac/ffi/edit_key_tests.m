// Whose the keys of the Edit menu are: a text's of AppKit in a sheet or a panel, or the arrangement's. `make test-edit-keys`.
// It is never the active app, shows nothing and leaves the clipboard alone: the text only counts what it is told.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

void daw_log(const char *level, const char *event, int32_t status, const char *detail) { (void)level, (void)event, (void)status, (void)detail; }
void app_wake_ui(void) {}
uint64_t blood_ui_set_cursor(uint64_t host, uint32_t kind) { (void)host, (void)kind; return 0; }

static int failed;
#define SEE(what, ...) do { if (!(__VA_ARGS__)) { failed++; fprintf(stderr, "edit keys, line %d: %s: %s\n", __LINE__, what, #__VA_ARGS__); } } while (0)

@interface UiMetalView : NSView
@end
@implementation UiMetalView
- (BOOL)acceptsFirstResponder { return YES; }
@end
NSView *app_view(NSWindow *w) { return [w.contentView isKindOfClass:UiMetalView.class] ? w.contentView : nil; } // as window.m has it
// A plugin that draws its own text, of which AppKit knows nothing.
@interface PluginView : NSView
@end
@implementation PluginView
- (BOOL)acceptsFirstResponder { return YES; }
@end

static int cuts, copies, pastes;
@interface Text : NSTextView
@end
@implementation Text
- (void)cut:(id)sender { (void)sender; cuts++; }
- (void)copy:(id)sender { (void)sender; copies++; }
- (void)paste:(id)sender { (void)sender; pastes++; }
@end

// The window with the keyboard, without taking it from the app the person is in.
static NSWindow *front;
static NSWindow *key_window(id self, SEL cmd) { (void)self, (void)cmd; return front; }
static void bring(NSWindow *w) {
    front = w;
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidBecomeKeyNotification object:w];
}

static bool bar_only; // asks the menu bar alone, as the UI package does for the app's own window
static int left;      // keys that it did not take then
static void press(NSString *key, uint16_t code, NSEventModifierFlags flags) {
    NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:front.windowNumber context:nil characters:key charactersIgnoringModifiers:key isARepeat:NO keyCode:code];
    if (!bar_only) [NSApp sendEvent:e];
    else if (![NSApp.mainMenu performKeyEquivalent:e]) left++;
}
static void undo(void) { press(@"z", 6, NSEventModifierFlagCommand); }
static void redo(void) { press(@"Z", 6, NSEventModifierFlagCommand | NSEventModifierFlagShift); }
static void cut(void) { press(@"x", 7, NSEventModifierFlagCommand); }
static void copy(void) { press(@"c", 8, NSEventModifierFlagCommand); }
static void paste(void) { press(@"v", 9, NSEventModifierFlagCommand); }
static void all(void) { press(@"a", 0, NSEventModifierFlagCommand); }
// The app's window says that it has a sheet, so that none has to be shown.
@interface AppWindow : NSWindow
@property (strong) NSWindow *over;
@end
@implementation AppWindow
- (NSWindow *)attachedSheet { return self.over; }
@end

static void press_all(void) { undo(), redo(), cut(), copy(), paste(), all(); }

static void menus(bool on, bool field) {
    static const char *names[] = {"Undo\tcmd+z", "Redo\tcmd+shift+z", "Cut\tcmd+x", "Copy\tcmd+c", "Paste\tcmd+v", "Select All\tcmd+a", "Delete\tbackspace"};
    NSMutableString *spec = [@"M\tEdit" mutableCopy];
    for (int i = 0; i < 7; i++) [spec appendFormat:@"\nI\t%d\t%s\t%d\t%d", 10 + i, names[i], field ? (i < 6 ? 5 : 0) : on, i + 1];
    NSData *text = [spec dataUsingEncoding:NSUTF8StringEncoding];
    SEE("the menus are taken", daw_app_set_menus(text.bytes, text.length) == 0);
}
static int commands(void) {
    int n = 0;
    while (daw_app_next_command() >= 0) n++;
    return n;
}
static NSMenuItem *item(NSUInteger i) { return [NSApp.mainMenu itemWithTitle:@"Edit"].submenu.itemArray[i]; }

static NSWindow *window(Class kind, NSView *content) {
    NSWindow *w = [[kind alloc] initWithContentRect:NSMakeRect(-9000, -9000, 400, 200) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
    w.releasedWhenClosed = NO;
    w.contentView = content;
    [w makeFirstResponder:content];
    return w;
}

// Everything a text can be told by keys, whatever the arrangement could do.
static void in_text(const char *where, NSWindow *w, Text *text) {
    // Off, on, and while a text of the app's own is written behind it.
    for (int as = 0; as < 3; as++) {
        bring(w);
        menus(as == 1, as == 2);
        [text.undoManager removeAllActions];
        text.string = @"";
        [text insertText:@"glow" replacementRange:NSMakeRange(0, 0)];
        [text breakUndoCoalescing];
        undo();
        SEE(where, [text.string isEqualToString:@""]);
        redo();
        SEE(where, [text.string isEqualToString:@"glow"]);
        cuts = copies = pastes = 0;
        cut(), copy(), paste(), all();
        SEE(where, cuts == 1 && copies == 1 && pastes == 1);
        SEE(where, text.selectedRange.length == 4);
        // From the menu, with the mouse.
        for (NSUInteger i = 0; i < 6; i++) SEE(where, [(id)item(i).target validateMenuItem:item(i)]);
        [NSApp sendAction:item(0).action to:item(0).target from:item(0)];
        SEE(where, [text.string isEqualToString:@""]);
        // Nothing left to undo is nothing to do, and not the arrangement's turn.
        undo(), undo();
        SEE(where, commands() == 0);
    }
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        method_setImplementation(class_getInstanceMethod(NSApplication.class, @selector(keyWindow)), (IMP)key_window);
        NSMenu *bar = [NSMenu new];
        for (NSString *name in @[@"App", @"Edit"]) {
            NSMenuItem *top = [bar addItemWithTitle:name action:nil keyEquivalent:@""];
            top.submenu = [[NSMenu alloc] initWithTitle:name];
        }
        NSApp.mainMenu = bar;
        AppWindow *app = (AppWindow *)window(AppWindow.class, [UiMetalView new]);

        // The arrangement has the keyboard: what is on is taken, what is off leaves its key to the window.
        bring(app);
        bar_only = true;
        menus(true, false);
        press_all();
        SEE("the main window's keys are commands", commands() == 6 && left == 0);
        menus(false, false);
        press_all();
        SEE("what is off swallows nothing", commands() == 0 && left == 6);
        bar_only = false;

        Text *text = [[Text alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        text.allowsUndo = YES;
        NSWindow *panel = window(NSPanel.class, text);
        in_text("a text in a panel", panel, text);

        // One that does not undo keeps the key all the same.
        [text.undoManager removeAllActions];
        text.allowsUndo = NO;
        for (int on = 0; on < 2; on++) {
            menus(on, false);
            text.string = @"glow";
            undo(), redo();
            SEE("a text without undo", commands() == 0 && [text.string isEqualToString:@"glow"]);
        }
        text.allowsUndo = YES;

        // A field for a name writes in a text that its window lends it.
        NSTextField *name = [NSTextField textFieldWithString:@""];
        NSWindow *dialog = window(NSPanel.class, name);
        Text *lent = [[Text alloc] initWithFrame:name.bounds];
        lent.fieldEditor = YES;
        lent.allowsUndo = YES;
        [dialog.contentView addSubview:lent];
        [dialog makeFirstResponder:lent];
        in_text("a field's editor", dialog, lent);

        // A plugin's window: its keys are the arrangement's until a text in it is clicked, and again after that.
        NSView *both = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        PluginView *knobs = [[PluginView alloc] initWithFrame:NSMakeRect(0, 100, 400, 100)];
        Text *search = [[Text alloc] initWithFrame:NSMakeRect(0, 0, 400, 100)];
        search.allowsUndo = YES;
        [both addSubview:knobs];
        [both addSubview:search];
        NSWindow *plugin = window(NSWindow.class, both);
        [plugin makeFirstResponder:knobs];
        bring(plugin);
        menus(false, false);
        press_all();
        SEE("a plugin, with all off", commands() == 0);
        for (NSUInteger i = 0; i < 7; i++) SEE("a plugin gets what is off", item(i).keyEquivalent.length == 0);
        [plugin makeFirstResponder:search];
        pastes = 0;
        paste();
        SEE("a text clicked in a plugin's window", pastes == 1);
        [plugin makeFirstResponder:knobs];
        paste();
        SEE("and left again", pastes == 1 && item(4).keyEquivalent.length == 0);
        [plugin makeFirstResponder:search];
        in_text("a plugin's text", plugin, search);
        [plugin makeFirstResponder:knobs];
        menus(true, false);
        undo(), redo();
        SEE("undo in front of a plugin's knobs", commands() == 2);

        // A sheet keeps the arrangement as it is, with a text in it and without.
        PluginView *bare = [PluginView new];
        NSWindow *sheet = window(NSPanel.class, bare);
        app.over = sheet;
        for (int as = 0; as < 3; as++) {
            bring(sheet);
            menus(as == 1, as == 2);
            press_all();
            SEE("a sheet without a text", commands() == 0);
        }
        Text *lyrics = [[Text alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        lyrics.allowsUndo = YES;
        sheet.contentView = lyrics;
        [sheet makeFirstResponder:lyrics];
        in_text("a sheet's text", sheet, lyrics);
        app.over = nil;

        // Back in the main window, what is off leaves its key again.
        bring(app);
        menus(false, false);
        left = 0;
        bar_only = true;
        press_all();
        SEE("the main window after a text", commands() == 0 && left == 6);

        if (!failed) puts("edit keys: ok");
        return failed != 0;
    }
}
