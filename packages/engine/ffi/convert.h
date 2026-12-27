// A finished mix at another sample rate, for sink.c.
#pragma once
#include <stdint.h>

typedef struct Convert Convert;

Convert *convert_new(uint32_t from, uint32_t to); // NULL without memory
void convert_free(Convert *k);
// How many frames may come of so many.
uint32_t convert_most(const Convert *k, uint32_t frames);
// Takes stereo frames and gives those that are ready.
uint32_t convert_run(Convert *k, const float *stereo, uint32_t frames, float *out);
// After the last: gives what is still held, up to `convert_most` of so many at a time, and 0 once all is out. What
// came out is then as long as what went in, to within a frame.
uint32_t convert_end(Convert *k, uint32_t frames, float *out);
