// Long audio files, read from disk while they play.
//
// A stream is a table of pages, each an atomic pointer that is NULL until the page has been read. The
// audio thread only looks pages up. A reader thread asks clips.c every few milliseconds which ones will
// be needed, the soonest first, and reads those that are missing. Pages stay until the cache is full;
// then the one unused for longest leaves the table and is used again once two blocks have begun without
// it. A bounce never finds a page missing: it reads it there and then.
#include "internal.h"
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <TargetConditionals.h>
#include <unistd.h>

#define PAGE_FLOATS 32768u // a third of a second of stereo
#if TARGET_OS_IPHONE
#define CACHE_PAGES 512u   // 64 MB: iOS ends an app that takes too much
#else
#define CACHE_PAGES 1536u  // 192 MB
#endif
#define WANTS 2048u

typedef struct Page {
    struct Page *next; // among those let go of
    uint64_t retired_at;
    _Atomic uint64_t used; // the epoch in which it was last played or wanted
    _Atomic(struct Page *) *home;
    int32_t failed; // why it is silent, or 0
    float samples[PAGE_FLOATS];
} Page;

struct Stream {
    _Atomic(Page *) *pages;
    uint64_t frames;
    uint32_t channels, page_frames;
    ExtAudioFileRef file; // or, if that cannot be read from anywhere in it, its samples as floats in `copy`
    int copy;
    float *peaks; // one per channel in every bin
    uint64_t bins, room;
    uint32_t in_bin; // frames so far in the last one
    _Atomic int32_t failed;
};

// Held by whoever reads files, changes which pages there are, or changes what clips.c wants. Never by
// the audio thread. The reader lets go between two pages as soon as someone waits.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t kick = PTHREAD_COND_INITIALIZER;
static _Atomic uint32_t waiting;
static bool kicked;

static pthread_t reader;
static bool reading; // main thread
static _Atomic bool reader_on;
static _Atomic uint32_t streams;
static _Atomic int32_t offline_error;

static Page **resident;
static _Atomic uint32_t resident_count;
static uint32_t resident_room;
static Page *let_go;
static Want wants[WANTS];

bool stream_any(void) { return atomic_load_explicit(&streams, memory_order_relaxed) != 0; }
float stream_megabytes(void) { return (float)atomic_load(&resident_count) * sizeof(Page) / 1e6f; }

void stream_hold(void) {
    atomic_fetch_add(&waiting, 1);
    pthread_mutex_lock(&lock);
    atomic_fetch_sub(&waiting, 1);
}

void stream_release(void) {
    kicked = true;
    pthread_cond_signal(&kick);
    pthread_mutex_unlock(&lock);
}

// Everything down to `read_on` is called with the lock held.

static int32_t read_copy(const Stream *s, uint64_t at, float *out, uint32_t frames) {
    size_t frame = s->channels * sizeof(float), left = frames * frame;
    off_t from = (off_t)(at * frame);
    for (char *to = (char *)out; left;) {
        ssize_t got = pread(s->copy, to, left, from);
        if (got < 0 && errno == EINTR) continue;
        if (got <= 0) return got ? errno : EIO;
        to += got;
        from += got;
        left -= (size_t)got;
    }
    return 0;
}

static int32_t read_file(const Stream *s, uint64_t at, float *out, uint32_t frames) {
    OSStatus st = ExtAudioFileSeek(s->file, (SInt64)at);
    while (st == noErr && frames) {
        UInt32 n = frames;
        AudioBufferList list = {1, {{s->channels, n * 4 * s->channels, out}}};
        st = ExtAudioFileRead(s->file, &n, &list);
        if (st == noErr && n == 0) st = kAudioFileEndOfFileError; // it has become shorter
        out += (size_t)n * s->channels;
        frames -= n;
    }
    return st;
}

// A page whose memory can be written: one nobody reads any more, else a new one.
static Page *blank_page(void) {
    uint64_t epoch = engine_epoch();
    if (atomic_load(&resident_count) >= CACHE_PAGES) {
        uint32_t oldest = 0;
        for (uint32_t i = 1; i < atomic_load(&resident_count); i++)
            if (atomic_load(&resident[i]->used) < atomic_load(&resident[oldest]->used)) oldest = i;
        Page *p = resident[oldest];
        // What is in use now stays, even if that makes the cache larger than it should be.
        if (atomic_load(&p->used) + 2 < epoch) {
            resident[oldest] = resident[atomic_fetch_sub(&resident_count, 1) - 1];
            atomic_store(p->home, NULL);
            p->retired_at = engine_epoch();
            p->next = let_go;
            let_go = p;
        }
    }
    for (Page **at = &let_go; *at; at = &(*at)->next) {
        Page *p = *at;
        if (epoch < p->retired_at + 2) continue;
        *at = p->next;
        return p;
    }
    return malloc(sizeof(Page));
}

static bool remember(Page *p) {
    uint32_t count = atomic_load(&resident_count);
    if (count == resident_room) {
        uint32_t room = resident_room ? resident_room * 2 : 256;
        Page **grown = realloc(resident, room * sizeof *grown);
        if (!grown) return false;
        resident = grown;
        resident_room = room;
    }
    resident[count] = p;
    atomic_store(&resident_count, count + 1);
    return true;
}

static int32_t read_page(Stream *s, uint32_t ix, float *to) {
    uint64_t at = (uint64_t)ix * s->page_frames;
    uint32_t n = s->frames - at < s->page_frames ? (uint32_t)(s->frames - at) : s->page_frames;
    return s->file ? read_file(s, at, to, n) : read_copy(s, at, to, n);
}

static void bring(Stream *s, uint32_t ix) {
    Page *p = atomic_load(&s->pages[ix]);
    if (p) {
        atomic_store_explicit(&p->used, engine_epoch(), memory_order_relaxed);
        return;
    }
    p = blank_page();
    if (!p || !remember(p)) {
        if (!atomic_exchange(&s->failed, DAW_ERR_NO_MEMORY)) daw_log("error", "stream.read", DAW_ERR_NO_MEMORY, "no room to play a long file from disk");
        free(p);
        return;
    }
    int32_t st = p->failed = read_page(s, ix, p->samples);
    if (st != 0) {
        // Kept as silence, or it would be tried again every few milliseconds.
        memset(p->samples, 0, sizeof p->samples);
        if (!atomic_exchange(&s->failed, st)) daw_log("error", "stream.read", st, "part of a long file could not be read and stays silent");
    }
    p->home = &s->pages[ix];
    atomic_store(&p->used, engine_epoch());
    atomic_store_explicit(&s->pages[ix], p, memory_order_release);
}

void stream_bring(Stream *s, uint64_t at, uint64_t frames) {
    if (frames == 0 || at >= s->frames) return;
    uint64_t end = frames < s->frames - at ? at + frames : s->frames;
    for (uint64_t ix = at / s->page_frames; ix * s->page_frames < end; ix++) bring(s, (uint32_t)ix);
}

uint32_t stream_want(Stream *s, uint64_t at, uint64_t frames, uint64_t due, Want *out, uint32_t room) {
    uint32_t n = 0;
    if (frames == 0 || at >= s->frames) return 0;
    uint64_t end = frames < s->frames - at ? at + frames : s->frames;
    for (uint64_t ix = at / s->page_frames; ix * s->page_frames < end && n < room; ix++) {
        uint64_t first = ix * s->page_frames;
        out[n++] = (Want){due + (first > at ? first - at : 0), s, (uint32_t)ix};
    }
    return n;
}

static int soonest(const void *a, const void *b) {
    uint64_t x = ((const Want *)a)->due, y = ((const Want *)b)->due;
    return x < y ? -1 : x > y;
}

static void *read_on(void *ctx) {
    (void)ctx;
    pthread_setname_np("CrimSound disk reader");
    pthread_mutex_lock(&lock);
    while (atomic_load(&reader_on)) {
        kicked = false;
        uint32_t n = clips_want(wants, WANTS);
        qsort(wants, n, sizeof *wants, soonest);
        for (uint32_t i = 0; i < n && !atomic_load(&waiting); i++) bring(wants[i].stream, wants[i].page);
        while (atomic_load(&waiting)) {
            pthread_mutex_unlock(&lock);
            usleep(100);
            pthread_mutex_lock(&lock);
        }
        if (kicked || !atomic_load(&reader_on)) continue;
        // The audio thread cannot wake anyone, so while it moves on this looks for itself.
        struct timeval now;
        gettimeofday(&now, NULL);
        uint64_t us = (uint64_t)now.tv_usec + (engine_rolling() ? 20000 : 250000);
        struct timespec until = {now.tv_sec + (time_t)(us / 1000000), (long)(us % 1000000) * 1000};
        pthread_cond_timedwait(&kick, &lock, &until);
    }
    pthread_mutex_unlock(&lock);
    return NULL;
}

const float *stream_frames(Stream *s, uint64_t at, uint32_t *n, bool offline) {
    uint32_t ix = (uint32_t)(at / s->page_frames), into = (uint32_t)(at % s->page_frames);
    if (s->page_frames - into < *n) *n = s->page_frames - into;
    Page *p = atomic_load_explicit(&s->pages[ix], memory_order_acquire);
    if (offline) {
        if (!p) {
            stream_hold();
            bring(s, ix);
            stream_release();
            p = atomic_load(&s->pages[ix]);
        }
        if (p && p->failed) { // once more: a file may only have been away for a moment
            stream_hold();
            p->failed = read_page(s, ix, p->samples);
            if (p->failed) memset(p->samples, 0, sizeof p->samples);
            stream_release();
        }
        int32_t st = p ? p->failed : DAW_ERR_NO_MEMORY;
        if (st != 0) atomic_store(&offline_error, st);
    }
    if (!p) return NULL;
    atomic_store_explicit(&p->used, engine_epoch(), memory_order_relaxed);
    return p->samples + (size_t)into * s->channels;
}

int32_t stream_offline_error(void) { return atomic_exchange(&offline_error, 0); }

// Opening one, on the main thread

static bool start_reader(void) {
    if (reading) return true;
    // Every stream keeps its file open, and an app may start with room for only 256.
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur < 8192) {
        files.rlim_cur = files.rlim_max < 8192 ? files.rlim_max : 8192;
        if (setrlimit(RLIMIT_NOFILE, &files) != 0) daw_log("warn", "stream.files", errno, "only a few long files can be open at once");
    }
    atomic_store(&reader_on, true);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    int err = pthread_create(&reader, &attr, read_on, NULL);
    pthread_attr_destroy(&attr);
    if (err) daw_log("error", "stream.start", err, "no thread to read long files on");
    reading = err == 0;
    return reading;
}

static int open_copy(void) {
    char path[PATH_MAX];
    size_t n = confstr(_CS_DARWIN_USER_TEMP_DIR, path, sizeof path);
    if (n == 0 || n + 24 > sizeof path) strcpy(path, "/tmp/");
    strcat(path, "crimsound-XXXXXXXX");
    int fd = mkstemp(path);
    if (fd >= 0) unlink(path); // gone with the last one who has it open, even after a crash
    return fd;
}

int32_t stream_begin(Stream **out, uint32_t channels, bool copied) {
    Stream *s = calloc(1, sizeof *s);
    if (!s) return DAW_ERR_NO_MEMORY;
    s->channels = channels;
    s->page_frames = PAGE_FLOATS / channels;
    s->copy = -1;
    if (copied && (s->copy = open_copy()) < 0) {
        int32_t st = errno;
        daw_log("error", "stream.copy", st, "no temporary file for a long file that needs converting");
        free(s);
        return st;
    }
    *out = s;
    return 0;
}

int32_t stream_feed(Stream *s, const float *samples, uint32_t frames) {
    for (uint32_t i = 0; i < frames;) {
        if (s->in_bin == 0) {
            if (s->bins == s->room) {
                uint64_t room = s->room ? s->room * 2 : 4096;
                float *grown = realloc(s->peaks, room * s->channels * sizeof *grown);
                if (!grown) return DAW_ERR_NO_MEMORY;
                s->peaks = grown;
                s->room = room;
            }
            memset(s->peaks + s->bins++ * s->channels, 0, s->channels * sizeof *s->peaks);
        }
        uint32_t n = DAW_PEAK_FRAMES - s->in_bin < frames - i ? DAW_PEAK_FRAMES - s->in_bin : frames - i;
        clips_raise_peaks(samples + (size_t)i * s->channels, n, s->channels, s->peaks + (s->bins - 1) * s->channels);
        s->in_bin = (s->in_bin + n) % DAW_PEAK_FRAMES;
        i += n;
    }
    s->frames += frames;
    size_t left = s->copy < 0 ? 0 : (size_t)frames * s->channels * sizeof(float);
    for (const char *from = (const char *)samples; left;) {
        ssize_t put = write(s->copy, from, left);
        if (put < 0 && errno == EINTR) continue;
        if (put <= 0) return put ? errno : EIO;
        from += put;
        left -= (size_t)put;
    }
    return 0;
}

int32_t stream_end(Stream *s, ExtAudioFileRef file) {
    if (!start_reader()) return DAW_ERR_LIMIT;
    s->pages = alloc_touched((size_t)(s->frames / s->page_frames + 1) * sizeof *s->pages);
    if (!s->pages) return DAW_ERR_NO_MEMORY;
    s->file = file;
    atomic_fetch_add(&streams, 1);
    return 0;
}

uint64_t stream_peaks(const Stream *s, float *out, size_t cap) {
    uint64_t most = cap / s->channels, n = s->bins < most ? s->bins : most;
    memcpy(out, s->peaks, n * s->channels * sizeof *out);
    return n;
}

uint64_t stream_new_peaks(const Stream *s, uint64_t from, float *out, size_t cap) {
    uint64_t whole = s->bins - (s->in_bin != 0), most = cap / s->channels, n = from >= whole ? 0 : whole - from < most ? whole - from : most;
    if (n) memcpy(out, s->peaks + from * s->channels, n * s->channels * sizeof *out);
    return n;
}

// Nothing may play or want the stream any more.
void stream_free(Stream *s) {
    if (!s) return;
    stream_hold();
    if (s->pages) {
        for (uint32_t i = 0; i < atomic_load(&resident_count);) {
            Page *p = resident[i];
            if (p->home < s->pages || p->home > s->pages + s->frames / s->page_frames) {
                i++;
                continue;
            }
            resident[i] = resident[atomic_fetch_sub(&resident_count, 1) - 1];
            free(p);
        }
        atomic_fetch_sub(&streams, 1);
    }
    stream_release();
    if (s->file) {
        OSStatus st = ExtAudioFileDispose(s->file);
        if (st != noErr) daw_log("warn", "stream.close", st, "");
    }
    if (s->copy >= 0) close(s->copy);
    free((void *)s->pages);
    free(s->peaks);
    free(s);
}

void stream_stop(void) {
    if (reading) {
        atomic_store(&reader_on, false);
        stream_hold();
        stream_release();
        pthread_join(reader, NULL);
        reading = false;
    }
}

// Only for shutdown, after the last stream.
void stream_forget(void) {
    while (let_go) {
        Page *p = let_go;
        let_go = p->next;
        free(p);
    }
    free(resident);
    resident = NULL;
    resident_room = 0;
}
