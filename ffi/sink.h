// An audio file being written. It grows under a temporary name beside its own, which it only gets
// once it is complete.
#pragma once
#include "internal.h"

typedef struct Sink Sink;

// Logs why if it fails, like everything here that returns a status.
int32_t sink_open(Sink **out, const char *path, const DawBounceSpec *spec);
int32_t sink_write(Sink *s, const float *stereo, uint32_t frames);
int32_t sink_finish(Sink *s); // writes what is left; the file still has its temporary name
int32_t sink_commit(Sink *s); // gives a finished file its name
void sink_free(Sink *s);      // deletes the temporary file unless it was committed

// The temporary name for `path`: hidden, with `suffix`. False if it does not fit.
bool sink_temporary(char *out, size_t cap, const char *path, const char *suffix);
bool mp3_available(void);
