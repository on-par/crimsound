// The input, shared between the files that open it (input.m), record it (record.c) and let it be heard
// (monitor.c).
#pragma once
#include "internal.h"
#include <CoreAudio/CoreAudio.h>
#include <math.h>

#define INPUT_CHANNELS 64
#define INPUT_BLOCKS 4096u // a power of two

// resample.c: sound between the samples, with a windowed sinc.
typedef struct {
    uint32_t taps;
    float table[];
} Kernel;
#define MOST_TAPS 512
Kernel *kernel_new(double rate); // of what is read; it is heard at DAW_SAMPLE_RATE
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
    AudioDeviceID device;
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

// input.m
Input *input_now(void); // what is open, or NULL. It stays while a take is open.
AudioDeviceID input_device_chosen(void); // or kAudioObjectUnknown
uint32_t input_channels_there(void); // of the chosen device, whether it is open or not

// What a track listens to.
typedef enum { MONITOR_OFF, MONITOR_AUTO, MONITOR_ON } Monitor;
typedef struct {
    uint32_t channel; // the first
    bool stereo, armed;
    Monitor monitor;
} TrackInput;
TrackInput input_of(uint32_t track); // any thread

// record.c
bool record_open(void);       // there is a take that holds the input
void record_fail(int32_t status); // it cannot go on, so the UI ends it (see record_status)
