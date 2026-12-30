// The Mac's side of the engine: what only its own files share. What it brings to the engine is declared at the end of
// the engine's internal.h, and is in app.m, output.c, plugins.m, input.m, midi_input.m, midi_output.m and monitor.c.
#pragma once
#include "../../../packages/engine/ffi/internal.h"
#include "daw_mac.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>

// window.m and shell.m
void app_take_title_bar(void); // before the UI opens its window
void app_take_files(void); // before the UI starts: projects opened from the Finder reach it

// bend.c, for shape.c. Frames of the original count as it is played: backwards from its end if `reversed`.
typedef struct {
    const char *from, *to;
    double hz; // what the original is read at and the copy written
    const uint64_t *bends; // pairs, at least two
    size_t bend_count;
    const uint64_t *anchors;
    size_t anchor_count;
    float gain;
    bool reversed, sharp;
} DawBend;
OSStatus bend_file(const DawBend *job); // writes `to`, and leaves it there if it fails
OSStatus shape_open(const char *path, double hz, ExtAudioFileRef *file, uint32_t *channels); // shape.c: reads as woven floats

OSStatus shape_stretch(const char *from, const char *to, uint64_t frames, double hz, double stretch); // shape.c: writes a WAV with exactly so many frames

// For sounds.c: the key of a sound, in Blood. False if none is heard. Not for the audio thread, but it needs no memory.
bool daw_sound_key(const float *mono, size_t frames, float rate, uint32_t *root, uint32_t *scale);
void app_wake_ui(void); // window.m. Any thread

#ifdef __OBJC__
@class NSAlert, NSOpenPanel, NSURL;
// shell.m. A question or a file panel as a sheet of the app's window, or of the sheet that is there. `then` is called once
// it is answered. Never use runModal: until it returns the app has no ticks, and no program that calls it is answered.
void app_ask(NSAlert *alert, void (^then)(NSInteger answer)); // `then` may be nil
void app_ask_file(NSOpenPanel *panel, void (^then)(NSURL *file)); // nil if none was chosen
#endif

// surface.c, for midi_input.m, on CoreMIDI's thread. Whole messages of one device as they came: plays what is for no
// control, and gives how many that were.
uint32_t daw_surface_bytes(uint32_t source, uint64_t host_time, const uint8_t *bytes, size_t len);
void surface_leave(uint64_t places); // the controls of these, a bit for each, work nothing and are played
// follow.c, for surface.c, on CoreMIDI's thread: the same bytes, of which it wants clock, start, stop and the place in the song.
void follow_bytes(uint32_t source, uint64_t host_time, const uint8_t *bytes, size_t len);
// And for midi_input.m: the places whose clock may be followed, a bit for each, and how many seconds later the song is than each.
void follow_listen(uint64_t places, const float *seconds);

// output.c
// output_watch reopens the device if it has changed, and if it is gone or has stopped calling us plays to the software
// transport and tries again now and then.
void output_sleep(void);
void output_wake(void);
AudioDeviceID output_device(void);           // the one that is open, or kAudioObjectUnknown
void input_rate_changed(void);               // input.m, for output_rate_changed
void monitor_forget(void);                   // monitor.c, while nothing renders: the input it read is gone
bool output_shares_clock(AudioDeviceID other); // the output is rendered by the clock of that device. Any thread that may block.
