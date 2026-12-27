#include "heard.h"
#include <stdio.h>

static int failed;

static void is(int line, NSString *want) {
    if ([heard_text() isEqualToString:want]) return;
    failed++;
    fprintf(stderr, "heard_tests.m:%d: \"%s\" and not \"%s\"\n", line, heard_text().UTF8String, want.UTF8String);
}
#define IS(want) is(__LINE__, want)

int main(void) {
    @autoreleasepool {
        // One sentence, guessed again and again.
        heard_forget();
        for (NSString *t in @[ @"I", @"I want", @"Eye want a", @"I want a warm track at 92 BPM" ]) heard_take(t, false);
        IS(@"I want a warm track at 92 BPM");

        // It starts anew after a pause, and says so.
        heard_take(@"I want a warm track at 92 BPM", true);
        IS(@"I want a warm track at 92 BPM");
        heard_take(@"and", false);
        heard_take(@"and dusty drums", true);
        heard_take(@"and", false); // the same word as the last sentence began with
        heard_take(@"and dusty keys", false);
        IS(@"I want a warm track at 92 BPM and dusty drums and dusty keys");
        heard_take(@"", true);
        IS(@"I want a warm track at 92 BPM and dusty drums and dusty keys");

        // It starts anew and does not say so.
        heard_forget();
        heard_take(@"four bars of mellow chords at 80 BPM", false);
        heard_take(@"With", false);
        heard_take(@"With a bass", false);
        IS(@"four bars of mellow chords at 80 BPM With a bass");

        // A version that keeps everything, though it says that a sentence is over.
        heard_forget();
        heard_take(@"four bars of mellow chords", true);
        heard_take(@"Four bars of mellow chords with a bass", true);
        heard_take(@"four bars of mellow chords with a bass and drums", false);
        IS(@"four bars of mellow chords with a bass and drums");

        // It gives all of it once more at the end.
        heard_forget();
        heard_take(@"four bars of mellow chords", true);
        heard_take(@"with a bass", true);
        heard_take(@"four bars of mellow chords with a bass", true);
        IS(@"four bars of mellow chords with a bass");

        // Another recognizer goes on.
        heard_forget();
        heard_take(@"a slow beat", false);
        heard_keep();
        heard_keep();
        IS(@"a slow beat");
        heard_take(@"a slow bass", false);
        IS(@"a slow beat a slow bass");
        heard_forget();
        IS(@"");
    }
    if (!failed) puts("heard: ok");
    return failed != 0;
}
