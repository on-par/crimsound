// Lets the input be heard through its tracks, on the audio thread.
//
// It is read from the input's ring a fixed time behind the moment it is heard at. That time is as short
// as can be: it is found by watching, for a moment after the input opens, how much has come in whenever
// a block is due. After that the time stamps of both devices steer it. How full the ring is could not:
// it depends on where the blocks of the two happen to lie, which wanders when their clocks differ.
#include "mac_input.h"

#define SPARE 48.0         // at any rate: frames of input to be left at the tightest moment, twice as many after each gap
#define MOST_SPARE 1536.0
#define WATCH 0.2          // seconds
#define MOST_BEND 0.003    // of the speed, a twentieth of a semitone
#define JUMP 0.01          // seconds the output may be off before the time is found anew
#define STALLED 0.1        // seconds without input after which its time stamps say nothing
#define FADE (float)frames_at(256)

static const Input *source;
static bool running;
static double at, behind;    // the place to be read next, and how far it is to stay behind
static double apart, learned, bend; // seconds off, and what is done about it: see `follow` in record.c
static double most, least, spare;
static uint32_t watched;
static float gains[DAW_MAX_TRACKS];
static float heard[INPUT_CHANNELS][CHUNK];
static uint64_t ready;       // a bit per channel in `heard`
static bool idle = true;

static double seconds(uint64_t from, uint64_t to) {
    return to >= from ? (double)AudioConvertHostTimeToNanos(to - from) / 1e9 : -(double)AudioConvertHostTimeToNanos(from - to) / 1e9;
}

static void watch_again(void) {
    running = false;
    watched = 0;
    most = -1e12;
    least = 1e12;
}

void monitor_forget(void) {
    source = NULL;
    watch_again();
}

void monitor_begin_block(uint32_t frames, uint64_t host) {
    const Input *in = input_now();
    if (in != source) {
        source = in;
        learned = 0;
        spare = SPARE;
        watch_again();
    }
    uint32_t block = in ? atomic_load_explicit(&in->block_head, memory_order_acquire) : 0;
    if (block == 0 || frames == 0) return;
    const InputBlock *b = &in->blocks[(block - 1) & (INPUT_BLOCKS - 1)];
    double step = in->rate / engine_rate(), now = (double)b->at + seconds(b->host, host) * in->rate;
    if (running) {
        double off = (now - behind - at) / in->rate, since = (double)frames / engine_rate();
        if (fabs(off) < JUMP) {
            apart += (off - apart) * fmin(1, since / 0.5);
            learned = fmax(-MOST_BEND, fmin(MOST_BEND, learned + apart * since / 8));
            bend = fmax(-MOST_BEND, fmin(MOST_BEND, apart + learned));
            return;
        }
        watch_again();
    }
    if (seconds(b->host, AudioGetCurrentHostTime()) > STALLED + 2 * in->block / in->rate) {
        watch_again();
        return;
    }
    // How far behind it has to be for all of this block to have come in.
    double need = now + frames * step + in->kernel->taps / 2 + 1 - (double)(b->at + b->frames);
    most = fmax(most, need);
    least = fmin(least, need);
    if ((watched += frames) < (uint32_t)(WATCH * engine_rate())) return;
    // With one clock the blocks stay where they lie. Otherwise the worst will come sooner or later.
    behind = (atomic_load(&in->one_clock) ? most : fmax(most, least + in->block)) + spare;
    at = now - behind;
    running = at > in->kernel->taps;
    apart = 0;
    bend = learned;
}

static bool wants(uint32_t track, const Clock *c) {
    TrackInput t = input_of(track);
    return t.monitor == MONITOR_ON || (t.monitor == MONITOR_AUTO && t.armed && (!c->rolling || engine_take_open()));
}

void monitor_begin(const Clock *c, uint32_t n) {
    const Input *in = source;
    ready = 0;
    uint64_t need = 0;
    idle = true;
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        if (!wants(t, c) && gains[t] == 0) continue;
        TrackInput k = input_of(t);
        idle = false;
        need |= 1ull << k.channel | 1ull << (k.channel + k.stereo) % INPUT_CHANNELS;
    }
    if (!running) return;
    uint64_t head = atomic_load_explicit(&in->head, memory_order_acquire);
    const Kernel *k = in->kernel;
    double step = in->rate / engine_rate() * (1 + bend);
    double left = (double)head - (at + (n - 1) * step + k->taps / 2 + 1);
    if (left < 0 || (double)head - at > in->size / 2) {
        if (!idle) daw_note(NOTE_RENDER, "warn", "monitor.read", (int32_t)left, "the input came too late: a gap in what is monitored");
        if (!idle) spare = fmin(MOST_SPARE, spare * 2);
        watch_again();
        return;
    }
    for (uint32_t i = 0; need && i < n; i++) {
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
    float by = to == g ? 0 : to > g ? 1.0f / FADE : -1.0f / FADE;
    for (uint32_t i = 0; i < n; i++) {
        g = fmaxf(0, fminf(1, g + by));
        l[i] += heard[left][i] * g;
        r[i] += heard[right][i] * g;
    }
    gains[track] = g;
}
