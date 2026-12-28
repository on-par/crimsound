// The input, shared between record.c, which records it, and the files of the program that open it and may let it be
// heard. What such a program has to bring is at the end.
#pragma once
#include "internal.h"
#include <math.h>

#define INPUT_CHANNELS 64
#define INPUT_BLOCKS 4096u // a power of two

// resample.c: sound between the samples, with a windowed sinc.
typedef struct {
    uint32_t taps;
    float table[];
} Kernel;
#define MOST_TAPS 512
Kernel *kernel_new(double rate); // of what is read; it is heard at the engine's rate
// What the `taps` samples around a place `frac` past sample 0 count for. They begin at
// sample 1 - taps / 2. Real-time safe.
void kernel_weights(const Kernel *k, double frac, float *out);

// What the device delivered in one go.
typedef struct {
    uint64_t at;   // its first frame, counted in the ring
    uint64_t host; // when that sounded at the socket
    uint32_t frames;
    uint32_t lost; // frames missing right before it
} InputBlock;

// An open device. Its callback is the only writer. The recorder says what it still needs, and a block
// that would overwrite that is dropped. The monitor stays so close behind the callback that it never
// has to.
typedef struct {
    uint32_t device;          // whatever the program numbers its devices by
    double rate;
    uint32_t channels, block; // as many frames come at a time
    uint32_t size;            // of the ring in frames, a power of two
    _Atomic bool one_clock;   // with the output
    uint64_t late;            // host ticks from the socket to the time stamps
    Kernel *kernel;
    double next_sample;       // callback only
    uint32_t dropped;         // as well
    _Atomic uint64_t head;    // frames delivered
    _Atomic uint32_t block_head;
    _Atomic uint64_t kept;    // the oldest frame and block the recorder needs, NOTHING_KEPT without one
    _Atomic uint32_t block_kept;
    InputBlock blocks[INPUT_BLOCKS];
    float ring[]; // interleaved
} Input;
#define NOTHING_KEPT UINT64_MAX

// input.c
Input *input_new(double rate, uint32_t channels, uint32_t block, uint64_t late); // NULL without the memory
void input_free(Input *in); // once nobody writes or reads it any more
// In the device's callback: puts what came into the ring, and says how many frames. 0 if they were dropped.
uint32_t input_deliver(Input *in, const AudioBufferList *list, const AudioTimeStamp *ts);

// record.c
bool record_open(void);       // there is a take that holds the input
void record_fail(int32_t status); // it cannot go on, so the UI ends it (see record_status)

// What the program brings.
Input *input_now(void);    // what is open, or NULL. It stays while a take is open.
int32_t input_ready(void); // main thread: opens it unless it is open already. 0, or why it cannot be used.
bool input_shares_clock(const Input *in); // the output is rendered by the same clock. Any thread that may block.
