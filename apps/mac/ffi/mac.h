// The Mac's side of the engine: what only its own files share. What it brings to the engine is declared at the end of
// the engine's internal.h, and is in app.m, output.c, plugins.m, input.m, midi_input.m, record.c and monitor.c.
#pragma once
#include "../../../packages/engine/ffi/internal.h"
#include "daw_mac.h"
#include <CoreAudio/CoreAudio.h>

// window.m and shell.m
void app_take_title_bar(void); // before the UI opens its window
void app_take_files(void); // before the UI starts: projects opened from the Finder reach it

// output.c
// output_watch reopens the device if it has changed, and if it is gone or has stopped calling us plays to the software
// transport and tries again now and then.
void output_sleep(void);
void output_wake(void);
AudioDeviceID output_device(void);           // the one that is open, or kAudioObjectUnknown
bool output_shares_clock(AudioDeviceID other); // the output is rendered by the clock of that device. Any thread that may block.
