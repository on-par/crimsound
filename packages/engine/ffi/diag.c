// What the diagnostics panel shows: counters any thread may raise, how long callbacks take, and a
// tripwire for allocations on the audio thread.
#include "internal.h"
#include "host_time.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static _Atomic uint32_t counts[DIAG_COUNTS], before[DIAG_COUNTS]; // `before` the last reset
static _Atomic uint64_t callbacks, longest_ns, reset_at;
static _Atomic float most_load;

void diag_add(Diag what, uint32_t n) { atomic_fetch_add_explicit(&counts[what], n, memory_order_relaxed); }

uint32_t diag_total(Diag what) { return atomic_load_explicit(&counts[what], memory_order_relaxed); }

// libmalloc calls this hook, if there is one, for every allocation and free in the process; it is what
// Apple's own malloc tools use. It costs one compare on every other thread. The thread is known by its
// pthread_t, since a _Thread_local's first use on a thread allocates and would end up in here again.
typedef void MallocLogger(uint32_t type, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t result, uint32_t skip);
extern MallocLogger *malloc_logger __attribute__((weak_import));
static MallocLogger *next_logger;
static _Atomic(pthread_t) renderers[POOL_MOST]; // and its helpers

static void on_malloc(uint32_t type, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t result, uint32_t skip) {
    pthread_t me = pthread_self();
    for (int i = 0; i < POOL_MOST; i++)
        if (atomic_load_explicit(&renderers[i], memory_order_relaxed) == me) diag_add(DIAG_ALLOCATIONS, 1);
    if (next_logger) next_logger(type, a, b, c, result, skip);
}

void diag_init(void) {
    atomic_store(&reset_at, AudioGetCurrentHostTime());
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    return; // apps for iPhone may not touch it
#endif
    if (&malloc_logger == NULL) {
        daw_log("warn", "diag.init", 0, "libmalloc has no hook: allocations on the audio thread are not counted");
        return;
    }
    if (malloc_logger == on_malloc) return;
    next_logger = malloc_logger;
    malloc_logger = on_malloc;
}

void diag_free(void) {
    if (&malloc_logger != NULL && malloc_logger == on_malloc) malloc_logger = next_logger;
}

void diag_begin_render(void) { atomic_store_explicit(&renderers[0], pthread_self(), memory_order_relaxed); }
void diag_helper(uint32_t ix, bool on) { atomic_store_explicit(&renderers[ix], on ? pthread_self() : NULL, memory_order_relaxed); }

void diag_end_render(uint64_t ns, float load) {
    atomic_store_explicit(&renderers[0], NULL, memory_order_relaxed);
    atomic_fetch_add_explicit(&callbacks, 1, memory_order_relaxed);
    // Only a reset writes these besides the one thread that renders; losing one to it does no harm.
    if (ns > atomic_load_explicit(&longest_ns, memory_order_relaxed)) atomic_store_explicit(&longest_ns, ns, memory_order_relaxed);
    if (load > atomic_load_explicit(&most_load, memory_order_relaxed)) atomic_store_explicit(&most_load, load, memory_order_relaxed);
}

void daw_audio_diag(DawDiag *out) {
#define COUNT(x) (atomic_load(&counts[x]) - atomic_load(&before[x]))
    *out = (DawDiag){
        .callbacks = atomic_load(&callbacks),
        .elapsed_ms = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime() - atomic_load(&reset_at)) / 1000000,
        .longest_ms = (float)atomic_load(&longest_ns) / 1e6f,
        .most_load = atomic_load(&most_load),
        .overloads = COUNT(DIAG_OVERLOADS),
        .underruns = COUNT(DIAG_UNDERRUNS),
        .allocations = COUNT(DIAG_ALLOCATIONS),
        .lost_notes = COUNT(DIAG_NOTES),
        .lost_midi = COUNT(DIAG_MIDI),
        .lost_loudness = COUNT(DIAG_LOUDNESS),
        .restarts = COUNT(DIAG_RESTARTS),
        .streamed_mb = stream_megabytes(),
        .lost_input = COUNT(DIAG_INPUT),
    };
#undef COUNT
}

void daw_audio_diag_reset(void) {
    for (int i = 0; i < DIAG_COUNTS; i++) atomic_store(&before[i], atomic_load(&counts[i]));
    atomic_store(&callbacks, 0);
    atomic_store(&longest_ns, 0);
    atomic_store(&most_load, 0);
    atomic_store(&reset_at, AudioGetCurrentHostTime());
#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    return; // apps for iPhone may not touch it
#endif
}

// Written through a volatile pointer: the compiler turns malloc and memset into calloc, whose pages are
// only backed, by a fault, once something touches them.
void *alloc_touched(size_t bytes) {
    char *p = calloc(1, bytes);
    if (!p) return NULL;
    for (size_t i = 0; i < bytes; i += 4096) *(volatile char *)(p + i) = 0;
    if (bytes) *(volatile char *)(p + bytes - 1) = 0;
    return p;
}
