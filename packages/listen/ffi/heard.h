// What a recognizer has understood since listening began, for the speech.m of both apps, which are the only ones to
// include this. The recognizer does not keep it itself: after a pause, some versions of macOS and iOS go on with a text
// that lacks all that was said before it, and after a longer one it may end by itself and has to be started again.
//
// Main thread only. `make test-heard`.
#pragma once
#import <Foundation/Foundation.h>

// Shorter than this, a text that is replaced by another was a first guess and not a sentence.
enum { HEARD_GUESS = 20, HEARD_START = 12 };
// A recognizer that has ended is started again, unless it has lasted no longer than this so often in a row.
enum { HEARD_SHORT_MS = 1000, HEARD_TRIES = 3 };

static NSString *heard_before = @"", *heard_now = @""; // what earlier sentences said, and the one being spoken
static bool heard_paused;

static inline void heard_forget(void) {
    heard_before = heard_now = @"";
    heard_paused = false;
}

static inline NSString *heard_text(void) {
    if (!heard_before.length) return heard_now;
    return heard_now.length ? [NSString stringWithFormat:@"%@ %@", heard_before, heard_now] : heard_before;
}

// What comes next is a new text, as from a new recognizer.
static inline void heard_keep(void) {
    heard_before = heard_text();
    heard_now = @"";
    heard_paused = false;
}

static inline bool heard_same_start(NSString *a, NSString *b) {
    NSUInteger n = MIN(b.length, (NSUInteger)HEARD_START);
    return n && a.length >= n && [a compare:[b substringToIndex:n] options:NSCaseInsensitiveSearch range:NSMakeRange(0, n)] == NSOrderedSame;
}

// The recognizer's text as it is now, and whether it says that a sentence is over.
static inline void heard_take(NSString *text, bool over) {
    if (text.length) {
        NSString *all = heard_text();
        if (heard_before.length && text.length * 5 >= all.length * 4 && heard_same_start(text, all)) {
            heard_before = @""; // at the end it may give all of it once more
        } else if (heard_now.length) {
            // Words that are still being guessed change, but the text does not shrink to a fraction.
            bool shrunk = text.length * 2 < heard_now.length, same = heard_same_start(text, heard_now);
            if (heard_paused ? shrunk || !same : shrunk && !same && heard_now.length >= HEARD_GUESS) heard_keep();
        }
        heard_now = [text copy];
        heard_paused = false;
    }
    if (over) heard_paused = true;
}
