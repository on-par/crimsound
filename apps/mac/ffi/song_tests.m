// Run in a Mac window session. No project, provider or audio device needed.
// clang -fobjc-arc -framework Cocoa -framework UniformTypeIdentifiers apps/mac/ffi/song_tests.m apps/mac/ffi/vocals_voices.m apps/mac/ffi/vocals_setup.m apps/mac/ffi/local_setup.m -o /tmp/song-tests && /tmp/song-tests
#import "song.m"

void daw_log(const char *level, const char *event, int32_t status, const char *detail) { (void)level; (void)event; (void)status; (void)detail; }

static NSEvent *pointer(SongGrid *grid, NSPoint point, NSEventType type) {
    return [NSEvent mouseEventWithType:type location:[grid convertPoint:point toView:nil]
        modifierFlags:0 timestamp:0 windowNumber:grid.window.windowNumber context:nil
        eventNumber:0 clickCount:1 pressure:1];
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

        // Highlighted words are what is sung.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            NSTextView *v = (id)NSApp.modalWindow.firstResponder;
            assert([v isKindOfClass:NSTextView.class] && v.selectedRange.location == 0 && !v.selectedRange.length);
            v.selectedRange = NSMakeRange([v.string rangeOfString:@"Day"].location, 9);
            [NSApp stopModalWithCode:NSAlertFirstButtonReturn];
        });
        NSDictionary *sheet = @{@"ppq":@960, @"lyrics":grid.editor.string, @"notes":grid.notes, @"places":@[], @"from":@5};
        NSDictionary *out = [NSJSONSerialization JSONObjectWithData:editSong(sheet) options:0 error:nil];
        assert([out[@"first"] intValue] == 5 && [out[@"stop"] intValue] == 7);
        assert([out[@"notes"][5][@"pitch"] intValue] == 66);

        // Without a selection it is all of them, and Apply alone sings nothing.
        for (NSNumber *button in @[@(NSAlertFirstButtonReturn), @(NSAlertThirdButtonReturn)]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                NSData *shot = [NSApp.modalWindow.contentView dataWithPDFInsideRect:NSApp.modalWindow.contentView.bounds];
                if (getenv("SONG_SHOT")) [shot writeToFile:@(getenv("SONG_SHOT")) atomically:YES];
                [NSApp stopModalWithCode:button.integerValue];
            });
            out = [NSJSONSerialization JSONObjectWithData:editSong(@{@"ppq":@960, @"beat":@4, @"bar":@16, @"from":@5, @"places":song.places, @"lyrics":song.editor.string, @"notes":song.notes}) options:0 error:nil];
            assert([out[@"first"] intValue] == 0 && [out[@"stop"] intValue] == (button.integerValue == NSAlertFirstButtonReturn ? 8 : 0));
        }
    }
}
