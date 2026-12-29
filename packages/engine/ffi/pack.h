// The sounds that are downloaded, beside those that are linked into the apps.
#pragma once
#include <stddef.h>
#include <stdint.h>

// Any thread, also the audio thread: the pack's bytes, or NULL without one. Once there, they stay until the program ends.
const uint8_t *pack_bytes(size_t *bytes);
// Any thread that may block a moment: has the pack in memory again, in the background, before it is played.
void pack_warm(void);
