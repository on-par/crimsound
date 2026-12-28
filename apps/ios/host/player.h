// What plays a project on iPhone, besides the engine of packages/engine: the output in player.m, and in absent.c what
// the engine asks a program for and an iPhone does not have.
#pragma once
#include "../../../packages/engine/ffi/daw_audio.h"

#ifdef __OBJC__
#import <Foundation/Foundation.h>

// The project the app opens with. In the simulator the environment can name another folder.
NSURL *player_project(void);
BOOL player_project_is_named(void);

// From now on `news` is called on the main thread when playback started without the app being asked, as after a call.
void player_begin(void (^news)(void));
#endif

// What Blood calls, in ../src/player/engine.blood, besides the engine itself. All of it on the main thread.
int32_t crimsound_player_play(void); // 0, or why there is no sound
// Opens the microphone and begins the take whose files daw_audio_record_add has made. 0, or why it did not begin.
int32_t crimsound_player_record(void);
void crimsound_player_record_end(void); // after daw_audio_record_stop: gives the microphone back
float crimsound_player_mic_peak(void);  // since the last call
uint32_t crimsound_player_aloud(void);  // it plays through the iPhone's own speaker, which the microphone hears
void crimsound_player_set_end(uint64_t frame);
void crimsound_player_poll(DawStatus *out); // instead of daw_audio_poll
// The folder of the project the app opens with, and in the simulator a file to export it to. Their lengths, 0 for none.
int64_t crimsound_player_folder(uint8_t *out, size_t cap);
// A place for the mix to be shared, for a project of this name. One that was there before is gone.
int64_t crimsound_player_mix_path(const uint8_t *name, size_t name_len, uint8_t *out, size_t cap);
int64_t crimsound_player_export(uint8_t *out, size_t cap);
