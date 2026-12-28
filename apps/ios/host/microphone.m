// Brings the input of player.m's audio unit to the recorder of packages/engine, through the ring of its input.c.
//
// Its memory outlives the unit while a take is open: the recorder still reads what came in last.
#import "microphone.h"
#include "../../../packages/engine/ffi/input.h"
#include "../../../packages/engine/ffi/host_time.h"
#include "player.h"
#import <AVFAudio/AVFAudio.h>
#include <string.h>

#define MOST_FRAMES 4096 // as in player.m

static Input *mic;            // main thread, and the unit's while it is attached
static AudioUnit source;
static bool attached;
static float block[MOST_FRAMES];
static _Atomic float peak;

int32_t mic_permission(void) {
    switch (AVAudioApplication.sharedInstance.recordPermission) {
    case AVAudioApplicationRecordPermissionGranted: return 0;
    case AVAudioApplicationRecordPermissionDenied: return DAW_ERR_MIC_DENIED;
    default:
        [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL yes) { daw_log("info", "input.permission", yes ? 0 : DAW_ERR_MIC_DENIED, ""); }];
        return DAW_ERR_MIC_PENDING;
    }
}

static OSStatus on_input(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)io;
    if (frames > MOST_FRAMES) return noErr;
    AudioBufferList list = {1, {{1, frames * sizeof *block, block}}};
    OSStatus st = AudioUnitRender(source, flags, ts, bus, frames, &list);
    if (st != noErr) {
        daw_note(NOTE_INPUT, "warn", "input.render", st, "the unit gave no input");
        return st;
    }
    float most = atomic_load_explicit(&peak, memory_order_relaxed);
    for (UInt32 i = 0; i < frames; i++) most = fmaxf(most, fabsf(block[i]));
    atomic_store_explicit(&peak, most, memory_order_relaxed);
    input_deliver(ctx, &list, ts);
    return noErr;
}

static void let_go(void) {
    if (!mic || attached || record_open()) return;
    input_free(mic);
    mic = NULL;
}

OSStatus mic_attach(AudioUnit unit) {
    let_go();
    if (mic) return DAW_ERR_BUSY;
    // RemoteIO converts from the route's own rate, as it does for the output.
    mic = input_new(DAW_SAMPLE_RATE, 1, MOST_FRAMES, 0);
    if (!mic) return DAW_ERR_NO_MEMORY;
    AudioStreamBasicDescription fmt = {DAW_SAMPLE_RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked, 4, 1, 4, 1, 32, 0};
    AURenderCallbackStruct cb = {on_input, mic};
    UInt32 on = 1;
    source = unit;
    atomic_store(&peak, 0);
    OSStatus st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, sizeof on);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &cb, sizeof cb);
    attached = st == noErr;
    let_go();
    return st;
}

// Before the unit starts.
void mic_time(double latency) { mic->late = AudioConvertNanosToHostTime((uint64_t)(fmax(latency, 0) * 1e9)); }

void mic_detach(void) {
    if (!attached) return;
    attached = false;
    if (record_open()) record_fail(DAW_ERR_INPUT_LOST);
    let_go();
}

float crimsound_player_mic_peak(void) { return atomic_exchange(&peak, 0); }

// What packages/engine asks for.
Input *input_now(void) { return mic; }
int32_t input_ready(void) { return attached ? 0 : DAW_ERR_NO_INPUT; }
bool input_shares_clock(const Input *in) { (void)in; return true; }
void input_start(void) {}
void input_stop(void) { let_go(); }
void input_poll(void) { let_go(); }
bool input_is_open(void) { return attached; }
int32_t input_status(void) { return 0; }
