// Takes: a thread that brings what the input's callback left in its ring to disk, one WAV file per armed
// track. The files are opened before the take begins, and their headers brought up to date every second,
// so they can be read even after a crash.
//
// Frame `t` of the take is the sound that was at the input's socket while frame `t` of the take was
// heard at the output's. The engine says when it renders which frame and when that will be heard, the
// input's blocks say when they sounded, and `follow` keeps the two together. With one clock behind both
// and at our own rate, samples are copied as they are. Otherwise they are resampled, by a ratio that
// follows the drift between the clocks.
#include "input.h"
#include <CoreAudio/HostTime.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BATCH 2048u
#define PREROLL 0.25     // seconds kept from before the take, for the resampler to look back into
#define ROOM 1.5         // seconds of input that can wait to be converted
#define FIRST_MS 3000    // until a device that was just opened has to deliver
#define LAST_MS 400      // without any input, and the end of the take is given up
#define JUMP 0.005       // seconds by which the two may be apart before it is no drift
#define JUMP_PASSES 8    // that many times in a row
#define MOST_DRIFT 0.002 // of the rate
#define WAV_HEAD 94
#ifndef RIFF_MOST
#define RIFF_MOST UINT32_MAX // bytes that a WAV file can count; a longer one becomes an RF64
#endif

typedef struct {
    char path[PATH_MAX];
    int file;
    uint32_t channels, input[2];
    uint64_t frames; // written
    int32_t status;
    Stream *made;    // knows its waveform, and becomes what plays it
} Strand;

static Strand strands[DAW_MAX_TRACKS];
static uint32_t strand_count;
static bool taking;
static pthread_t writer;
static bool writing; // main thread
static _Atomic bool holds_input, go, ending;
static _Atomic int32_t trouble;
static pthread_mutex_t waves = PTHREAD_MUTEX_INITIALIZER; // between the writer and who draws; never the audio thread

// The writer thread's own. Places in the input are counted from the first frame it took, lost ones
// included.
static struct {
    Input *in;
    float *work; // frames `first` to `end` of the input, interleaved
    size_t room;
    int64_t first, end;
    uint32_t block;       // the next one to take from the ring
    int64_t seen;         // where the latest block began, and when that sounded
    uint64_t seen_host;
    bool heard, rolled, one_clock;
    double at;            // where in the input the next frame of the take is
    uint64_t done;        // frames of the take converted
    double apart, sum, drift; // seconds, smoothed; its integral; and what is done about it
    uint64_t followed;
    uint32_t off;
    float out[BATCH * 2];
    float *mix;           // BATCH frames for two channels of every strand
} w;

bool record_open(void) { return atomic_load(&holds_input); }
int32_t record_status(void) { return taking ? atomic_load(&trouble) : 0; }

void record_fail(int32_t status) {
    int32_t none = 0;
    atomic_compare_exchange_strong(&trouble, &none, status);
}

// Files

static uint8_t *put(uint8_t *to, const char *tag, uint64_t value, int bytes) {
    if (tag) memcpy(to, tag, 4), to += 4;
    for (int i = 0; i < bytes; i++) *to++ = (uint8_t)(value >> 8 * i);
    return to;
}

// Room for the 64-bit sizes is there from the start, as a chunk that readers skip.
static int32_t write_head(const Strand *s) {
    uint8_t head[WAV_HEAD] = {0}, *p = head;
    uint32_t frame = 4 * s->channels;
    uint64_t bytes = s->frames * frame, riff = bytes + WAV_HEAD - 8;
    bool large = riff > RIFF_MOST;
    p = put(p, large ? "RF64" : "RIFF", large ? UINT32_MAX : riff, 4);
    p = put(p, "WAVE", 0, 0);
    p = put(p, large ? "ds64" : "JUNK", 28, 4);
    p = put(p, NULL, large ? riff : 0, 8);
    p = put(p, NULL, large ? bytes : 0, 8);
    p = put(p, NULL, large ? s->frames : 0, 8);
    p = put(p, NULL, 0, 4);
    p = put(p, "fmt ", 18, 4);
    p = put(p, NULL, 3, 2); // floating point
    p = put(p, NULL, s->channels, 2);
    p = put(p, NULL, DAW_SAMPLE_RATE, 4);
    p = put(p, NULL, (uint64_t)DAW_SAMPLE_RATE * frame, 4);
    p = put(p, NULL, frame, 2);
    p = put(p, NULL, 32, 2);
    p = put(p, NULL, 0, 2);
    p = put(p, "fact", 4, 4);
    p = put(p, NULL, large ? UINT32_MAX : s->frames, 4);
    p = put(p, "data", large ? UINT32_MAX : bytes, 4);
    ssize_t put = pwrite(s->file, head, sizeof head, 0);
    return put == sizeof head ? 0 : put < 0 ? errno : EIO;
}

static void write_samples(Strand *s, const float *samples, uint32_t frames) {
    if (s->status != 0) return;
    size_t frame = 4 * s->channels, left = frames * frame, put = 0;
    while (left) {
        ssize_t n = write(s->file, (const char *)samples + put, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            s->status = n ? errno : EIO;
            break;
        }
        put += (size_t)n;
        left -= (size_t)n;
    }
    uint32_t whole = (uint32_t)(put / frame);
    s->frames += whole;
    pthread_mutex_lock(&waves);
    int32_t st = whole ? stream_feed(s->made, samples, whole) : 0;
    pthread_mutex_unlock(&waves);
    if (s->status == 0) s->status = st;
    if (s->status == 0) return;
    daw_log("error", "record.write", s->status, s->path);
    record_fail(s->status);
}

static void close_file(Strand *s) {
    if (s->file < 0) return;
    int32_t st = write_head(s);
    // A frame that was only written in part would be noise to whoever trusts the file's length.
    if (ftruncate(s->file, (off_t)(WAV_HEAD + s->frames * 4 * s->channels)) != 0 && st == 0) st = errno;
    if (close(s->file) != 0 && st == 0) st = errno;
    s->file = -1;
    if (st == 0) return;
    daw_log("error", "record.close", st, s->path);
    if (s->status == 0) s->status = st;
}

static void drop_strand(Strand *s) {
    if (s->file >= 0) close(s->file);
    s->file = -1;
    stream_free(s->made);
    s->made = NULL;
    // It was made for this take and there is nothing in it.
    if (s->path[0] && unlink(s->path) != 0) daw_log("warn", "record.drop", errno, s->path);
    s->path[0] = 0;
}

// From the ring to `work`

static void take_in(void) {
    Input *in = w.in;
    const uint32_t chans = in->channels;
    for (uint32_t head = atomic_load_explicit(&in->block_head, memory_order_acquire); w.block != head; w.block++) {
        InputBlock b = in->blocks[w.block % INPUT_BLOCKS];
        // What nobody will ask for any more.
        int64_t keep = w.rolled ? (int64_t)w.at - MOST_TAPS : w.end - (int64_t)(PREROLL * in->rate);
        size_t gap = b.lost, need = gap + b.frames;
        if (gap > w.room / 4) { // too much to be written out: everything outside `work` is silent anyway
            w.first = w.end = w.end + b.lost;
            gap = 0;
            need = b.frames;
        }
        if ((size_t)(w.end - w.first) + need > w.room) {
            if (keep > w.end) keep = w.end;
            if (keep > w.first) {
                memmove(w.work, w.work + (size_t)(keep - w.first) * chans, (size_t)(w.end - keep) * chans * sizeof(float));
                w.first = keep;
            }
            if ((size_t)(w.end - w.first) + need > w.room) return; // it stays in the ring
        }
        float *to = w.work + (size_t)(w.end - w.first) * chans;
        memset(to, 0, gap * chans * sizeof(float));
        to += gap * chans;
        uint32_t from = (uint32_t)(b.at & (in->size - 1)), whole = in->size - from < b.frames ? in->size - from : b.frames;
        memcpy(to, in->ring + (size_t)from * chans, (size_t)whole * chans * sizeof(float));
        memcpy(to + (size_t)whole * chans, in->ring, (size_t)(b.frames - whole) * chans * sizeof(float));
        w.end += (int64_t)gap;
        w.seen = w.end;
        w.seen_host = b.host;
        w.end += b.frames;
        w.heard = true;
        if (b.lost && w.rolled) daw_log("warn", "record.capture", (int32_t)b.lost, "frames of input were lost and are silent in the take");
        atomic_store_explicit(&in->block_kept, w.block + 1, memory_order_relaxed);
        atomic_store_explicit(&in->kept, b.at + b.frames, memory_order_release);
    }
}

// Converting

// Where in the input the sound of a moment is.
static double place_at(uint64_t host) {
    double ns = host >= w.seen_host ? (double)AudioConvertHostTimeToNanos(host - w.seen_host) : -(double)AudioConvertHostTimeToNanos(w.seen_host - host);
    return (double)w.seen + ns * w.in->rate / 1e9;
}

static double step(void) { return w.in->rate / DAW_SAMPLE_RATE * (1 + w.drift); }

// Finds out how far `at` is from where it should be. One clock leaves no drift, but the output may still
// have paused or changed its delay, which both times calls for a jump.
static void follow(void) {
    uint64_t frame, host;
    if (!engine_take_clock(&frame, &host)) return;
    bool was = w.one_clock;
    w.one_clock = output_shares_clock(w.in->device);
    if (w.one_clock != was) w.sum = w.drift = w.apart = 0;
    double apart = (place_at(host) - (w.at + ((double)frame - (double)w.done) * step())) / w.in->rate;
    if (fabs(apart) > JUMP) {
        if (++w.off < JUMP_PASSES) return;
        w.at += apart * w.in->rate;
        w.off = 0;
        w.apart = 0;
        daw_log("info", "record.align", (int32_t)lround(apart * DAW_SAMPLE_RATE), "frames: the output paused or changed its delay, and the take follows it");
        return;
    }
    w.off = 0;
    double since = (double)(w.done - w.followed) / DAW_SAMPLE_RATE;
    w.followed = w.done;
    if (w.one_clock) return;
    // A loop of about a second: deaf to the jitter of the time stamps, and quick to learn how far the
    // clocks differ, so even a bad pair stays well within a millisecond.
    w.apart += (apart - w.apart) * fmin(1, since / 0.5);
    w.sum += w.apart * since / 8;
    w.drift = fmax(-MOST_DRIFT, fmin(MOST_DRIFT, w.apart + w.sum));
}

static float sample(int64_t at, uint32_t channel) {
    return at < w.first || at >= w.end || channel >= w.in->channels ? 0 : w.work[(size_t)(at - w.first) * w.in->channels + channel];
}

// Converts and writes what there is, up to what has been rendered. False once there is no more for now.
static bool convert(void) {
    if (!w.rolled) {
        uint64_t host = engine_roll_host_time();
        if (host == 0 || !w.heard) return false;
        double at = place_at(host);
        // Reckoned from the block it is in, so there is nothing to extrapolate.
        if (at >= (double)w.end) return false;
        w.at = at;
        w.one_clock = output_shares_clock(w.in->device);
        w.rolled = true;
    }
    uint64_t limit = engine_take_length(), left = limit > w.done ? limit - w.done : 0;
    bool plain = w.one_clock && w.in->rate == DAW_SAMPLE_RATE;
    if (plain) w.at = (double)llround(w.at);
    const Kernel *k = w.in->kernel;
    double by = step();
    double have = plain ? (double)w.end - w.at : floor(((double)w.end - k->taps / 2 - 1 - w.at) / by);
    uint32_t n = have < 1 ? 0 : have < BATCH ? (uint32_t)have : BATCH;
    if (left < n) n = (uint32_t)left;
    if (n == 0) return false;
    float *mix = w.mix;
    if (plain) {
        for (uint32_t i = 0; i < n; i++)
            for (uint32_t s = 0; s < strand_count; s++)
                for (uint32_t c = 0; c < 2; c++) mix[(s * 2 + c) * BATCH + i] = sample((int64_t)w.at + i, strands[s].input[c]);
        w.at += n;
    } else {
        for (uint32_t i = 0; i < n; i++) {
            double at = w.at + i * by, whole = floor(at);
            float weight[MOST_TAPS];
            kernel_weights(k, at - whole, weight);
            int64_t from = (int64_t)whole + 1 - k->taps / 2;
            bool inside = from >= w.first && from + k->taps <= w.end;
            for (uint32_t s = 0; s < strand_count; s++)
                for (uint32_t c = 0; c < strands[s].channels; c++) {
                    float sum = 0;
                    const float *in = inside ? w.work + (size_t)(from - w.first) * w.in->channels + strands[s].input[c] : NULL;
                    for (uint32_t t = 0; t < k->taps; t++) sum += weight[t] * (in ? in[t * w.in->channels] : sample(from + t, strands[s].input[c]));
                    mix[(s * 2 + c) * BATCH + i] = sum;
                }
        }
        w.at += n * by;
    }
    w.done += n;
    for (uint32_t s = 0; s < strand_count; s++) {
        const float *l = mix + s * 2 * BATCH, *r = l + BATCH;
        if (strands[s].channels == 2)
            for (uint32_t i = 0; i < n; i++) w.out[2 * i] = l[i], w.out[2 * i + 1] = r[i];
        write_samples(&strands[s], strands[s].channels == 2 ? w.out : l, n);
    }
    return true;
}

static void *write_on(void *ctx) {
    (void)ctx;
    pthread_setname_np("CrimSound recorder");
    uint64_t saved = 0, quiet = 0, before = 0;
    while (true) {
        bool last = atomic_load(&ending);
        take_in(); // before looking whether the take has begun: what came in earlier cannot belong to it
        if (atomic_load(&go)) {
            while (convert()) {}
            if (w.rolled && !last) follow();
        }
        if (w.done - saved > DAW_SAMPLE_RATE) {
            saved = w.done;
            for (uint32_t s = 0; s < strand_count; s++)
                if (strands[s].status == 0 && (strands[s].status = write_head(&strands[s])) != 0) {
                    daw_log("error", "record.head", strands[s].status, strands[s].path);
                    record_fail(strands[s].status);
                }
        }
        if (last) {
            // The sound of the last frame is still on its way here.
            uint64_t now = AudioConvertHostTimeToNanos(AudioGetCurrentHostTime()) / 1000000, heard = atomic_load(&w.in->head);
            if (heard != before || quiet == 0) quiet = now;
            before = heard;
            if (w.done >= engine_take_length()) break;
            if (atomic_load(&trouble) != 0 || now - quiet > LAST_MS) {
                daw_log("warn", "record.stop", (int32_t)(engine_take_length() - w.done), "frames at the end never came in");
                break;
            }
        }
        usleep(last ? 1000 : 10000);
    }
    return NULL;
}

// Main thread

static void release_input(void) {
    if (!w.in) return;
    atomic_store(&w.in->kept, NOTHING_KEPT);
    free(w.work);
    free(w.mix);
    w.work = w.mix = NULL;
    w.in = NULL;
    atomic_store(&holds_input, false);
}

static void end_writer(void) {
    if (!writing) return;
    atomic_store(&ending, true);
    pthread_join(writer, NULL);
    writing = false;
    release_input();
}

int32_t daw_audio_record_add(uint32_t channel, uint32_t stereo, const uint8_t *path, size_t path_len) {
    if (taking || strand_count == DAW_MAX_TRACKS || path_len >= PATH_MAX || channel + (stereo != 0) >= INPUT_CHANNELS) {
        daw_log("warn", "record.add", taking ? DAW_ERR_BUSY : DAW_ERR_LIMIT, "this track cannot join the take");
        return taking ? DAW_ERR_BUSY : DAW_ERR_LIMIT;
    }
    Strand *s = &strands[strand_count];
    *s = (Strand){.file = -1, .channels = stereo ? 2 : 1, .input = {channel, channel + (stereo != 0)}};
    memcpy(s->path, path, path_len);
    int32_t st = stream_begin(&s->made, s->channels, false);
    if (st == 0 && (s->file = openat(AT_FDCWD, s->path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0644)) < 0) st = errno;
    if (st == 0) st = write_head(s);
    if (st == 0 && lseek(s->file, WAV_HEAD, SEEK_SET) < 0) st = errno;
    if (st == 0) {
        strand_count++;
        return 0;
    }
    daw_log("error", "record.open", st, s->path);
    if (s->file < 0) s->path[0] = 0; // whatever is there is not ours
    drop_strand(s);
    return st;
}

static void drop_all(void) {
    for (uint32_t i = 0; i < strand_count; i++) drop_strand(&strands[i]);
    strand_count = 0;
}

static int32_t ready_input(void) {
    int32_t st = daw_audio_input_open();
    if (st != 0) return st;
    Input *in = input_now();
    for (uint32_t i = 0; i < strand_count; i++)
        if (strands[i].input[1] >= in->channels) return DAW_ERR_NO_CHANNEL;
    for (int ms = 0; atomic_load(&in->head) == 0; ms++) {
        if (ms == FIRST_MS) return DAW_ERR_INPUT_LOST;
        usleep(1000);
    }
    memset(&w, 0, sizeof w);
    w.room = (size_t)(ROOM * in->rate);
    w.work = alloc_touched(w.room * in->channels * sizeof(float));
    w.mix = alloc_touched((size_t)strand_count * 2 * BATCH * sizeof(float));
    w.in = in;
    if (!w.work || !w.mix) return DAW_ERR_NO_MEMORY;
    // From here on the callback leaves alone what the recorder has not taken.
    w.block = atomic_load(&in->block_head);
    atomic_store(&in->block_kept, w.block);
    atomic_store(&in->kept, atomic_load(&in->head));
    return 0;
}

int32_t daw_audio_record_start(uint32_t midi) {
    if (engine_take_open() || taking) {
        daw_log("warn", "record.start", DAW_ERR_BUSY, "already recording");
        return DAW_ERR_BUSY;
    }
    int32_t st = strand_count ? ready_input() : 0;
    atomic_store(&trouble, 0);
    atomic_store(&ending, false);
    atomic_store(&go, false);
    if (st == 0 && strand_count) {
        atomic_store(&holds_input, true);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
        st = pthread_create(&writer, &attr, write_on, NULL);
        pthread_attr_destroy(&attr);
        writing = st == 0;
    }
    if (st != 0) {
        daw_log("warn", "record.start", st, "the take did not begin");
        release_input();
        drop_all();
        return st;
    }
    taking = true;
    if (midi) midi_begin_take();
    engine_begin_take(true);
    atomic_store(&go, true); // only now is the engine's word about this take
    char line[80];
    snprintf(line, sizeof line, "rolling with %u audio track(s)%s", strand_count, midi ? " and MIDI" : "");
    daw_log("info", "record.start", 0, line);
    return 0;
}

void daw_audio_record_stop(DawClip *out) {
    if (midi_take_open()) engine_wait_quiescent(); // the last keys pressed may still be on their way to the audio thread
    daw_audio_stop();
    engine_wait_quiescent(); // now it is known how long the take is
    *out = (DawClip){.start = engine_roll_frame(), .frames = engine_take_length(), .id = -1};
    end_writer();
    for (uint32_t i = 0; i < strand_count; i++) close_file(&strands[i]);
    engine_end_take();
    midi_end_take();
    taking = false;
    daw_log("info", "record.stop", atomic_load(&trouble), "take ended");
}

int32_t daw_audio_record_take(uint32_t ix, DawClip *out) {
    *out = (DawClip){.start = engine_roll_frame(), .id = -1};
    if (taking || ix >= strand_count || !strands[ix].made) return DAW_ERR_LIMIT;
    Strand *s = &strands[ix];
    if (s->frames == 0) {
        int32_t st = s->status ? s->status : DAW_ERR_EMPTY_TAKE;
        daw_log("warn", "record.take", st, "nothing was captured");
        drop_strand(s);
        return st;
    }
    Stream *made = s->made;
    s->made = NULL;
    int32_t st = clips_adopt(s->path, engine_roll_frame(), s->frames, s->channels, made, out);
    return s->status ? s->status : st;
}

void daw_audio_record_clear(void) {
    if (taking) return;
    for (uint32_t i = 0; i < strand_count; i++) {
        if (strands[i].file >= 0) drop_strand(&strands[i]); // of a take that never began
        stream_free(strands[i].made);
        strands[i].made = NULL;
    }
    strand_count = 0;
}

void daw_audio_record_cancel(void) {
    engine_end_take();
    end_writer();
    midi_end_take();
    drop_all();
    taking = false;
    daw_log("info", "record.cancel", 0, "nothing was kept");
}

// The app ends: whatever was captured stays as files.
void record_quit(void) {
    if (!taking) return;
    DawClip span;
    daw_audio_record_stop(&span);
}

uint64_t daw_audio_take_peaks(uint32_t ix, uint64_t first_bin, float *out, size_t cap) {
    if (!taking || ix >= strand_count) return 0;
    pthread_mutex_lock(&waves);
    uint64_t n = strands[ix].made ? stream_new_peaks(strands[ix].made, first_bin, out, cap) : 0;
    pthread_mutex_unlock(&waves);
    return n;
}
