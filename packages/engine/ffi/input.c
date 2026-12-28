// The ring that an input's callback writes to, whatever program opened the input. Reading it is up to record.c, and to
// a program that lets the input be heard.
#include "input.h"
#include "host_time.h"
#include <stdlib.h>
#include <string.h>

#define RING_SECONDS 2

Input *input_new(double rate, uint32_t channels, uint32_t block, uint64_t late) {
    uint32_t size = 1;
    while (size < RING_SECONDS * rate || size < 8 * block) size *= 2;
    Input *in = alloc_touched(sizeof *in + (size_t)size * channels * sizeof(float));
    if (in) in->kernel = kernel_new(rate);
    if (!in || !in->kernel) {
        free(in);
        return NULL;
    }
    in->rate = rate;
    in->channels = channels;
    in->block = block;
    in->size = size;
    in->late = late;
    in->next_sample = -1;
    atomic_store(&in->kept, NOTHING_KEPT);
    return in;
}

void input_free(Input *in) {
    if (!in) return;
    free(in->kernel);
    free(in);
}

// A device has a buffer per stream, with that stream's channels interleaved.
static void copy_in(Input *in, const AudioBufferList *list, uint64_t at, uint32_t frames) {
    uint32_t first = 0;
    for (UInt32 b = 0; b < list->mNumberBuffers && first < in->channels; b++) {
        const AudioBuffer *from = &list->mBuffers[b];
        uint32_t there = from->mNumberChannels, use = there < in->channels - first ? there : in->channels - first;
        uint32_t have = from->mData ? from->mDataByteSize / (4 * there) : 0;
        for (uint32_t i = 0; i < frames; i++) {
            float *to = in->ring + ((at + i) & (in->size - 1)) * in->channels + first;
            if (i < have) memcpy(to, (const float *)from->mData + (size_t)i * there, use * sizeof *to);
            else memset(to, 0, use * sizeof *to);
        }
        first += use;
    }
    for (uint32_t i = 0; first < in->channels && i < frames; i++)
        memset(in->ring + ((at + i) & (in->size - 1)) * in->channels + first, 0, (in->channels - first) * sizeof *in->ring);
}

uint32_t input_deliver(Input *in, const AudioBufferList *list, const AudioTimeStamp *ts) {
    uint32_t frames = 0;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        uint32_t n = list->mBuffers[b].mNumberChannels ? list->mBuffers[b].mDataByteSize / (4 * list->mBuffers[b].mNumberChannels) : 0;
        if (n > frames) frames = n;
    }
    if (frames == 0 || frames > in->size / 4) return 0;
    uint64_t at = atomic_load_explicit(&in->head, memory_order_relaxed), kept = atomic_load_explicit(&in->kept, memory_order_acquire);
    uint32_t block = atomic_load_explicit(&in->block_head, memory_order_relaxed);
    bool timed = ts->mFlags & kAudioTimeStampSampleTimeValid;
    double skipped = timed && in->next_sample >= 0 ? ts->mSampleTime - in->next_sample : 0;
    in->next_sample = timed ? ts->mSampleTime + frames : -1;
    // Beyond ten seconds it is another count, not a gap.
    uint32_t lost = in->dropped + (skipped >= 1 && skipped < 10 * in->rate ? (uint32_t)lround(skipped) : 0);
    if (lost > in->dropped) diag_add(DIAG_INPUT, 1);
    if (kept != NOTHING_KEPT && (at + frames - kept > in->size || block - atomic_load_explicit(&in->block_kept, memory_order_relaxed) >= INPUT_BLOCKS)) {
        in->dropped = lost + frames;
        diag_add(DIAG_INPUT, 1);
        return 0;
    }
    in->dropped = 0;
    uint64_t host = ts->mHostTime;
    if (!(ts->mFlags & kAudioTimeStampHostTimeValid)) host = AudioGetCurrentHostTime() - AudioConvertNanosToHostTime((uint64_t)(frames * 1e9 / in->rate));
    copy_in(in, list, at, frames);
    in->blocks[block % INPUT_BLOCKS] = (InputBlock){.at = at, .host = host - in->late, .frames = frames, .lost = lost};
    atomic_store_explicit(&in->head, at + frames, memory_order_release);
    atomic_store_explicit(&in->block_head, block + 1, memory_order_release);
    return frames;
}
