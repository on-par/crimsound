// Reads sound at places between its samples, for devices that run at another rate than ours or by a
// clock of their own: a Kaiser-windowed sinc, tabulated at 512 places between two samples.
#include "input.h"
#include <stdlib.h>

#define PHASES 512
#define BETA 9.0 // about 90 dB down in the stop band

static double bessel(double x) {
    double sum = 1, term = 1;
    for (int k = 1; k < 40; k++) {
        term *= x / 2 / k;
        sum += term * term;
    }
    return sum;
}

Kernel *kernel_new(double rate) {
    // Coming from a higher rate it has to remove what ours cannot hold, which takes more samples.
    uint32_t taps = 64 * (uint32_t)ceil(fmax(1, rate / DAW_SAMPLE_RATE));
    if (taps > MOST_TAPS) taps = MOST_TAPS;
    Kernel *k = alloc_touched(sizeof *k + (PHASES + 1) * taps * sizeof(float));
    if (!k) return NULL;
    k->taps = taps;
    double cut = 0.95 * fmin(1, DAW_SAMPLE_RATE / rate), half = taps / 2;
    for (uint32_t p = 0; p <= PHASES; p++) {
        float *row = k->table + p * taps;
        double sum = 0, value[MOST_TAPS];
        for (uint32_t t = 0; t < taps; t++) {
            double x = (double)t + 1 - half - (double)p / PHASES, y = M_PI * cut * x, w = 1 - x * x / (half * half);
            value[t] = w <= 0 ? 0 : (y == 0 ? 1 : sin(y) / y) * bessel(BETA * sqrt(w));
            sum += value[t];
        }
        for (uint32_t t = 0; t < taps; t++) row[t] = (float)(value[t] / sum);
    }
    return k;
}

void kernel_weights(const Kernel *k, double frac, float *out) {
    double at = frac * PHASES;
    uint32_t p = at >= PHASES ? PHASES - 1 : (uint32_t)at;
    float t = (float)(at - p);
    const float *a = k->table + p * k->taps, *b = a + k->taps;
    for (uint32_t i = 0; i < k->taps; i++) out[i] = a[i] + (b[i] - a[i]) * t;
}
