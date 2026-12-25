// Lets the input be heard through its tracks, on the audio thread.
//
// It is read from the input's ring as close behind the callback as it can be without running dry. How
// close that is shows by itself: over every second the least that was left is measured, and the speed of
// reading is changed by a hair until that is SPARE. The same makes up for the drift between two devices.
#include "input.h"

#define SPARE 48.0         // frames of input left at the tightest moment
#define MOST_BEND 0.003    // of the speed, a twentieth of a semitone
#define SETTLING 4.0       // seconds in which the rest of a difference falls to a third
#define FADE 256

static const Input *source;
static bool running, starved;
static double at, bend, least;
static uint64_t restart_at;  // a head to wait for after running dry
static uint32_t since;
static float gains[DAW_MAX_TRACKS];
static float heard[INPUT_CHANNELS][CHUNK];
static uint64_t ready;       // a bit per channel in `heard`
static bool idle = true;

static bool wants(uint32_t track, const Clock *c) {
    TrackInput t = input_of(track);
    return t.monitor == MONITOR_ON || (t.monitor == MONITOR_AUTO && t.armed && (!c->rolling || engine_take_open()));
}

static void begin(const Input *in, uint64_t head, uint32_t n) {
    uint32_t block = engine_block() > n ? engine_block() : n;
    double behind = block * in->rate / DAW_SAMPLE_RATE + in->kernel->taps / 2 + in->block + SPARE;
    if ((double)head < behind + in->kernel->taps) return;
    at = (double)head - behind;
    bend = 0;
    least = 1e9;
    since = 0;
    running = true;
    starved = false;
    for (int t = 0; t < DAW_MAX_TRACKS; t++) gains[t] = 0;
}

void monitor_begin(const Clock *c, uint32_t n) {
    const Input *in = input_now();
    ready = 0;
    uint64_t need = 0;
    idle = true;
    if (in != source) {
        source = in;
        running = starved = false;
        restart_at = 0;
    }
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        if (!wants(t, c) && gains[t] == 0) continue;
        TrackInput k = input_of(t);
        idle = false;
        need |= 1ull << k.channel | 1ull << (k.channel + k.stereo) % INPUT_CHANNELS;
    }
    if (idle || !in) {
        running = false;
        return;
    }
    uint64_t head = atomic_load_explicit(&in->head, memory_order_acquire);
    if (!running && head >= restart_at) begin(in, head, n);
    if (!running) return;
    const Kernel *k = in->kernel;
    double step = in->rate / DAW_SAMPLE_RATE * (1 + bend);
    double left = (double)head - (at + (n - 1) * step + k->taps / 2 + 1);
    if (left < 0 || at < k->taps || (double)head - at > in->size / 2) {
        if (!starved) daw_note(NOTE_RENDER, "warn", "monitor.read", (int32_t)left, "the input came too late: a gap in what is monitored");
        starved = true;
        running = false;
        restart_at = head + in->block; // until the device is back
        return;
    }
    if (left < least) least = left;
    for (uint32_t i = 0; i < n; i++) {
        double place = at + i * step, whole = floor(place);
        float weight[MOST_TAPS];
        kernel_weights(k, place - whole, weight);
        uint64_t from = (uint64_t)whole + 1 - k->taps / 2;
        for (uint64_t rest = need; rest; rest &= rest - 1) {
            uint32_t ch = (uint32_t)__builtin_ctzll(rest);
            float sum = 0;
            for (uint32_t t = 0; ch < in->channels && t < k->taps; t++) sum += weight[t] * in->ring[((from + t) & (in->size - 1)) * in->channels + ch];
            heard[ch][i] = sum;
        }
    }
    at += n * step;
    ready = need;
    if ((since += n) < DAW_SAMPLE_RATE) return;
    bend = fmax(-MOST_BEND, fmin(MOST_BEND, (least - SPARE) / (in->rate * SETTLING)));
    since = 0;
    least = 1e9;
}

void monitor_mix(uint32_t track, const Clock *c, float *l, float *r, uint32_t n) {
    if (idle) return;
    float to = wants(track, c), g = gains[track];
    if (to == 0 && g == 0) return;
    TrackInput t = input_of(track);
    uint32_t left = t.channel, right = (t.channel + t.stereo) % INPUT_CHANNELS;
    if (!(ready >> left & 1) || !(ready >> right & 1)) { // the input is not running, or was changed just now
        gains[track] = 0;
        return;
    }
    float by = to > g ? 1.0f / FADE : -1.0f / FADE;
    for (uint32_t i = 0; i < n; i++) {
        g = fmaxf(0, fminf(1, g + by));
        l[i] += heard[left][i] * g;
        r[i] += heard[right][i] * g;
    }
    gains[track] = g;
}
