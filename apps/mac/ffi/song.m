// A native plain-text editor so selection, dictation, paste and text undo work as usual.
// Only Apply crosses back into the project, as a single Compose message.
#include "mac.h"
#import <Cocoa/Cocoa.h>

static NSData *result;
static const CGFloat beat = 160, row = 7;

@interface SongGrid : NSView <NSTextViewDelegate>
@property NSTextView *editor;
@property NSTextField *status;
@property NSMutableArray<NSMutableDictionary *> *notes;
// A typed replacement arrives one character at a time. Keep the deleted
// melody available while more syllables are typed at that same position.
@property NSMutableArray<NSMutableDictionary *> *spare;
@property NSInteger resumeAt;
@property NSArray<NSString *> *words;
@property NSArray<NSValue *> *ranges;
@property NSInteger ppq, beatSteps, barSteps, selected, start, duration, pitch;
@property NSPoint anchor;
@property BOOL resizing;
@end

@implementation SongGrid
- (BOOL)isFlipped { return YES; }

- (void)refresh {
    NSDictionary *last = self.notes.lastObject;
    CGFloat end = ([last[@"start"] doubleValue] + [last[@"len"] doubleValue]) / self.ppq;
    self.frameSize = NSMakeSize(MAX(840, (end + 4) * beat), 230);
    self.needsDisplay = YES;
    self.status.stringValue = [NSString stringWithFormat:@"%lu syllables   •   Drag to move or change pitch. Drag the right edge to resize.   •   Grid ¼ beat", self.words.count];
}

// Keep the unchanged prefix and suffix on their notes. Insertions use a rest
// first, then move only the notes that would collide.
- (void)reconcile {
    NSString *text = self.editor.string;
    NSMutableArray *words = [NSMutableArray array], *ranges = [NSMutableArray array];
    NSRegularExpression *tokens = [NSRegularExpression regularExpressionWithPattern:@"[^\\s-]+" options:0 error:nil];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByLines
        usingBlock:^(NSString *line, NSRange range, NSRange full, BOOL *stop) {
            (void)full; (void)stop;
            NSString *trim = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            if ([trim hasPrefix:@"["] && [trim hasSuffix:@"]"]) return;
            for (NSTextCheckingResult *m in [tokens matchesInString:text options:0 range:range]) {
                [words addObject:[text substringWithRange:m.range]];
                [ranges addObject:[NSValue valueWithRange:m.range]];
            }
        }];
    NSInteger a = 0, b = self.words.count, c = words.count;
    while (a < b && a < c && [self.words[a] isEqual:words[a]]) a++;
    while (b > a && c > a && [self.words[b-1] isEqual:words[c-1]]) { b--; c--; }
    if (b > c) {
        NSRange removed = NSMakeRange(c, b-c);
        NSMutableArray *spare = [[self.notes subarrayWithRange:removed] mutableCopy];
        if (self.resumeAt == b && self.spare.count) [spare addObjectsFromArray:self.spare];
        self.spare = spare;
        self.resumeAt = c;
        [self.notes removeObjectsInRange:removed];
    }
    for (NSInteger i = b; i < c; i++) {
        if (self.spare.count && i == self.resumeAt) {
            [self.notes insertObject:self.spare.firstObject atIndex:i];
            [self.spare removeObjectAtIndex:0];
            self.resumeAt++;
            continue;
        }
        self.spare = nil;
        NSDictionary *prev = i ? self.notes[i-1] : nil;
        NSInteger at = i ? [prev[@"start"] integerValue] + [prev[@"len"] integerValue] : self.ppq/4;
        [self.notes insertObject:[@{@"start":@(at), @"len":@(self.ppq/2), @"pitch":prev[@"pitch"] ?: @60,
            @"velocity":@90, @"channel":@0} mutableCopy] atIndex:i];
    }
    NSInteger end = 0;
    for (NSMutableDictionary *n in self.notes) {
        if ([n[@"start"] integerValue] < end) n[@"start"] = @(end);
        end = [n[@"start"] integerValue] + [n[@"len"] integerValue];
    }
    self.words = words;
    self.ranges = ranges;
    [self refresh];
}

- (void)textDidChange:(NSNotification *)note { [self reconcile]; [self follow]; }
- (void)textViewDidChangeSelection:(NSNotification *)note { [self follow]; }

- (NSRect)box:(NSInteger)i {
    NSDictionary *n = self.notes[i];
    return NSMakeRect([n[@"start"] doubleValue]*beat/self.ppq,
        30 + (72 - MAX(48, MIN(72, [n[@"pitch"] integerValue]))) * row,
        MAX(6, [n[@"len"] doubleValue]*beat/self.ppq-2), 26);
}

- (void)follow {
    self.selected = -1;
    for (NSInteger i = 0; i < (NSInteger)self.ranges.count; i++) {
        if (NSMaxRange(self.ranges[i].rangeValue) >= self.editor.selectedRange.location) {
            self.selected = i;
            [self scrollRectToVisible:NSInsetRect([self box:i], -24, 0)];
            break;
        }
    }
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirty {
    [[NSColor colorWithWhite:0.10 alpha:1] setFill];
    NSRectFill(dirty);
    NSDictionary *label = @{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName:NSColor.whiteColor};
    NSInteger perBeat = MAX(self.beatSteps ?: 4, 1), perBar = MAX(self.barSteps ?: 16, 1); // in quarters of a quarter note
    for (NSInteger j = floor(NSMinX(dirty)*4/beat); j <= NSMaxX(dirty)*4/beat; j++) {
        [[NSColor colorWithWhite:1 alpha:j%perBar==0 ? .36 : j%perBar%perBeat==0 ? .18 : .06] setFill];
        NSRectFill(NSMakeRect(j*beat/4, 0, 1, 230));
        if (j%perBar%perBeat==0) [[NSString stringWithFormat:@"%ld.%ld", (long)(j/perBar+1), (long)(j%perBar/perBeat+1)]
            drawAtPoint:NSMakePoint(j*beat/4+5, 5) withAttributes:label];
    }
    NSArray *names = @[@"C",@"C♯",@"D",@"D♯",@"E",@"F",@"F♯",@"G",@"G♯",@"A",@"A♯",@"B"];
    for (NSInteger i = 0; i < (NSInteger)self.notes.count; i++) {
        NSRect r = [self box:i];
        if (!NSIntersectsRect(r, dirty)) continue;
        [(i == self.selected ? [NSColor colorWithRed:.84 green:.14 blue:.32 alpha:1] :
            [NSColor colorWithRed:.18 green:.38 blue:.46 alpha:1]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:5 yRadius:5] fill];
        NSInteger p = [self.notes[i][@"pitch"] integerValue];
        NSString *title = [NSString stringWithFormat:@"%@  %@%ld", self.words[i], names[p%12], p/12-1];
        [title drawInRect:NSMakeRect(r.origin.x+4,r.origin.y+5,MAX(1,r.size.width-11),15) withAttributes:label];
        [NSColor.whiteColor setFill];
        NSRectFill(NSMakeRect(NSMaxX(r)-4, r.origin.y+7, 1, 12));
    }
}

- (void)mouseDown:(NSEvent *)e {
    self.anchor = [self convertPoint:e.locationInWindow fromView:nil];
    self.selected = -1;
    for (NSInteger i=0; i<(NSInteger)self.notes.count; i++) {
        NSRect r = [self box:i];
        if (!NSPointInRect(self.anchor, r)) continue;
        self.editor.selectedRange = self.ranges[i].rangeValue;
        [self.editor scrollRangeToVisible:self.editor.selectedRange];
        self.selected = i;
        self.resizing = self.anchor.x >= NSMaxX(r)-9;
        self.start = [self.notes[i][@"start"] integerValue];
        self.duration = [self.notes[i][@"len"] integerValue];
        self.pitch = [self.notes[i][@"pitch"] integerValue];
        break;
    }
    self.needsDisplay = YES;
}

- (void)mouseDragged:(NSEvent *)e {
    NSInteger i = self.selected;
    if (i < 0 || i >= (NSInteger)self.notes.count) return;
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger delta = lround((pt.x-self.anchor.x)*4/beat)*self.ppq/4;
    NSInteger lo = i ? [self.notes[i-1][@"start"] integerValue]+[self.notes[i-1][@"len"] integerValue] : 0;
    NSInteger hi = i+1 < (NSInteger)self.notes.count ? [self.notes[i+1][@"start"] integerValue] : NSIntegerMax;
    if (self.resizing) {
        self.notes[i][@"len"] = @(MIN(hi-self.start, MAX(self.ppq/4,self.duration+delta)));
    } else {
        self.notes[i][@"start"] = @(MAX(lo, MIN(hi-self.duration,self.start+delta)));
        self.notes[i][@"pitch"] = @(MAX(0, MIN(127,self.pitch-lround((pt.y-self.anchor.y)/row))));
    }
    [self refresh];
}
@end

static NSScrollView *scroll(NSView *view, NSRect frame, BOOL horizontal) {
    NSScrollView *sc = [[NSScrollView alloc] initWithFrame:frame];
    sc.hasVerticalScroller = !horizontal;
    sc.hasHorizontalScroller = horizontal;
    sc.documentView = view;
    return sc;
}

NSPopUpButton *vocals_voice_menu(NSRect frame); // vocals_voices.m

static NSData *editSong(NSDictionary *sheet) {
    NSAlert *dialog = [NSAlert new];
    dialog.messageText = @"Lyrics & melody";
    dialog.informativeText = @"Put [Verse] or [Chorus] on its own line. Split syllables with hyphens. Use + for a held vowel. Gaps are rests.";
    if ([sheet[@"draft"] length] && [sheet[@"lyrics"] length])
        dialog.informativeText = [@"Apply replaces the words of the selected clip. To keep them, cancel, deselect it and open the draft again. " stringByAppendingString:dialog.informativeText];
    NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0,0,840,435)];
    SongGrid *grid = [SongGrid new];
    grid.ppq = [sheet[@"ppq"] integerValue];
    grid.beatSteps = [sheet[@"beat"] integerValue];
    grid.barSteps = [sheet[@"bar"] integerValue];
    grid.notes = [sheet[@"notes"] mutableCopy];
    grid.status = [NSTextField labelWithString:@""];
    grid.status.frame = NSMakeRect(0,244,840,22);
    [panel addSubview:grid.status];
    grid.editor = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,820,130)];
    grid.editor.richText = NO;
    grid.editor.allowsUndo = YES;
    grid.editor.font = [NSFont systemFontOfSize:17];
    grid.editor.textContainerInset = NSMakeSize(10,8);
    grid.editor.string = sheet[@"lyrics"];
    // A bare MIDI selection starts with one editable placeholder per note.
    if (!grid.editor.string.length && grid.notes.count) {
        NSMutableArray *la = [NSMutableArray array];
        for (NSUInteger i=0; i<grid.notes.count; i++) [la addObject:@"la"];
        grid.editor.string = [la componentsJoinedByString:@" "];
    }
    NSMutableArray *initial = [NSMutableArray array];
    for (NSUInteger i=0; i<grid.notes.count; i++) [initial addObject:@""];
    grid.words = initial;
    [panel addSubview:scroll(grid.editor,NSMakeRect(0,272,840,131),NO)];
    [panel addSubview:scroll(grid,NSMakeRect(0,0,840,242),YES)];
    NSTextField *hint = [NSTextField labelWithString:
        @"Select words to sing, or place the cursor in a section. Long sections split into 30-second phrases."];
    hint.frame = NSMakeRect(0,410,560,20);
    [panel addSubview:hint];
    [panel addSubview:vocals_voice_menu(NSMakeRect(566,406,276,26))];
    [grid reconcile];
    if (grid.words.count != initial.count) {
        NSAlert *fit = [NSAlert new];
        fit.messageText = @"The number of melody notes has changed";
        fit.informativeText = @"Fit the lyrics to the notes in order? Extra notes at the end will be removed or missing notes added when you apply.";
        [fit addButtonWithTitle:@"Fit Lyrics"];
        [fit addButtonWithTitle:@"Cancel"];
        if (fit.runModal != NSAlertFirstButtonReturn) return NSData.data;
    }
    // New words go over the old ones as an edit does, so that lines which stay keep their notes.
    if ([sheet[@"draft"] length]) {
        grid.editor.string = sheet[@"draft"];
        [grid reconcile];
    }
    grid.editor.delegate = grid;
    [grid follow];
    dialog.accessoryView = panel;
    dialog.window.initialFirstResponder = grid.editor;
    [dialog addButtonWithTitle:@"Apply"];
    [dialog addButtonWithTitle:@"Cancel"];
    [dialog addButtonWithTitle:@"Apply & Sing"];
    for (;;) {
        NSModalResponse answer = dialog.runModal;
        if (answer != NSAlertFirstButtonReturn && answer != NSAlertThirdButtonReturn) return NSData.data;
        if (!grid.words.count || grid.words.count > 1024 || [grid.editor.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 32768) {
            grid.status.stringValue = @"Enter 1–1024 syllables and at most 32 KB of text.";
            continue;
        }
        NSInteger first = 0, stop = 0;
        if (answer == NSAlertThirdButtonReturn) {
            NSRange selection = grid.editor.selectedRange;
            if (!selection.length) {
                NSUInteger from = 0, to = grid.editor.string.length;
                NSRegularExpression *headers = [NSRegularExpression regularExpressionWithPattern:@"(?m)^[ \\t]*\\[[^\\n]+\\][ \\t]*$" options:0 error:nil];
                for (NSTextCheckingResult *m in [headers matchesInString:grid.editor.string options:0 range:NSMakeRange(0,to)]) {
                    if (m.range.location <= selection.location) from = NSMaxRange(m.range);
                    else { to = m.range.location; break; }
                }
                selection = NSMakeRange(from,to-from);
            }
            for (NSValue *v in grid.ranges) {
                if (NSMaxRange(v.rangeValue) <= selection.location) first++;
                if (v.rangeValue.location < NSMaxRange(selection)) stop++;
            }
            if (first >= stop || [grid.words[first] isEqual:@"+"]) {
                grid.status.stringValue = @"Start the selection with a syllable, not a hold.";
                continue;
            }
        }
        return [NSJSONSerialization dataWithJSONObject:@{@"lyrics":grid.editor.string, @"notes":grid.notes,
            @"first":@(first), @"stop":@(stop)} options:0 error:nil] ?: NSData.data;
    }
}

void daw_app_lyric_open(const uint8_t *bytes, size_t len) {
    NSData *data = [NSData dataWithBytes:bytes length:len];
    result = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        result = editSong([NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil]);
    });
}

int64_t daw_app_lyric_result(uint8_t *out, size_t cap) {
    if (!result) return 0;
    size_t n = result.length;
    if (n && n <= cap) memcpy(out, result.bytes, n);
    result = nil;
    return n && n <= cap ? (int64_t)n : -1;
}
