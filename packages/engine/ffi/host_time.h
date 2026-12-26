// The host's clock, which time stamps of audio and MIDI count in. macOS has these three in CoreAudio, iOS does not.
// All are real-time safe.
#pragma once
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#include <CoreAudio/HostTime.h>
#else
#include <mach/mach_time.h>
#include <stdint.h>

// The system library asks the kernel at the first call only. The engine makes that when it starts, on the main thread.
static inline struct mach_timebase_info host_ticks(void) {
    struct mach_timebase_info ticks = {1, 1};
    mach_timebase_info(&ticks);
    return ticks;
}
static inline uint64_t AudioGetCurrentHostTime(void) { return mach_absolute_time(); }
static inline uint64_t AudioConvertHostTimeToNanos(uint64_t host) {
    struct mach_timebase_info t = host_ticks();
    return (uint64_t)((__uint128_t)host * t.numer / t.denom);
}
static inline uint64_t AudioConvertNanosToHostTime(uint64_t ns) {
    struct mach_timebase_info t = host_ticks();
    return (uint64_t)((__uint128_t)ns * t.denom / t.numer);
}
#endif
