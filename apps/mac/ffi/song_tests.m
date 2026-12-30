// Run in a Mac window session. No project, provider or audio device needed.
// cd apps/mac/ffi && clang -fobjc-arc -undefined dynamic_lookup -framework Cocoa -framework QuartzCore -framework UniformTypeIdentifiers song_tests.m shell.m window.m gate.m vocals_voices.m vocals_setup.m local_setup.m -o /tmp/song-tests && /tmp/song-tests
#import "song.m"
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

void daw_log(const char *level, const char *event, int32_t status, const char *detail) { (void)level; (void)event; (void)status; (void)detail; }

static NSEvent *pointer(SongGrid *grid, NSPoint point, NSEventType type) {
    return [NSEvent mouseEventWithType:type location:[grid convertPoint:point toView:nil]
        modifierFlags:0 timestamp:0 windowNumber:grid.window.windowNumber context:nil
        eventNumber:0 clickCount:1 pressure:1];
}

// By its name, shell.m takes the window for the app's.
@interface UiMetalView : NSView
@end
@implementation UiMetalView
@end

static NSWindow *app;
static int helper = -1; // a program connected to the MCP server's socket
static int answers;

// One turn of the app: the UI package's wait for events, and then a tick, which answers the programs that call.
static void turn(void) {
    @autoreleasepool {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate dateWithTimeIntervalSinceNow:0.03] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (e) [NSApp sendEvent:e];
        uint8_t line[100];
        uint32_t link, first;
        if (daw_gate_next(&link, &first, line, sizeof line) > 0) daw_gate_send(link, (const uint8_t *)"yes", 3);
        struct pollfd p = {.fd = helper, .events = POLLIN};
        if (poll(&p, 1, 0) == 1 && read(helper, line, sizeof line) > 0) answers++;
    }
}

static void turns(int count) { while (count--) turn(); }

// Opens the editor, has the app go on meanwhile, does `act` in it, and presses a button.
static NSDictionary *edit(NSDictionary *sheet, void (^act)(NSWindow *editor), NSModalResponse button) {
    NSData *text = [NSJSONSerialization dataWithJSONObject:sheet options:0 error:nil];
    daw_app_lyric_open(text.bytes, text.length);
    for (int i = 0; i < 100 && !app.attachedSheet; i++) turn();
    assert(app.attachedSheet && !NSApp.modalWindow);
    int before = answers;
    assert(write(helper, "ask\n", 4) == 4);
    turns(30);
    assert(answers == before + 1);
    act(app.attachedSheet);
    [app endSheet:app.attachedSheet returnCode:button];
    static uint8_t out[262144];
    int64_t n = 0;
    for (int i = 0; i < 100 && !n; i++) {
        turn();
        n = daw_app_lyric_result(out, sizeof out);
        if (!n && i > 30 && app.attachedSheet) return nil; // it stays open
    }
    assert(n && !app.attachedSheet);
    return n < 0 ? @{} : [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:out length:(NSUInteger)n] options:0 error:nil];
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        SongGrid *grid = [SongGrid new];
        grid.editor = [NSTextView new];
        grid.ppq = 960;
        grid.notes = [NSMutableArray array];
        grid.editor.string = @"[Verse]\nlet it glow +\n[Chorus]\nDay-light";
        [grid reconcile];
        assert(grid.notes.count == 6);
        grid.notes[4][@"pitch"] = @65;
        grid.notes[4][@"start"] = @4800;
        grid.editor.string = @"[Verse]\nlet us all glow +\n[Chorus]\nDay-light";
        [grid reconcile];
        assert(grid.notes.count == 7 && [grid.notes[5][@"pitch"] intValue] == 65);
        assert([grid.notes[5][@"start"] intValue] == 4800);

        // Select all, then type a replacement over several text events.
        NSString *full = grid.editor.string.copy;
        grid.editor.string = @"l";
        [grid reconcile];
        grid.editor.string = @"let us all";
        [grid reconcile];
        grid.editor.string = full;
        [grid reconcile];
        assert([grid.notes[5][@"pitch"] intValue] == 65 && [grid.notes[5][@"start"] intValue] == 4800);

        NSWindow *window = [[NSWindow alloc] initWithContentRect:grid.frame styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        window.contentView = grid;
        NSRect box = [grid box:5];
        NSPoint center = NSMakePoint(NSMidX(box), NSMidY(box));
        [grid mouseDown:pointer(grid, center, NSEventTypeLeftMouseDown)];
        [grid mouseDragged:pointer(grid, NSMakePoint(center.x-beat/4, center.y-row), NSEventTypeLeftMouseDragged)];
        assert([grid.notes[5][@"start"] intValue] == 4560 && [grid.notes[5][@"pitch"] intValue] == 66);
        box = [grid box:5];
        NSPoint edge = NSMakePoint(NSMaxX(box)-2, NSMidY(box));
        [grid mouseDown:pointer(grid, edge, NSEventTypeLeftMouseDown)];
        [grid mouseDragged:pointer(grid, NSMakePoint(edge.x+beat/4, edge.y), NSEventTypeLeftMouseDragged)];
        assert([grid.notes[5][@"len"] intValue] == 720);

        // Words under a heading go to that section, a new line to a bar of its own, and the second chorus to the second one.
        SongGrid *song = [SongGrid new];
        song.editor = [NSTextView new];
        song.ppq = 960;
        song.barSteps = 16;
        song.notes = [NSMutableArray array];
        song.places = @[@{@"name":@"Verse",@"start":@0,@"len":@15360}, @{@"name":@"Chorus 1",@"start":@15360,@"len":@15360}, @{@"name":@"Chorus 2",@"start":@46080,@"len":@15360}];
        song.editor.string = @"[Verse]\nstay with\nme now\n[Chorus]\nday-light\n[Chorus]\nday-light";
        [song reconcile];
        NSArray *starts = [song.notes valueForKey:@"start"];
        assert([starts isEqual:(@[@0, @480, @3840, @4320, @15360, @15840, @46080, @46560])]);

        // Off the screen: nobody has to see it.
        app = [[NSWindow alloc] initWithContentRect:NSMakeRect(-9000, -9000, 1200, 800) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        app.contentView = [UiMetalView new];
        [app orderFront:nil];
        char dir[] = "/tmp/song.XXXXXX", sock[40];
        assert(mkdtemp(dir));
        snprintf(sock, sizeof sock, "%s/s", dir);
        assert(daw_gate_start((const uint8_t *)sock, strlen(sock)) == 0);
        struct sockaddr_un at = {.sun_family = AF_UNIX};
        strlcpy(at.sun_path, sock, sizeof at.sun_path);
        helper = socket(AF_UNIX, SOCK_STREAM, 0);
        assert(connect(helper, (struct sockaddr *)&at, sizeof at) == 0);

        // Highlighted words are what is sung.
        NSDictionary *sheet = @{@"ppq":@960, @"lyrics":grid.editor.string, @"notes":grid.notes, @"places":@[], @"from":@5};
        NSDictionary *out = edit(sheet, ^(NSWindow *editor) {
            NSTextView *v = (id)editor.firstResponder;
            assert([v isKindOfClass:NSTextView.class] && v.selectedRange.location == 0 && !v.selectedRange.length);
            v.selectedRange = NSMakeRange([v.string rangeOfString:@"Day"].location, 9);
        }, NSAlertFirstButtonReturn);
        assert([out[@"first"] intValue] == 5 && [out[@"stop"] intValue] == 7);
        assert([out[@"notes"][5][@"pitch"] intValue] == 66);

        // Without a selection it is all of them, and Apply alone sings nothing.
        sheet = @{@"ppq":@960, @"beat":@4, @"bar":@16, @"from":@5, @"places":song.places, @"lyrics":song.editor.string, @"notes":song.notes};
        for (NSNumber *button in @[@(NSAlertFirstButtonReturn), @(NSAlertThirdButtonReturn)]) {
            out = edit(sheet, ^(NSWindow *editor) {
                NSData *shot = [editor.contentView dataWithPDFInsideRect:editor.contentView.bounds];
                if (getenv("SONG_SHOT")) [shot writeToFile:@(getenv("SONG_SHOT")) atomically:YES];
            }, button.integerValue);
            assert([out[@"first"] intValue] == 0 && [out[@"stop"] intValue] == (button.integerValue == NSAlertFirstButtonReturn ? 8 : 0));
        }
        assert([edit(sheet, ^(NSWindow *editor) { (void)editor; }, NSAlertSecondButtonReturn) isEqual:@{}]);

        // With nothing to apply it stays, with what was typed, and can be cancelled then.
        sheet = @{@"ppq":@960, @"lyrics":@"", @"notes":@[], @"places":@[], @"from":@1};
        assert(!edit(sheet, ^(NSWindow *editor) { [(NSTextView *)editor.firstResponder setString:@"[Verse]"]; }, NSAlertThirdButtonReturn));
        assert([[(NSTextView *)app.attachedSheet.firstResponder string] isEqualToString:@"[Verse]"]);

        // Another question goes over it, and the editor is still there after that.
        NSWindow *editor = app.attachedSheet;
        __block NSInteger answer = 0;
        app_ask([NSAlert new], ^(NSInteger chosen) { answer = chosen; });
        turns(30);
        assert(editor.attachedSheet && app.attachedSheet == editor);
        [editor endSheet:editor.attachedSheet returnCode:NSAlertFirstButtonReturn];
        turns(30);
        assert(answer == NSAlertFirstButtonReturn && !editor.attachedSheet && app.attachedSheet == editor);
        [app endSheet:editor returnCode:NSAlertSecondButtonReturn];
        turns(30);
        uint8_t none[1];
        assert(!app.attachedSheet && daw_app_lyric_result(none, 1) == -1);
        daw_gate_stop();
        rmdir(dir);
        puts("song: ok");
    }
}
