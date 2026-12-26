// What the engine asks a program for and the iPhone app does not have: plugins, inputs, MIDI devices, and windows.
// A plugin in a project keeps its slot and its saved state in the session. Here it passes audio on untouched, and an
// instrument is silent.
#include "../../../packages/engine/ffi/internal.h"

void plugins_begin_chunk(void) {}
void plugins_run(uint32_t bus, const Clock *c, uint32_t lag, double tempo, const Autos *autos, float *l, float *r, uint32_t n) { (void)bus, (void)c, (void)lag, (void)tempo, (void)autos, (void)l, (void)r, (void)n; }
uint32_t plugins_latency(uint32_t bus, uint32_t slot) { (void)bus, (void)slot; return 0; }
void plugins_reset(bool offline) { (void)offline; }
double plugins_tail(void) { return 0; }
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n) { (void)track, (void)now, (void)events, (void)count, (void)l, (void)r, (void)n; }
const void *plugins_instrument(uint32_t track) { (void)track; return NULL; }
void plugins_poll(void) {}
void plugins_free(void) {}

void input_start(void) {}
void input_stop(void) {}
void input_poll(void) {}
bool input_is_open(void) { return false; }
int32_t input_status(void) { return 0; }
void midi_input_start(void) {}
void midi_input_stop(void) {}
uint32_t midi_input_sources(void) { return 0; }
int32_t record_status(void) { return 0; }
void record_quit(void) {}
void monitor_begin_block(uint32_t frames, uint64_t host_time) { (void)frames, (void)host_time; }
void monitor_begin(const Clock *c, uint32_t n) { (void)c, (void)n; }
void monitor_mix(uint32_t track, const Clock *c, float *l, float *r, uint32_t n) { (void)track, (void)c, (void)l, (void)r, (void)n; }

// The audio session keeps the app running while it plays. The screen may go dark meanwhile.
void app_keep_awake(Awake why, bool on) { (void)why, (void)on; }
void app_watch_power(void) {}
bool app_mouse_down(void) { return false; }

#if !TARGET_OS_IPHONE
// `blood test` runs the app's tests on the Mac, where player.m does not compile. None of them plays anything.
#include "player.h"
int32_t output_start(void) { return 0; }
void output_stop(void) {}
void output_watch(void) {}
int32_t output_status(void) { return 0; }
int32_t crimsound_player_play(void) { return 0; }
void crimsound_player_set_end(uint64_t frame) { (void)frame; }
void crimsound_player_poll(DawStatus *out) { daw_audio_poll(out); }
int64_t crimsound_player_folder(uint8_t *out, size_t cap) { (void)out, (void)cap; return 0; }
int64_t crimsound_player_export(uint8_t *out, size_t cap) { (void)out, (void)cap; return 0; }
#endif
