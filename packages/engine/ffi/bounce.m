// Bouncing: a worker thread renders the detached graph in blocks of one size from a silent start, so
// the same session gives the same bytes every time.
#include "sink.h"
#import <Foundation/Foundation.h>
#include "host_time.h"
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <string.h>
#include <unistd.h>

#define SETTLE_FRAMES (uint32_t)engine_rate() // before the range, stopped, for every gliding setting to arrive
#define QUIET 3.1623e-5f              // -90 dBFS
// A tail is over once every file has been quiet for this long, in seconds. An echo may take longer
// to come than that, so it is never less than the longest gap the racks' delays can leave, a little
// room added, nor than the tail a plugin asks for, up to 10 s.
#define LEAST_QUIET 1.0
#define GAP_ROOM 0.25
#define MOST_PLUGIN_QUIET 10.0
#define MOST_TAIL (30ull * engine_rate())
#define FADE_FRAMES ((uint32_t)engine_rate() / 10) // on a tail that is cut off at the longest

typedef struct {
    uint32_t bus;
    bool early;      // before the fader
    char path[1024], raw_path[1024];
    Sink *sink;
    FILE *raw;       // the audio before normalizing
    Line wait;       // brings a stem as late as the full mix
    void *tap, *stats;
    void *ear;       // only when measuring
    uint8_t *blocks;
    uint64_t block_count;
    float *held;     // the silence that may turn out to be the end, interleaved
    float l[CHUNK], r[CHUNK], stereo[2 * CHUNK];
} File;

static File *files[DAW_BUSES];
static uint32_t file_count;
static DawBounceSpec spec;
static double plugin_tail;
static pthread_t worker;
static bool running; // main thread
static DawBounce result;
static _Atomic float progress;
static _Atomic bool cancelled, finished;
// What the last measuring found, by the order in which the buses were added.
static uint8_t *measured[DAW_BUSES];
static uint64_t measured_count;

static void free_files(void) {
    for (uint32_t i = 0; i < file_count; i++) {
        File *f = files[i];
        sink_free(f->sink);
        if (f->raw) {
            fclose(f->raw);
            if (unlink(f->raw_path) != 0) daw_log("warn", "bounce.delete", errno, f->raw_path);
        }
        free(atomic_load(&f->wait.frames));
        free(f->tap);
        free(f->stats);
        free(f->ear);
        free(f->blocks);
        free(f->held);
        free(f);
        files[i] = NULL;
    }
    file_count = 0;
}

static uint64_t most_blocks(void) { return (spec.to - spec.from) / (engine_rate() / 10); }

static void forget_measured(void) {
    for (uint32_t i = 0; i < DAW_BUSES; i++) {
        free(measured[i]);
        measured[i] = NULL;
    }
    measured_count = 0;
}

// Before the files are freed.
static void keep_measured(void) {
    measured_count = file_count ? files[0]->block_count : 0;
    for (uint32_t i = 0; i < file_count; i++) {
        measured[i] = files[i]->blocks;
        files[i]->blocks = NULL;
    }
}

void bounce_silence(bool offline) {
    plugins_reset(offline);
    buses_reset();
    clips_reset();
    midi_reset();
    master_reset();
    delays_reset();
}

// The worker thread

static int32_t emit(File *f, const float *stereo, uint32_t n) {
    if (!f->raw) return sink_write(f->sink, stereo, n);
    if (fwrite(stereo, 2 * sizeof(float), n, f->raw) == n) return 0;
    daw_log("error", "bounce.write", errno, f->raw_path);
    return errno ? errno : EIO;
}

// Measures what is written, too, so the numbers are those of the file.
static int32_t keep(File *f, const float *stereo, uint32_t n) {
    for (uint32_t done = 0; done < n;) {
        uint32_t m = n - done < CHUNK ? n - done : CHUNK;
        float l[CHUNK], r[CHUNK];
        for (uint32_t i = 0; i < m; i++) {
            l[i] = stereo[2 * (done + i)];
            r[i] = stereo[2 * (done + i) + 1];
        }
        LoudnessBlock block;
        if (f->ear) daw_sound_tap(f->ear, engine_rate(), l, m, r, m);
        if (daw_loudness_tap(f->tap, engine_rate(), l, m, r, m, &block)) {
            daw_loudness_add(f->stats, &block);
            if (f->ear && f->block_count < most_blocks()) daw_sound_take(f->ear, engine_rate(), &block, f->blocks + f->block_count++ * master_block_bytes());
        }
        done += m;
    }
    return f->ear ? 0 : emit(f, stereo, n);
}

// Renders a chunk into every file's `stereo`, all of them equally late.
static void render(Clock *c, uint32_t n) {
    Taps taps = {0};
    float l[CHUNK], r[CHUNK];
    for (uint32_t i = 0; i < file_count; i++) {
        if (files[i]->bus == DAW_BUS_MASTER) continue;
        float **to_l = files[i]->early ? taps.early_l : taps.l, **to_r = files[i]->early ? taps.early_r : taps.r;
        to_l[files[i]->bus] = files[i]->l;
        to_r[files[i]->bus] = files[i]->r;
    }
    engine_render_offline(c, &taps, l, r, n);
    const Plan *plan = plan_now();
    for (uint32_t i = 0; i < file_count; i++) {
        File *f = files[i];
        bool mix = f->bus == DAW_BUS_MASTER;
        if (!mix) line_run(&f->wait, plan->total - plan->faders[f->bus], f->l, f->r, n);
        for (uint32_t k = 0; k < n; k++) {
            f->stereo[2 * k] = mix ? l[k] : f->l[k];
            f->stereo[2 * k + 1] = mix ? r[k] : f->r[k];
        }
    }
}

static float loudest(uint32_t from, uint32_t to) {
    float peak = 0;
    for (uint32_t i = 0; i < file_count; i++) peak = fmaxf(peak, clips_abs_peak(files[i]->stereo + 2 * from, 2 * (uint64_t)(to - from)));
    return peak;
}

static int32_t keep_all(uint32_t from, uint32_t n) {
    int32_t st = 0;
    for (uint32_t i = 0; st == 0 && i < file_count; i++) st = keep(files[i], files[i]->stereo + 2 * from, n);
    return st;
}

// Silence is held back until something follows it, and dropped if nothing does.
static int32_t keep_tail(uint32_t from, uint32_t n, uint64_t *held) {
    if (loudest(from, from + n) < QUIET) {
        for (uint32_t i = 0; i < file_count; i++) memcpy(files[i]->held + 2 * *held, files[i]->stereo + 2 * from, 2 * n * sizeof(float));
        *held += n;
        return 0;
    }
    int32_t st = 0;
    for (uint32_t i = 0; st == 0 && i < file_count; i++) st = keep(files[i], files[i]->held, (uint32_t)*held);
    *held = 0;
    return st ? st : keep_all(from, n);
}

static uint64_t quiet_frames(void) {
    double gap = spec.gap_seconds > 0 ? spec.gap_seconds + GAP_ROOM : 0;
    return (uint64_t)(fmax(LEAST_QUIET, fmax(gap, fmin(plugin_tail, MOST_PLUGIN_QUIET))) * engine_rate());
}

static uint64_t most_tail(void) {
    if (spec.tail == DAW_TAIL_AUTO) return MOST_TAIL;
    return spec.tail == DAW_TAIL_FIXED ? (uint64_t)llroundf(spec.tail_seconds * engine_rate()) : 0;
}

static int32_t render_range(uint64_t *written) {
    Clock c = {.pos = spec.from, .was_pos = spec.from, .offline = true};
    for (uint32_t done = 0; done < SETTLE_FRAMES; done += CHUNK) render(&c, CHUNK);

    stream_offline_error();

    // The first frames out are still from before the range.
    const uint64_t late = plan_now()->total, length = spec.to - spec.from, tail = most_tail(), quiet = quiet_frames();
    const double whole = (double)(late + length + (spec.tail == DAW_TAIL_AUTO ? quiet : tail));
    uint64_t rendered = 0, held = 0;
    clock_set(&c, spec.from, true);
    while (rendered < late + length + tail && held < quiet) {
        if (atomic_load(&cancelled)) return DAW_ERR_CANCELLED;
        int32_t unread = stream_offline_error(); // rather no file than one with a hole
        if (unread != 0) return unread;
        uint32_t n = CHUNK;
        if (rendered < length && length - rendered < n) n = (uint32_t)(length - rendered);
        n = engine_chunk(&c, n);
        @autoreleasepool { render(&c, n); }
        uint64_t first = rendered;
        rendered += n;
        if (rendered == length) clock_set(&c, spec.to, false);
        atomic_store(&progress, (float)fmin((double)rendered / whole, 0.99) * (spec.normalize ? 0.8f : 1));
        if (rendered <= late) continue;
        // `at` counts frames of the file.
        uint32_t from = first < late ? (uint32_t)(late - first) : 0;
        uint64_t at = first + from - late;
        int32_t st = 0;
        if (at < length) {
            uint32_t m = length - at < n - from ? (uint32_t)(length - at) : n - from;
            st = keep_all(from, m);
            from += m;
            at += m;
        }
        if (st == 0 && from < n && at < length + tail) {
            uint32_t m = length + tail - at < n - from ? (uint32_t)(length + tail - at) : n - from;
            for (uint32_t k = 0; spec.tail == DAW_TAIL_AUTO && k < m; k++) {
                uint64_t left = length + tail - at - k;
                if (left > FADE_FRAMES) continue;
                for (uint32_t i = 0; i < file_count; i++) {
                    files[i]->stereo[2 * (from + k)] *= (float)(left - 1) / (float)FADE_FRAMES;
                    files[i]->stereo[2 * (from + k) + 1] *= (float)(left - 1) / (float)FADE_FRAMES;
                }
            }
            st = spec.tail == DAW_TAIL_AUTO ? keep_tail(from, m, &held) : keep_all(from, m);
            at += m;
        }
        if (st != 0) return st;
        *written = at - held;
    }
    return 0;
}

// One gain for all files, so stems keep their balance.
static float normal_gain(void) {
    float peak = 0;
    for (uint32_t i = 0; i < file_count; i++) {
        Loudness l;
        daw_loudness_read(files[i]->stats, &l);
        float db = spec.normalize == DAW_NORMALIZE_PEAK ? l.sample_peak : l.true_peak;
        peak = i ? fmaxf(peak, db) : db;
    }
    if (peak <= -119) {
        daw_log("warn", "bounce.normalize", 0, "there is only silence: nothing to bring to a level");
        return 0;
    }
    return spec.target_db - peak;
}

static int32_t read_raw(File *f, float *stereo, size_t *n) {
    *n = fread(stereo, 2 * sizeof(float), CHUNK, f->raw);
    if (*n > 0) return 0;
    daw_log("error", "bounce.read", errno ? errno : EIO, f->raw_path);
    return errno ? errno : EIO;
}

// Sends the full mix through a limiter, and either writes or only measures what comes out.
static int32_t limit_mix(float drive_db, uint64_t frames, bool write, Loudness *out) {
    File *f = files[0];
    void *limiter = calloc(1, master_limiter_bytes());
    if (!limiter) {
        daw_log("error", "bounce.limit", DAW_ERR_NO_MEMORY, "");
        return DAW_ERR_NO_MEMORY;
    }
    memset(f->tap, 0, master_tap_bytes());
    memset(f->stats, 0, master_stats_bytes());
    rewind(f->raw);
    int32_t st = 0;
    const uint64_t late = daw_limiter_to_latency(engine_rate());
    for (uint64_t done = 0; st == 0 && done < frames + late;) {
        if (atomic_load(&cancelled)) st = DAW_ERR_CANCELLED;
        float stereo[2 * CHUNK] = {0}, l[CHUNK], r[CHUNK];
        size_t n = 0;
        if (st == 0 && done < frames) st = read_raw(f, stereo, &n);
        else n = frames + late - done < CHUNK ? (size_t)(frames + late - done) : CHUNK;
        if (st != 0) break;
        for (size_t i = 0; i < n; i++) l[i] = stereo[2 * i], r[i] = stereo[2 * i + 1];
        daw_limiter_to(limiter, drive_db, spec.target_db, engine_rate(), l, n, r, n);
        size_t from = done < late ? (late - done < n ? (size_t)(late - done) : n) : 0;
        for (size_t i = 0; i < n; i++) stereo[2 * i] = l[i], stereo[2 * i + 1] = r[i];
        LoudnessBlock block;
        if (from < n && daw_loudness_tap(f->tap, engine_rate(), l + from, n - from, r + from, n - from, &block)) daw_loudness_add(f->stats, &block);
        if (write && from < n) st = sink_write(f->sink, stereo + 2 * from, (uint32_t)(n - from));
        done += n;
    }
    daw_loudness_end(f->tap, f->stats, engine_rate());
    daw_loudness_read(f->stats, out);
    free(limiter);
    return st;
}

static int32_t write_normal(float gain_db, uint64_t frames, uint32_t first, uint32_t end) {
    float gain = powf(10, gain_db / 20), stereo[2 * CHUNK];
    for (uint32_t i = first; i < end; i++) {
        File *f = files[i];
        rewind(f->raw);
        for (uint64_t done = 0; done < frames;) {
            if (atomic_load(&cancelled)) return DAW_ERR_CANCELLED;
            size_t n;
            int32_t st = read_raw(f, stereo, &n);
            if (st != 0) return st;
            for (size_t k = 0; k < 2 * n; k++) stereo[k] *= gain;
            st = sink_write(f->sink, stereo, (uint32_t)n);
            if (st != 0) return st;
            done += n;
            atomic_store(&progress, 0.8f + 0.19f * ((float)i + (float)done / (float)frames) / (float)file_count);
        }
    }
    return 0;
}

#define LOUD_PASSES 8
#define LOUD_NEAR 0.05f // LU
#define LOUD_MOST 24 // dB into the limiter
#define LOUD_COST 8  // dB into the limiter for one more LU

// Brings the full mix to a loudness. Where that needs more than the peaks leave room for, it goes through a limiter,
// which takes some loudness away again, so it is measured and driven a little harder until it fits. Stems get the plain
// gain, all the same, and less of it if one of them would go over the ceiling.
static int32_t write_loud(uint64_t frames, Loudness *mix, float *gain_db) {
    if (mix->integrated <= -69) {
        daw_log("warn", "bounce.normalize", 0, "there is only silence: nothing to bring to a level");
        return write_normal(0, frames, 0, file_count);
    }
    float gain = spec.target_lufs - mix->integrated, stems = gain;
    for (uint32_t i = 1; i < file_count; i++) {
        Loudness l;
        daw_loudness_read(files[i]->stats, &l);
        stems = fminf(stems, spec.target_db - l.true_peak);
    }
    *gain_db = gain;
    if (mix->true_peak + gain <= spec.target_db) {
        mix->momentary += gain, mix->short_term += gain, mix->integrated += gain, mix->true_peak += gain, mix->sample_peak += gain;
        int32_t st = write_normal(gain, frames, 0, 1);
        return st ? st : write_normal(stems, frames, 1, file_count);
    }
    // The harder it is driven, the less of that arrives as loudness: `cost` is how many dB one LU took at last.
    float drive = gain, cost = 1, before_drive = 0, before = 0;
    int32_t st = 0;
    for (int pass = 0; st == 0 && pass < LOUD_PASSES; pass++) {
        Loudness now;
        st = limit_mix(drive, frames, false, &now);
        float missing = spec.target_lufs - now.integrated;
        if (fabsf(missing) < LOUD_NEAR) break;
        if (pass > 0) cost = fmaxf(fabsf(drive - before_drive) / fmaxf(fabsf(now.integrated - before), 1e-3f), 1);
        // Under so low a peak it gets no louder, only worse.
        if (cost > LOUD_COST || drive + missing * cost > gain + LOUD_MOST) break;
        before_drive = drive, before = now.integrated;
        drive += missing * cost;
        atomic_store(&progress, 0.8f + 0.1f * (float)(pass + 1) / LOUD_PASSES);
    }
    *gain_db = drive;
    if (st == 0) st = limit_mix(drive, frames, true, mix);
    return st ? st : write_normal(stems, frames, 1, file_count);
}

// All files get their names, or none is left behind.
static int32_t commit(void) {
    int32_t st = 0;
    for (uint32_t i = 0; st == 0 && i < file_count; i++) st = sink_finish(files[i]->sink);
    if (st == 0 && atomic_load(&cancelled)) st = DAW_ERR_CANCELLED;
    for (uint32_t i = 0; st == 0 && i < file_count; i++) {
        st = sink_commit(files[i]->sink);
        for (uint32_t k = 0; st != 0 && k < i; k++)
            if (unlink(files[k]->path) != 0) daw_log("warn", "bounce.delete", errno, files[k]->path);
    }
    return st;
}

static void *work(void *ctx) {
    (void)ctx;
    uint64_t begun = AudioGetCurrentHostTime(), frames = 0;
    pool_begin_offline();
    int32_t st = render_range(&frames);
    pool_end_offline();
    float gain = 0;
    for (uint32_t i = 0; i < file_count; i++) daw_loudness_end(files[i]->tap, files[i]->stats, engine_rate());
    Loudness l;
    daw_loudness_read(files[0]->stats, &l);
    if (st == 0 && spec.normalize == DAW_NORMALIZE_LOUDNESS) {
        st = write_loud(frames, &l, &gain);
    } else if (st == 0 && spec.normalize) {
        gain = normal_gain();
        st = write_normal(gain, frames, 0, file_count);
        l.momentary += gain, l.short_term += gain, l.integrated += gain, l.true_peak += gain, l.sample_peak += gain;
    }
    if (st == 0 && spec.format == DAW_MEASURE) keep_measured();
    else if (st == 0) st = commit();
    double took = (double)AudioConvertHostTimeToNanos(AudioGetCurrentHostTime() - begun) / 1e9;
    result = (DawBounce){
        .state = st == 0 ? DAW_BOUNCE_DONE : st == DAW_ERR_CANCELLED ? DAW_BOUNCE_CANCELLED : DAW_BOUNCE_FAILED,
        .status = st, .progress = 1, .files = file_count, .frames = frames, .gain_db = gain,
        .speed = (float)((double)frames / engine_rate() / fmax(took, 1e-6)),
        .momentary = l.momentary, .short_term = l.short_term, .integrated = l.integrated,
        .true_peak = l.true_peak, .sample_peak = l.sample_peak, .correlation = l.correlation,
    };
    free_files();
    atomic_store(&finished, true);
    return NULL;
}

// The main thread

static int32_t prepare(File *f) {
    f->tap = calloc(1, master_tap_bytes());
    f->stats = calloc(1, master_stats_bytes());
    if (spec.tail == DAW_TAIL_AUTO) f->held = malloc((quiet_frames() + CHUNK) * 2 * sizeof(float));
    if (!f->tap || !f->stats || (spec.tail == DAW_TAIL_AUTO && !f->held) || (f->bus != DAW_BUS_MASTER && !line_prepare(&f->wait))) {
        daw_log("error", "bounce.start", DAW_ERR_NO_MEMORY, f->path);
        return DAW_ERR_NO_MEMORY;
    }
    if (spec.format == DAW_MEASURE) {
        f->ear = calloc(1, master_ear_bytes());
        f->blocks = calloc(most_blocks(), master_block_bytes());
        if (f->ear && f->blocks) return 0;
        daw_log("error", "bounce.start", DAW_ERR_NO_MEMORY, "measuring");
        return DAW_ERR_NO_MEMORY;
    }
    if (spec.normalize) {
        if (!sink_temporary(f->raw_path, sizeof f->raw_path, f->path, ".raw.partial")) return kAudio_ParamError;
        f->raw = fopen(f->raw_path, "wb+");
        if (!f->raw) {
            int32_t st = errno;
            daw_log("error", "bounce.start", st, f->raw_path);
            return st;
        }
    }
    return sink_open(&f->sink, f->path, &spec);
}

static int32_t check(void) {
    if (running || engine_take_open()) {
        daw_log("warn", "bounce.start", DAW_ERR_BUSY, "recording or bouncing already");
        return DAW_ERR_BUSY;
    }
    bool sane = file_count > 0 && spec.to > spec.from && spec.format <= DAW_MEASURE && spec.tail <= DAW_TAIL_FIXED && spec.normalize <= DAW_NORMALIZE_LOUDNESS && spec.dither <= DAW_DITHER_SHAPED
                && spec.tail_seconds >= 0 && spec.tail_seconds <= 600 && isfinite(spec.target_db) && isfinite(spec.target_lufs)
                && spec.gap_seconds >= 0 && spec.gap_seconds <= MOST_TAIL / engine_rate();
    if (spec.normalize == DAW_NORMALIZE_LOUDNESS) sane = sane && files[0]->bus == DAW_BUS_MASTER;
    // There is no file to normalize, and a tail is after the bars that were asked for.
    if (spec.format == DAW_MEASURE) sane = sane && spec.tail == DAW_TAIL_NONE && spec.normalize == DAW_KEEP_LEVEL && most_blocks() > 0;
    if (!sane) {
        daw_log("warn", "bounce.start", kAudio_ParamError, "nothing to write, an empty range or unusable settings");
        return kAudio_ParamError;
    }
    uint64_t bytes = (spec.to - spec.from + most_tail()) * 2 * spec.bits / 8;
    if (spec.format == DAW_WAV && bytes > UINT32_MAX - 4096) {
        daw_log("warn", "bounce.start", DAW_ERR_TOO_LONG, "a WAV file ends at 4 GB");
        return DAW_ERR_TOO_LONG;
    }
    return 0;
}

void daw_bounce_clear(void) {
    if (!running) free_files();
}

int32_t daw_bounce_add(uint32_t wanted, const uint8_t *path, size_t path_len) {
    const bool early = wanted & DAW_BEFORE_FADER;
    const uint32_t bus = wanted & ~DAW_BEFORE_FADER;
    if (running || bus >= (early ? DAW_MAX_TRACKS : DAW_BUSES) || file_count == DAW_BUSES || path_len == 0 || path_len >= sizeof files[0]->path) {
        daw_log("warn", "bounce.add", running ? DAW_ERR_BUSY : DAW_ERR_LIMIT, "no such bus, or an unusable path");
        return running ? DAW_ERR_BUSY : DAW_ERR_LIMIT;
    }
    File *f = calloc(1, sizeof *f);
    if (!f) {
        daw_log("error", "bounce.add", DAW_ERR_NO_MEMORY, "");
        return DAW_ERR_NO_MEMORY;
    }
    f->bus = bus;
    f->early = early;
    memcpy(f->path, path, path_len);
    files[file_count++] = f;
    return 0;
}

int32_t daw_bounce_start(const DawBounceSpec *wanted) {
    if (running) return DAW_ERR_BUSY;
    spec = *wanted;
    plugin_tail = plugins_tail();
    forget_measured();
    int32_t st = check();
    for (uint32_t i = 0; st == 0 && i < file_count; i++) st = prepare(files[i]);
    daw_audio_stop();
    if (st == 0 && !engine_detach()) st = DAW_ERR_BUSY;
    if (st != 0) {
        free_files();
        result = (DawBounce){.state = DAW_BOUNCE_FAILED, .status = st};
        return st;
    }
    if (spec.live_plugins) daw_log("info", "bounce.start", 0, "plugins are left in real-time mode");
    bounce_silence(!spec.live_plugins);
    atomic_store(&cancelled, false);
    atomic_store(&finished, false);
    atomic_store(&progress, 0);
    result = (DawBounce){.state = DAW_BOUNCE_RUNNING, .files = file_count};
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8 << 20); // plugins may expect as much as on a main thread
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
    int err = pthread_create(&worker, &attr, work, NULL);
    pthread_attr_destroy(&attr);
    if (err) {
        daw_log("error", "bounce.start", err, "no thread to render on");
        free_files();
        bounce_silence(false);
        engine_attach();
        result = (DawBounce){.state = DAW_BOUNCE_FAILED, .status = err};
        return err;
    }
    running = true;
    app_keep_awake(AWAKE_BOUNCE, true);
    daw_log("info", "bounce.start", 0, "rendering");
    return 0;
}

bool bounce_running(void) { return running; }

void daw_bounce_cancel(void) { atomic_store(&cancelled, true); }

void bounce_poll(void) {
    if (!running || !atomic_load(&finished)) return;
    pthread_join(worker, NULL);
    running = false;
    bounce_silence(false);
    engine_attach();
    app_keep_awake(AWAKE_BOUNCE, false);
    char line[160];
    snprintf(line, sizeof line, "files=%u frames=%llu speed=%.1fx integrated=%.1f LUFS true_peak=%.1f dBTP", result.files, result.frames, result.speed, result.integrated, result.true_peak);
    bool done = result.state == DAW_BOUNCE_DONE;
    daw_log(done || result.state == DAW_BOUNCE_CANCELLED ? "info" : "error", "bounce.end", result.status, done ? line : "no file was kept");
}

void bounce_stop(void) {
    if (!running) {
        free_files();
        return;
    }
    daw_bounce_cancel();
    while (!atomic_load(&finished)) usleep(1000);
    bounce_poll();
}

void daw_bounce_status(DawBounce *out) {
    *out = running ? (DawBounce){.state = DAW_BOUNCE_RUNNING, .progress = atomic_load(&progress)} : result;
}

uint64_t daw_bounce_blocks(uint32_t index, void *out, size_t cap) {
    if (running || index >= DAW_BUSES || !measured[index]) return 0;
    memcpy(out, measured[index], (cap < measured_count ? cap : measured_count) * master_block_bytes());
    return measured_count;
}

uint32_t daw_bounce_has_mp3(void) { return mp3_available(); }
