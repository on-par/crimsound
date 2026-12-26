// Speech to text, on this iPhone alone, for ../src/compose/speech.blood. All of it is on the main thread.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum { SPEECH_IDLE, SPEECH_ASKING, SPEECH_LISTENING, SPEECH_ENDING, SPEECH_DONE };

// Why there is no text. As in ../src/compose/compose.blood.
enum {
    SPEECH_OK,
    SPEECH_DENIED,    // no permission to recognize speech
    SPEECH_NO_MIC,    // no permission to use the microphone
    SPEECH_NO_MODEL,  // it cannot be recognized without sending it away, so it is not
    SPEECH_NO_INPUT,  // the microphone did not start
    SPEECH_PERMITTED, // the permissions were given just now: whoever held the button has let go of it since
};

#ifdef __OBJC__
// From now on `news` is called on the main thread when the state, the level or the text may have changed.
void speech_begin(void (^news)(void));
#endif

// Stops what the iPhone plays, and listens. `terms` are words to expect, one to a line.
void crimsound_speech_start(const uint8_t *terms, size_t len);
// No more is recorded. The last words may still come, and then it is SPEECH_DONE.
void crimsound_speech_stop(void);
// The same, but nothing of it is kept.
void crimsound_speech_cancel(void);
// The state, why it ended, and the level of the microphone.
int32_t crimsound_speech_state(int32_t *why, float *peak);
// The text so far. Its length in bytes: more than `cap`, and nothing was copied.
int64_t crimsound_speech_text(uint8_t *out, size_t cap);
// The time of day in milliseconds, and a random number: what the names of requests are made of.
uint64_t crimsound_speech_clock(void);
uint32_t crimsound_speech_random(void);
