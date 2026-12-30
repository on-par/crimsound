// Somebody else's MIDI clock: what the bytes of a port that is switched to Sync say of the tempo, of where their song is, and
// of whether it plays. Starting and stopping go straight to the engine. The tempo is for the UI thread, which bends that of the
// song after it: see src/clock.
//
// The clock is a line through the times of its last ticks, 24 to a quarter note. One tick may come a few milliseconds early
// or late, but the line hardly moves for it. It is as long as four beats, and shorter as soon as the latest ticks leave it,
// which is a change of tempo.
#include "mac.h"
#include <math.h>
#include <os/lock.h>
#include <string.h>

#define PER_BEAT 24
#define LONGEST 96  // ticks of the line
#define SHORTEST 12 // and before it counts
#define LATEST 8    // that are asked whether the tempo has changed
#define STRAYS 6    // in a row that are far from the line, and there is a new one
#define FASTEST (60.0 / (400 * PER_BEAT)) // seconds from tick to tick
#define SLOWEST (60.0 / (20 * PER_BEAT))
#define SILENCE 0.5 // seconds without a tick, or more at a slow tempo, and the clock is gone
#define NOBODY DAW_MIDI_DEVICES

typedef struct {
    double n, t; // which tick, and when, in seconds
} Tick;

typedef struct {
    Tick ticks[LONGEST], strays[STRAYS];
    uint32_t count, stray_count, astray; // strays that are kept, and in a row
    double step, middle_n, middle_t; // the line, through its middle
    double noise;                    // how far a tick is from it, usually
} Course;

// The CoreMIDI thread and the UI thread, never the audio thread.
static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
static uint64_t listened; // the places that may be followed, a bit each
static float delays[DAW_MIDI_DEVICES]; // in seconds
static uint32_t mode; // DAW_FOLLOW_*
static uint32_t master = NOBODY;
static uint64_t origin; // host time that seconds count from
static Course line;
static double last_n, last_t; // the latest tick
static bool ticks, rolling, starting;
static double zero;  // the tick at which the song was at `from`
static double from;  // in quarter notes, or below 0 for where the song stood
static int32_t place = -1; // that a Song Position Pointer has said, in sixteenths
static uint32_t starts, losses;
static uint64_t pretended; // the present, in tests
static struct { uint32_t need, have; uint8_t data[2]; } pointer[DAW_MIDI_DEVICES]; // a Song Position Pointer that is coming

static double line_at(double n) { return line.middle_t + (n - line.middle_n) * line.step; }

static bool known(void) { return line.count >= SHORTEST; }

// The least squares through `count` ticks.
static void fit(const Tick *all, uint32_t count, double *step, double *middle_n, double *middle_t) {
    double n = 0, t = 0, nn = 0, nt = 0;
    for (uint32_t i = 0; i < count; i++) n += all[i].n, t += all[i].t;
    n /= count, t /= count;
    for (uint32_t i = 0; i < count; i++) nn += (all[i].n - n) * (all[i].n - n), nt += (all[i].n - n) * (all[i].t - t);
    *step = nn > 0 ? nt / nn : 0;
    *middle_n = n, *middle_t = t;
}

static void keep_latest(uint32_t count) {
    if (line.count <= count) return;
    memmove(line.ticks, line.ticks + line.count - count, count * sizeof *line.ticks);
    line.count = count;
}

// Draws the line anew. While the latest ticks lie to one side of the line through those before them, it loses its older half.
static void draw(void) {
    while (line.count > 2 * SHORTEST) {
        uint32_t before = line.count - LATEST;
        double step, n, t, square = 0, off = 0;
        fit(line.ticks, before, &step, &n, &t);
        for (uint32_t i = 0; i < line.count; i++) {
            double e = line.ticks[i].t - t - (line.ticks[i].n - n) * step;
            if (i < before) square += e * e;
            else off += e / LATEST;
        }
        // Each side is only known as well as its ticks are regular, and a line reaches beyond its end less surely.
        double noise = sqrt(square / before), sure = noise * sqrt(1.0 / LATEST + 4.0 / before + 3.0 * LATEST * LATEST / ((double)before * before));
        if (fabs(off) < fmax(0.0004, 3.5 * sure)) break;
        keep_latest(line.count / 2 > SHORTEST ? line.count / 2 : SHORTEST);
    }
    if (line.count < 2) return;
    double step;
    fit(line.ticks, line.count, &step, &line.middle_n, &line.middle_t);
    line.step = fmin(fmax(step, FASTEST), SLOWEST);
}

static void add(double n, double t) {
    if (line.count == LONGEST) keep_latest(LONGEST - 1);
    line.ticks[line.count++] = (Tick){n, t};
    draw();
}

static void no_strays(void) { line.stray_count = line.astray = 0; }

// Ticks that are more than half a step from the line. A few are held up on their way, or stray. As many as STRAYS in a row
// that lie on a line of their own are the clock: at the same tempo, but whole ticks off, some were lost or came twice, and the
// song keeps its time. Otherwise the tempo has jumped.
static void stray(double n, double t) {
    if (line.stray_count == STRAYS) memmove(line.strays, line.strays + 1, --line.stray_count * sizeof *line.strays);
    line.strays[line.stray_count++] = (Tick){n, t};
    line.astray++;
    if (line.stray_count < STRAYS) return;
    double step, middle_n, middle_t, worst = 0;
    fit(line.strays, STRAYS, &step, &middle_n, &middle_t);
    for (uint32_t i = 0; i < STRAYS; i++) worst = fmax(worst, fabs(line.strays[i].t - middle_t - (line.strays[i].n - middle_n) * step));
    // Ticks that came in a bunch are no line. In the long run any will do.
    if (worst > 0.25 * fmin(step, line.step) && line.astray < PER_BEAT) return;
    double off = (middle_t - line_at(middle_n)) / line.step, whole = round(off);
    no_strays();
    if (fabs(step / line.step - 1) < 0.1 && whole != 0 && fabs(off - whole) < 0.25) {
        last_n += whole;
        for (uint32_t i = 0; i < STRAYS; i++) line.strays[i].n += whole;
    } else line.count = 0;
    for (uint32_t i = 0; i < STRAYS; i++) add(line.strays[i].n, line.strays[i].t);
}

static uint64_t host_of(double t) { return t > 0 ? origin + AudioConvertNanosToHostTime((uint64_t)(t * 1e9)) : origin; }

static double seconds_of(uint64_t host) { return host >= origin ? (double)AudioConvertHostTimeToNanos(host - origin) / 1e9 : -(double)AudioConvertHostTimeToNanos(origin - host) / 1e9; }

static double silence(void) { return fmax(SILENCE, 8 * line.step); }

static double delay(void) { return master < DAW_MIDI_DEVICES ? delays[master] : 0; }

static void halt(void) {
    if (rolling && mode != DAW_FOLLOW_OFF) engine_halt();
    rolling = starting = false;
}

// The clock has fallen silent. Its next tick begins a new line.
static void lose(void) {
    if (rolling) losses++;
    halt();
    ticks = false;
    line.count = 0;
    no_strays();
}

static void begin(uint32_t source, uint64_t host) {
    memset(&line, 0, sizeof line);
    line.step = 60.0 / (120 * PER_BEAT);
    master = source;
    origin = host;
    last_n = last_t = 0;
    ticks = rolling = starting = false;
    place = -1;
}

static void tick(double t) {
    if (ticks && t - last_t > silence()) lose();
    // Time does not run backwards. If it is far off, it was wrong before.
    if (ticks && t < last_t) {
        if (last_t - t > 1) {
            line.count = 0;
            no_strays();
        } else t = last_t;
    }
    double n = ++last_n;
    last_t = t;
    ticks = true;
    // Many begin their ticks anew with the song. The tempo is the same.
    if (starting && known() && fabs(t - line_at(n)) > 0.1 * line.step) {
        double by = t - line_at(n);
        for (uint32_t i = 0; i < line.count; i++) line.ticks[i].t += by;
        no_strays();
        draw();
    }
    bool places = starting || (rolling && place >= 0);
    if (known() && fabs(t - line_at(n)) > 0.5 * line.step) stray(n, t);
    else {
        no_strays();
        add(n, t);
    }
    if (!places) return;
    // The song is at its place with the first tick, not with the message before it.
    bool jumps = !starting;
    zero = last_n;
    from = place >= 0 ? place / 4.0 : -1;
    place = -1;
    starting = false;
    rolling = true;
    starts++;
    if (jumps && mode == DAW_FOLLOW_STARTS) return;
    if (mode == DAW_FOLLOW_OFF) return;
    mode = DAW_FOLLOW_ON;
    engine_cue(CUE_ROLL, from, host_of(fmax(t + delay(), 0)));
}

// Whether this port is the one to follow: the only one that ticks, or the one that has started a song while the other rests.
static bool leads(uint32_t source, uint64_t host, bool begins) {
    if (source == master) return true;
    if (master != NOBODY && ticks && seconds_of(host) - last_t < silence() && (rolling || !begins)) return false;
    lose();
    begin(source, host);
    return true;
}

static void real_time(uint32_t source, uint64_t host, uint8_t byte) {
    if (!leads(source, host, byte == 0xfa || byte == 0xfb)) return;
    switch (byte) {
        case 0xf8: tick(seconds_of(host)); break;
        case 0xfa:
            starting = true;
            place = 0;
            break;
        case 0xfb: starting = starting || !rolling; break; // a song that goes on already does so
        case 0xfc:
            halt();
            place = -1;
            app_wake_ui();
            break;
    }
}

static void pointed(uint32_t source, uint64_t host, uint32_t sixteenth) {
    if (!leads(source, host, false)) return;
    place = (int32_t)sixteenth;
    // While it rests, the playhead goes there at once.
    if (!rolling && !starting && mode != DAW_FOLLOW_OFF) engine_cue(CUE_REST, sixteenth / 4.0, 0);
    app_wake_ui();
}

void follow_bytes(uint32_t source, uint64_t host, const uint8_t *bytes, size_t len) {
    if (source >= DAW_MIDI_DEVICES) return;
    os_unfair_lock_lock(&lock);
    for (size_t i = 0; (listened >> source & 1) && i < len; i++) {
        uint8_t byte = bytes[i];
        if (byte >= 0xf8) {
            uint32_t had = starts;
            real_time(source, host, byte);
            if (starts != had) app_wake_ui();
        } else if (byte >= 0x80) {
            pointer[source].need = byte == 0xf2 ? 2 : 0;
            pointer[source].have = 0;
        } else if (pointer[source].need) {
            pointer[source].data[pointer[source].have++] = byte;
            if (pointer[source].have < pointer[source].need) continue;
            pointer[source].need = 0;
            pointed(source, host, (uint32_t)pointer[source].data[1] << 7 | pointer[source].data[0]);
        }
    }
    os_unfair_lock_unlock(&lock);
}

void follow_listen(uint64_t places, const float *seconds) {
    os_unfair_lock_lock(&lock);
    listened = places;
    memcpy(delays, seconds, sizeof delays);
    if (master != NOBODY && !(places >> master & 1)) {
        lose();
        master = NOBODY;
    }
    os_unfair_lock_unlock(&lock);
}

void daw_midi_follow(uint32_t how) {
    os_unfair_lock_lock(&lock);
    mode = how;
    os_unfair_lock_unlock(&lock);
}

uint32_t daw_midi_follow_rest(double beat) {
    os_unfair_lock_lock(&lock);
    bool rests = !rolling && mode != DAW_FOLLOW_OFF;
    if (rests) engine_cue(CUE_REST, place >= 0 ? place / 4.0 : beat, 0);
    os_unfair_lock_unlock(&lock);
    return rests;
}

void daw_midi_follow_join(double beat, uint64_t host) {
    os_unfair_lock_lock(&lock);
    if (rolling && mode != DAW_FOLLOW_OFF) {
        mode = DAW_FOLLOW_ON;
        engine_cue(CUE_JOIN, beat, host);
    }
    os_unfair_lock_unlock(&lock);
}

void daw_midi_follow_state(uint64_t host, uint64_t now, DawFollow *out) {
    if (!now) now = pretended ? pretended : AudioGetCurrentHostTime();
    if (!host) host = now;
    os_unfair_lock_lock(&lock);
    if (ticks && seconds_of(now) - last_t > silence()) lose();
    double at = seconds_of(host) - delay();
    *out = (DawFollow){
        .beat = rolling ? (line.middle_n + (at - line.middle_t) / line.step - zero) / PER_BEAT : 0,
        .from = from,
        .bpm = 60.0 / (line.step * PER_BEAT),
        .host = host,
        .place = master,
        .ticks = ticks,
        .known = ticks && known(),
        .rolling = rolling,
        .starts = starts,
        .losses = losses,
    };
    os_unfair_lock_unlock(&lock);
}

uint64_t daw_midi_follow_test(double seconds) {
    pretended = seconds > 0 ? AudioConvertNanosToHostTime((uint64_t)(seconds * 1e9)) : 0;
    return pretended;
}
