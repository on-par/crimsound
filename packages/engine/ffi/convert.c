// Turns a finished mix into another sample rate: a Kaiser-windowed sinc, tabulated at just the places between two
// samples that the two rates meet at, so that equal audio gives equal bytes and no length drifts.
#include "convert.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define HALF 128  // samples to either side, at the lower of the two rates
#define BETA 12.0 // about 118 dB down in the stop band
#define PASS 0.955 // of the lower rate's half, 21 kHz of 22.05: what lies above fades out before it could fold back

struct Convert {
    uint32_t up, down, taps; // so many frames out for so many in; taps to a row
    uint64_t in, out;        // frames so far
    uint64_t length;         // how many come out in all, once that is known
    float *held;             // the last `taps` frames, twice over, so that a row reads them in one piece
    float table[];           // `up` rows
};

static uint32_t common(uint32_t a, uint32_t b) { return b ? common(b, a % b) : a; }

static double bessel(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 60; k++) {
        term *= x / 2 / k;
        sum += term * term;
    }
    return sum;
}

Convert *convert_new(uint32_t from, uint32_t to) {
    uint32_t c = common(from, to), up = to / c, down = from / c;
    double slow = fmin(1, (double)to / from);
    uint32_t half = (uint32_t)ceil(HALF / slow), taps = 2 * half;
    Convert *k = calloc(1, sizeof *k + (size_t)up * taps * sizeof(float));
    if (!k) return NULL;
    k->up = up, k->down = down, k->taps = taps;
    if (!(k->held = calloc(4 * (size_t)taps, sizeof(float)))) {
        free(k);
        return NULL;
    }
    double cut = PASS * slow;
    for (uint32_t p = 0; p < up; p++) {
        float *row = k->table + (size_t)p * taps;
        double sum = 0;
        for (int pass = 0; pass < 2; pass++) // the first to know the sum
            for (uint32_t t = 0; t < taps; t++) {
                double x = (double)t + 1 - half - (double)p / up, y = M_PI * cut * x, w = 1 - x * x / ((double)half * half);
                double value = w <= 0 ? 0 : (y == 0 ? 1 : sin(y) / y) * bessel(BETA * sqrt(w));
                if (pass == 0) sum += value;
                else row[t] = (float)(value / sum);
            }
    }
    return k;
}

void convert_free(Convert *k) {
    if (!k) return;
    free(k->held);
    free(k);
}

uint32_t convert_most(const Convert *k, uint32_t frames) { return (uint32_t)(((uint64_t)frames * k->up + k->down - 1) / k->down) + 1; }

// The frame out at `n` lies at n * down / up of those in, and needs `half` more to its right.
uint32_t convert_run(Convert *k, const float *stereo, uint32_t frames, float *out) {
    uint32_t made = 0, half = k->taps / 2;
    for (uint32_t i = 0; i < frames; i++) {
        uint32_t at = (uint32_t)(k->in % k->taps);
        for (uint32_t c = 0; c < 2; c++) k->held[2 * at + c] = k->held[2 * (at + k->taps) + c] = stereo[2 * i + c];
        k->in++;
        for (;; k->out++) {
            uint64_t place = k->out * k->down, whole = place / k->up;
            if (whole + half >= k->in) break;
            const float *row = k->table + (place % k->up) * k->taps, *x = k->held + 2 * ((at + 1) % k->taps);
            double left = 0, right = 0;
            for (uint32_t t = 0; t < k->taps; t++) left += (double)row[t] * x[2 * t], right += (double)row[t] * x[2 * t + 1];
            out[2 * made] = (float)left, out[2 * made + 1] = (float)right;
            made++;
        }
    }
    return made;
}

uint32_t convert_end(Convert *k, uint32_t frames, float *out) {
    static const float silence[2];
    if (!k->length) k->length = (k->in * k->up + k->down - 1) / k->down;
    uint32_t made = 0;
    for (uint32_t i = 0; i < frames && k->out < k->length; i++) {
        uint32_t n = convert_run(k, silence, 1, out + 2 * made);
        made += k->out <= k->length ? n : n - (uint32_t)(k->out - k->length);
    }
    return made;
}
