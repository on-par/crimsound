// crimsound-plugin-check PLACE: tries the plugin at a place, an Audio Unit's id or a VST3 bundle's path, for the app, which
// starts it (../ffi/plugin_check.m). It makes one of each kind in it, has them play for a moment and lets them go. What it
// finds it writes on lines of JSON. A program of its own with nothing of the app in it: it can open no project and no
// settings, has no window, and can start no process.
#include "plugins.h"
#include "vst3_host.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

#ifndef CHECK_SECONDS
#define CHECK_SECONDS 30 // as in plugin_check.m
#endif
#define TRY_SECONDS 8    // after which no more kinds of a bundle are tried
#define BLOCKS 24
#define CRASHED_EXIT 99

// In place of the engine: a song at 120 BPM in 4/4, without automation.
void daw_log(const char *level, const char *op, int32_t status, const char *detail) { fprintf(stderr, "[checker] %s op=%s status=%d %s\n", level, op, status, detail); }
void daw_note(NoteThread thread, const char *level, const char *op, int32_t status, const char *detail) { (void)thread; daw_log(level, op, status, detail); }
uint64_t engine_position(void) { return 0; }
bool engine_recording(void) { return false; }
bool engine_cycle(uint64_t *from, uint64_t *to) { *from = *to = 0; return false; }
int32_t engine_rate(void) { return DAW_SAMPLE_RATE; }
double tempo_at(uint64_t pos, double *beat) { *beat = (double)pos / DAW_SAMPLE_RATE * 2; return 120; }
DawSignature signature_at(double beat) { (void)beat; return (DawSignature){0, 4, 4}; }
uint32_t pool_here(void) { return 0; }
uint32_t autos_step(const Autos *a, uint64_t pos, bool rolling, uint32_t from, uint32_t n) { (void)a, (void)pos, (void)rolling, (void)from; return n; }
float daw_auto_at(const DawPoint *points, size_t count, uint64_t at, uint32_t before) { (void)points, (void)count, (void)at, (void)before; return 0; }

static int report = 1;

static void say(NSDictionary *line) {
    NSMutableData *text = [[NSJSONSerialization dataWithJSONObject:line options:0 error:NULL] mutableCopy];
    [text appendBytes:"\n" length:1];
    const uint8_t *at = text.bytes;
    size_t left = text.length;
    while (left) {
        ssize_t n = write(report, at, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) _exit(1); // the app is gone
        at += n;
        left -= (size_t)n;
    }
}

// Ends it at once, without the system's window about a program that quit unexpectedly.
static void crashed(int signal) {
    (void)signal;
    _exit(CRASHED_EXIT);
}

// What the app would do with it: some sound or a note, its settings, and the end.
static void play(Plugin *p) {
    static float in[2][CHUNK], out[2][CHUNK];
    const float *from[2] = {in[0], in[1]};
    float *to[2] = {out[0], out[1]};
    for (uint32_t b = 0; b < BLOCKS; b++) {
        for (uint32_t i = 0; i < CHUNK; i++) in[0][i] = in[1][i] = p->instrument || b > BLOCKS / 2 ? 0 : (i / 50 % 2 ? 0.1f : -0.1f);
        if (p->instrument && b == 0) p->kind->midi(p, &(DawMidi){.status = 0x90, .a = 60, .b = 90});
        if (p->instrument && b == BLOCKS / 2) p->kind->midi(p, &(DawMidi){.status = 0x80, .a = 60});
        uint64_t pos = (uint64_t)b * CHUNK;
        PluginTime now = {.pos = pos, .rolling = true, .tempo = 120, .beat = (double)pos / DAW_SAMPLE_RATE * 2, .bar = {0, 4, 4}};
        p->kind->render(p, &now, from, to, CHUNK);
    }
    OSStatus st = noErr;
    p->kind->save(p, &st);
    p->kind->latency(p);
    p->kind->destroy(p);
}

// Makes the plugin and lets it play. Returns why it could not be made, or 0.
static OSStatus try_plugin(NSString *id, bool instrument) {
    __block OSStatus result = DAW_ERR_NO_PLUGIN;
    __block bool over = false;
    PluginCreated made = ^(Plugin *p, OSStatus st) {
        result = p ? noErr : st;
        if (p) play(p);
        over = true;
        CFRunLoopStop(CFRunLoopGetMain());
    };
    if ([id hasPrefix:@"au:"]) au_create(id.UTF8String, made);
    else vst3_create(id.UTF8String, instrument, made);
    while (!over) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    return result;
}

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    // Neither it nor the plugin starts another process, whatever goes wrong.
    if (setrlimit(RLIMIT_NPROC, &(struct rlimit){0, 0}) != 0) return 71;
    @autoreleasepool {
        // Plugins print what they like, but not into the report.
        report = fcntl(1, F_DUPFD_CLOEXEC, 3);
        dup2(2, 1);
        const int ends[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP, SIGSYS};
        for (size_t i = 0; i < sizeof ends / sizeof *ends; i++) signal(ends[i], crashed);
        alarm(CHECK_SECONDS + 5); // for when the app that asked is gone
        // Some need an app around them, which nobody should see.
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyProhibited];
        NSString *what = @(argv[1]);
        NSMutableArray<PluginEntry *> *found = [NSMutableArray array];
        bool au = [what hasPrefix:@"au:"];
        if (au) au_scan(^(PluginEntry *e) { if ([e.id isEqualToString:what]) [found addObject:e]; });
        else vst3_bring(what, ^(PluginEntry *e) { [found addObject:e]; });
        NSMutableArray *names = [NSMutableArray array];
        for (PluginEntry *e in found)
            [names addObject:@{@"id": e.id, @"name": e.name, @"maker": e.maker, @"kind": e.kind, @"plays": [e.role isEqualToString:@"effect"] ? @NO : @YES, @"processes": [e.role isEqualToString:@"instrument"] ? @NO : @YES}];
        // Said before any is tried, so that one that crashes there is known by name.
        say(@{@"plugins": names});
        OSStatus worst = found.count ? noErr : au ? DAW_ERR_NO_PLUGIN : DAW_ERR_VST3;
        uint32_t fine = 0;
        uint64_t until = plugin_now_ms() + TRY_SECONDS * 1000;
        for (PluginEntry *e in found) {
            if (fine && plugin_now_ms() > until) break;
            OSStatus st = try_plugin(e.id, ![e.role isEqualToString:@"effect"]);
            if (st == noErr) fine++;
            else worst = st;
        }
        say(@{@"status": @(fine ? 0 : worst)});
        _exit(0);
    }
}
