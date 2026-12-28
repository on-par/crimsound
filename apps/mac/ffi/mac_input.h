// The input as the Mac has it, shared between the files that open it (input.m), let it be heard (monitor.c) and
// recognize speech in it (speech.m).
#pragma once
#include "mac.h"
#include "../../../packages/engine/ffi/input.h"

// input.m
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
