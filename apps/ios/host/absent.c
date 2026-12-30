// What the engine asks a program for and the iPhone app does not have: plugins, inputs to listen to, MIDI devices, and windows.
// A plugin in a project keeps its slot and its saved state in the session. Here it passes audio on untouched, and an
// instrument is silent.
#include "../../../packages/engine/ffi/internal.h"

// The tests, in no_host.c, have plugins of their own.
#define UNLESS_TESTED __attribute__((weak))

void plugins_begin_chunk(void) {}
UNLESS_TESTED void plugins_run(uint32_t bus, uint32_t slot, const Clock *c, uint32_t lag, const Autos *autos, float *l, float *r, uint32_t n) { (void)bus, (void)slot, (void)c, (void)lag, (void)autos, (void)l, (void)r, (void)n; }
UNLESS_TESTED uint32_t plugins_latency(uint32_t bus, uint32_t slot) { (void)bus, (void)slot; return 0; }
void plugins_reset(bool offline) { (void)offline; }
double plugins_tail(void) { return 0; }
void plugins_play(uint32_t track, const PluginTime *now, const DawMidi *events, uint32_t count, float *l, float *r, uint32_t n) { (void)track, (void)now, (void)events, (void)count, (void)l, (void)r, (void)n; }
const void *plugins_instrument(uint32_t track) { (void)track; return NULL; }
void plugins_poll(void) {}
void plugins_free(void) {}

void midi_input_start(void) {}
void midi_input_stop(void) {}
uint32_t midi_input_sources(void) { return 0; }
UNLESS_TESTED void midi_out_send(uint32_t track, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b) { (void)track, (void)host_time, (void)status, (void)a, (void)b; }
UNLESS_TESTED void midi_out_control(uint32_t port, uint64_t host_time, uint8_t status, uint8_t number, uint8_t value) { (void)port, (void)host_time, (void)status, (void)number, (void)value; }
UNLESS_TESTED void midi_out_rest(uint32_t track) { (void)track; }
void monitor_begin_block(uint32_t frames, uint64_t host_time) { (void)frames, (void)host_time; }
void monitor_begin(const Clock *c, uint32_t n) { (void)c, (void)n; }
void monitor_mix(uint32_t track, const Clock *c, float *l, float *r, uint32_t n) { (void)track, (void)c, (void)l, (void)r, (void)n; }

// The audio session keeps the app running while it plays. The screen may go dark meanwhile.
void app_keep_awake(Awake why, bool on) { (void)why, (void)on; }
void app_watch_power(void) {}
bool app_mouse_down(void) { return false; }
