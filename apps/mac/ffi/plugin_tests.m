// Tests trying plugins in a process of their own, and the note that a crash leaves: `make test-plugins`. The argument is a
// folder with the bundles that test-plugins.sh has made of plugin_test_vst3.c. What is needed of the engine is made up here.
#include "plugins.h"
#include <mach/mach_time.h>
#include <sys/wait.h>
#include <unistd.h>

static bool loud;
void daw_log(const char *level, const char *op, int32_t status, const char *detail) { if (loud) fprintf(stderr, "%s %s %d %s\n", level, op, status, detail); }
void app_wake_ui(void) {}
uint64_t engine_position(void) { return 0; }
uint64_t engine_epoch(void) { static uint64_t now; return now += 4; }
bool engine_detached(void) { return false; }
bool engine_wait_quiescent(void) { return true; }
bool engine_cycle(uint64_t *from, uint64_t *to) { *from = *to = 0; return false; }
int32_t engine_rate(void) { return DAW_SAMPLE_RATE; }
double tempo_at(uint64_t pos, double *beat) { *beat = (double)pos / DAW_SAMPLE_RATE * 2; return 120; }
DawSignature signature_at(double beat) { (void)beat; return (DawSignature){0, 4, 4}; }
uint32_t pool_here(void) { return 0; }
uint64_t autos_serial(void) { return 0; }
const Autos *autos_of(uint32_t bus) { (void)bus; return NULL; }
void plan_update(void) {}
static Plan no_delay;
const Plan *plan_now(void) { return &no_delay; }

uint32_t autos_step(const Autos *a, uint64_t pos, bool rolling, uint32_t from, uint32_t n) { (void)a, (void)pos, (void)rolling, (void)from; return n; }
float daw_auto_at(const DawPoint *points, size_t count, uint64_t at, uint32_t before) { (void)points, (void)count, (void)at, (void)before; return 0; }
Clock clock_behind(const Clock *c, uint32_t lag) { (void)lag; return *c; }
void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail) { (void)thread; daw_log(level, op, status, detail); }
Line dry_lines[DAW_BUSES][DAW_INSERTS];
void line_run(Line *line, uint32_t delay, float *l, float *r, uint32_t n) { (void)line, (void)delay, (void)l, (void)r, (void)n; }
bool engine_recording(void) { return false; }

#define CHECK(what) do { if (!(what)) { fprintf(stderr, "plugin_tests.m:%d: %s\n", __LINE__, #what); exit(1); } } while (0)

static NSString *folder;
static NSString *bundle(NSString *name) { return [folder stringByAppendingFormat:@"/%@.vst3", name]; }

typedef struct { int32_t verdict; __strong NSString *report; } Outcome;

// Has some places tried at once, as the app does.
static NSArray<NSArray *> *try_all(NSArray<NSString *> *places) {
    NSMutableDictionary<NSNumber *, NSArray *> *got = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber *> *tickets = [NSMutableArray array];
    static uint8_t text[1 << 20];
    NSUInteger next = 0;
    while (got.count < places.count) {
        while (next < places.count) {
            NSData *place = [places[next] dataUsingEncoding:NSUTF8StringEncoding];
            int32_t ticket = daw_plugin_check(place.bytes, place.length);
            CHECK(ticket >= 0);
            if (!ticket) break;
            [tickets addObject:@(ticket)];
            next++;
        }
        uint32_t ticket;
        int32_t verdict;
        int64_t n = daw_plugin_checked(&ticket, &verdict, text, sizeof text);
        if (ticket) got[@(ticket)] = @[@(verdict), [[NSString alloc] initWithBytes:text length:(NSUInteger)n encoding:NSUTF8StringEncoding]];
        else usleep(2000);
    }
    NSMutableArray *all = [NSMutableArray array];
    for (NSNumber *t in tickets) [all addObject:got[t]];
    return all;
}

static void test_checks(void) {
    NSArray *all = try_all(@[bundle(@"Fine"), bundle(@"CrashesLoading"), bundle(@"CrashesMade"), bundle(@"CrashesPlaying"), bundle(@"Hangs"), bundle(@"Refuses"), bundle(@"Exits"), bundle(@"Missing")]);
    int32_t wanted[] = {DAW_CHECK_DONE, DAW_CHECK_CRASHED, DAW_CHECK_CRASHED, DAW_CHECK_CRASHED, DAW_CHECK_HUNG, DAW_CHECK_DONE, DAW_CHECK_DONE, DAW_CHECK_DONE};
    for (NSUInteger i = 0; i < all.count; i++) {
        if ([all[i][0] intValue] != wanted[i]) fprintf(stderr, "place %lu ended as %d: %s\n", (unsigned long)i, [all[i][0] intValue], [all[i][1] UTF8String]);
        CHECK([all[i][0] intValue] == wanted[i]);
        CHECK(![all[i][1] containsString:@"noise"]);
    }
    CHECK([all[0][1] containsString:@"\"id\":\"vst3:10101010101010101010101010101010\""] && [all[0][1] containsString:@"Test Maker"] && [all[0][1] containsString:@"\"plays\":false"] && [all[0][1] containsString:@"\"processes\":true"] && [all[0][1] hasSuffix:@"{\"status\":0}\n"]);
    // One that crashes while it loads cannot say what is in it, one that crashes later has.
    CHECK([all[1][1] isEqualToString:@""] && [all[2][1] containsString:@"CrashesMade"] && ![all[2][1] containsString:@"status"]);
    CHECK([all[5][1] containsString:@"{\"status\":-20011}"]);
    // Ending the process itself is no way to pass: the status is missing.
    CHECK([all[6][1] containsString:@"Exits"] && ![all[6][1] containsString:@"status"]);
    CHECK([all[7][1] containsString:@"{\"status\":-20011}"]);
}

static int32_t check(NSString *place) {
    NSData *at = [place dataUsingEncoding:NSUTF8StringEncoding];
    return daw_plugin_check(at.bytes, at.length);
}

static void test_limits(void) {
    // One that tries to start a process cannot.
    NSArray *all = try_all(@[bundle(@"Spawns")]);
    CHECK([all[0][0] intValue] == DAW_CHECK_DONE && [all[0][1] containsString:@"{\"status\":0}"]);
    // Nor does whatever is marked as a checker.
    setenv("CRIMSOUND_CHECKING", "1", 1);
    CHECK(check(bundle(@"Fine")) == -1);
    unsetenv("CRIMSOUND_CHECKING");
    // Four at once, and MOST_CHECKS, which is 13 here, in all: nine came before.
    for (int i = 0; i < 4; i++) CHECK(check(bundle(@"Fine")) > 0);
    CHECK(check(bundle(@"Fine")) == -1);
    plugin_checks_stop();
    CHECK(check(bundle(@"Fine")) == -1);
}

static void know(NSString *id, NSString *path, int32_t status) {
    NSData *a = [id dataUsingEncoding:NSUTF8StringEncoding], *b = [path dataUsingEncoding:NSUTF8StringEncoding];
    daw_plugin_know(a.bytes, a.length, b.bytes, b.length, status);
}

static int32_t put(NSString *id, uint32_t slot) {
    NSData *a = [id dataUsingEncoding:NSUTF8StringEncoding];
    return daw_plugin_insert(0, slot, a.bytes, a.length, NULL, 0);
}

static void render(void) {
    Clock c = {.rolling = true};
    static float l[CHUNK], r[CHUNK];
    for (uint32_t s = 0; s < DAW_INSERTS; s++) plugins_run(0, s, &c, 0, NULL, l, r, CHUNK);
}

#define ID(n) [@"vst3:" stringByPaddingToLength:37 withString:@#n startingAtIndex:0]

// What a process of its own does before it is asked for its note.
enum { PLAYS, LOADS, RENDERS, IS_KILLED, CRASHES_ALONE };

static int do_and_note(int what) {
    NSData *at = [[folder stringByAppendingPathComponent:@"notes"] dataUsingEncoding:NSUTF8StringEncoding];
    if (daw_plugin_note(at.bytes, at.length) != 0) return 3;
    know(ID(10), bundle(@"Fine"), 0);
    know(ID(11), bundle(@"CrashesLoading"), 0);
    know(ID(13), bundle(@"CrashesPlaying"), 0);
    know(ID(14), bundle(@"Hangs"), 0);
    if (what == LOADS) put(ID(11), 0);
    if (what == IS_KILLED) {
        alarm(1);
        put(ID(14), 0);
    }
    if (put(ID(10), 0) != 0) return 3;
    if (what == RENDERS) put(ID(13), 1);
    render();
    if (what == CRASHES_ALONE) raise(SIGSEGV);
    plugins_free();
    return 0;
}

static NSString *note_after(int what) {
    NSString *notes = [folder stringByAppendingPathComponent:@"notes"];
    [NSFileManager.defaultManager removeItemAtPath:notes error:NULL];
    [NSFileManager.defaultManager createDirectoryAtPath:notes withIntermediateDirectories:YES attributes:nil error:NULL];
    NSTask *task = [NSTask new];
    task.executableURL = NSBundle.mainBundle.executableURL;
    task.arguments = @[folder, @"--note", @(what).stringValue];
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    CHECK([task launchAndReturnError:NULL]);
    [task waitUntilExit];
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:notes error:NULL];
    if (task.terminationReason != (what == PLAYS ? NSTaskTerminationReasonExit : NSTaskTerminationReasonUncaughtSignal) || task.terminationStatus > (what == PLAYS ? 0 : 99))
        fprintf(stderr, "note %d ended with %d\n", what, task.terminationStatus);
    CHECK(files.count == (what != PLAYS) && (task.terminationReason == NSTaskTerminationReasonUncaughtSignal) == (what != PLAYS) && (what != PLAYS || task.terminationStatus == 0));
    return files.count ? [NSString stringWithContentsOfFile:[notes stringByAppendingPathComponent:files[0]] encoding:NSUTF8StringEncoding error:NULL] : nil;
}

static void test_notes(void) {
    CHECK(note_after(PLAYS) == nil);
    CHECK([note_after(LOADS) isEqualToString:[@"running " stringByAppendingString:ID(11)]]);
    CHECK([note_after(RENDERS) isEqualToString:[@"running " stringByAppendingString:ID(13)]]);
    // Someone lost patience and forced it to quit.
    CHECK([note_after(IS_KILLED) isEqualToString:[@"loading " stringByAppendingString:ID(14)]]);
    // A crash that no plugin had a part in blames none.
    CHECK([note_after(CRASHES_ALONE) isEqualToString:@""]);
}

static void test_know(void) {
    know(ID(10), bundle(@"Fine"), DAW_ERR_PLUGIN_OFF);
    CHECK(put(ID(10), 0) == DAW_ERR_PLUGIN_OFF && daw_plugin_status(0, 0) == DAW_ERR_PLUGIN_OFF);
    know(ID(10), bundle(@"Fine"), DAW_ERR_UNCHECKED);
    CHECK(put(ID(10), 0) == DAW_ERR_UNCHECKED);
    CHECK(put(ID(99), 0) == DAW_ERR_NO_PLUGIN);
    know(ID(10), bundle(@"Fine"), 0);
    CHECK(put(ID(10), 0) == 0 && daw_plugin_status(0, 0) == 0);
    render();
    plugins_free();
}

static NSString *read_text(int64_t (*ask)(uint32_t, uint32_t, uint8_t *, size_t), uint32_t slot) {
    uint8_t text[4096];
    int64_t n = ask(0, slot, text, sizeof text);
    CHECK(n >= 0 && n <= (int64_t)sizeof text);
    return [[NSString alloc] initWithBytes:text length:(NSUInteger)n encoding:NSUTF8StringEncoding];
}

static void test_slots(void) {
    know(ID(10), bundle(@"Fine"), 0);
    for (uint32_t s = 0; s < DAW_INSERTS; s++) CHECK(put(ID(10), s) == 0 && daw_plugin_status(0, s) == 0);
    CHECK(put(ID(10), DAW_INSTRUMENT_SLOT) == DAW_ERR_NO_PLUGIN); // it is an effect
    CHECK(put(ID(10), DAW_INSERTS + 1) == DAW_ERR_LIMIT);
    render();
    plugins_free();
}

static void test_presets(void) {
    know(ID(10), bundle(@"Fine"), 0);
    CHECK(put(ID(10), 9) == 0);
    CHECK([read_text(daw_plugin_presets, 9) isEqualToString:@"Soft\nPreset 2\nTwo lines"] && [read_text(daw_plugin_presets, 8) isEqualToString:@""]);
    NSString *before = read_text(daw_plugin_state, 9);
    CHECK(daw_plugin_settled(0, 9, 1) == 0);
    CHECK(daw_plugin_load_preset(0, 9, 3) == DAW_ERR_LIMIT && daw_plugin_load_preset(0, 8, 0) == DAW_ERR_NO_PLUGIN && daw_plugin_settled(0, 9, 1) == 0);
    CHECK(daw_plugin_load_preset(0, 9, 2) == 0);
    render();
    CHECK(daw_plugin_settled(0, 9, 1) == 2 && daw_plugin_changed(0, 9));
    CHECK(![read_text(daw_plugin_state, 9) isEqualToString:before] && !daw_plugin_changed(0, 9));
    NSData *text = [before dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(daw_plugin_restore(0, 9, text.bytes, text.length) == 0 && [read_text(daw_plugin_state, 9) isEqualToString:before]);
    plugins_free();
}

int main(int argc, char **argv) {
    @autoreleasepool {
        folder = @(argv[1]);
        if (argc == 4 && !strcmp(argv[2], "--note")) return do_and_note(atoi(argv[3]));
        if (argc == 3 && !strcmp(argv[2], "installed")) {
            loud = true;
            NSMutableArray<NSString *> *places = [NSMutableArray array];
            uint32_t n = daw_plugin_scan();
            for (uint32_t i = 0; i < n; i++) {
                uint8_t text[1024];
                int64_t len = daw_plugin_text(i, DAW_PLUGIN_PLACE, text, sizeof text);
                [places addObject:[[NSString alloc] initWithBytes:text length:(NSUInteger)len encoding:NSUTF8StringEncoding]];
            }
            uint64_t from = plugin_now_ms();
            NSArray *all = try_all(places);
            for (NSUInteger i = 0; i < all.count; i++) printf("%s %s", [all[i][0] stringValue].UTF8String, [all[i][1] length] ? [all[i][1] UTF8String] : [places[i] stringByAppendingString:@"\n"].UTF8String);
            printf("%lu places in %llu ms\n", (unsigned long)all.count, plugin_now_ms() - from);
            return 0;
        }
        test_checks();
        test_limits();
        test_notes();
        test_know();
        test_slots();
        test_presets();
        return 0;
    }
}
