// The microphone, or whatever input the route has, for a take: microphone.m. It is part of the audio unit that player.m
// plays through, so one clock drives both. Main thread, but for what the unit itself calls.
#pragma once
#include "../../../packages/engine/ffi/internal.h"

int32_t mic_permission(void);           // 0, or DAW_ERR_MIC_PENDING while the system asks, or DAW_ERR_MIC_DENIED
OSStatus mic_attach(AudioUnit unit);    // before the unit is initialized. Its input is on then
void mic_time(double latency);          // seconds from the sound to the time stamps
void mic_detach(void);                  // once the unit is gone. A take that is on ends with what it has
