// Run in a Mac window session. No project, provider or audio device needed.
// clang -fobjc-arc -framework Cocoa -framework UniformTypeIdentifiers apps/mac/ffi/song_tests.m apps/mac/ffi/vocals_voices.m apps/mac/ffi/vocals_setup.m apps/mac/ffi/local_setup.m -o /tmp/song-tests && /tmp/song-tests
#import "song.m"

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

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            NSTextView *v = (id)NSApp.modalWindow.firstResponder;
            assert([v isKindOfClass:NSTextView.class]);
            v.selectedRange = NSMakeRange([v.string rangeOfString:@"Day"].location, 0);
            [NSApp stopModalWithCode:NSAlertThirdButtonReturn];
        });
        NSData *d = editSong(@{@"ppq":@960, @"vocals":@YES, @"lyrics":grid.editor.string, @"notes":grid.notes});
        NSDictionary *out = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        assert([out[@"first"] intValue] == 5 && [out[@"stop"] intValue] == 7);
        assert([out[@"notes"][5][@"pitch"] intValue] == 66);

        // A generated draft replaces the words, and lines that stay keep their notes.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [NSApp stopModalWithCode:NSAlertFirstButtonReturn];
        });
        d = editSong([NSJSONSerialization JSONObjectWithData:[NSJSONSerialization dataWithJSONObject:@{@"ppq":@960,
            @"vocals":@NO, @"lyrics":@"let it glow", @"draft":@"let us all glow", @"notes":@[
                @{@"start":@0,@"len":@480,@"pitch":@60}, @{@"start":@480,@"len":@480,@"pitch":@62},
                @{@"start":@3840,@"len":@480,@"pitch":@67}]} options:0 error:nil]
            options:NSJSONReadingMutableContainers error:nil]);
        out = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        assert([out[@"lyrics"] isEqual:@"let us all glow"] && [out[@"notes"] count] == 4);
        assert([out[@"notes"][3][@"pitch"] intValue] == 67 && [out[@"notes"][3][@"start"] intValue] == 3840);

        // For a new song there are only the draft's words.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [NSApp stopModalWithCode:NSAlertFirstButtonReturn];
        });
        d = editSong(@{@"ppq":@960, @"vocals":@NO, @"lyrics":@"", @"draft":@"[Verse]\nstay a-while", @"notes":@[]});
        out = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        assert([out[@"notes"] count] == 3);
    }
}
