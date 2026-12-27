// Delay compensation. The main thread adds up what racks, plugins and the limiter delay and works out what
// every other path has to wait. The result is an immutable Plan behind one atomic pointer.
#include "internal.h"
#include <stdlib.h>
#include <string.h>

#define LINE_FRAMES 65536 // a power of two
_Static_assert(MAX_DELAY == LINE_FRAMES - CHUNK, "a line holds its delay and the chunk being written");

Line pad_lines[DAW_BUS_MASTER], past_line, feed_lines[DAW_MAX_AUX], direct_line, dry_lines[DAW_BUSES][DAW_INSERTS];

static const Plan no_delay;
static _Atomic(const Plan *) live = &no_delay;
static Plan *retired;

const Plan *plan_now(void) { return atomic_load_explicit(&live, memory_order_acquire); }

bool line_prepare(Line *line) {
    if (atomic_load(&line->frames)) return true;
    float *fresh = alloc_touched(LINE_FRAMES * 2 * sizeof(float));
    if (!fresh) {
        daw_log("error", "delay.line", DAW_ERR_NO_MEMORY, "no room to compensate a delay");
        return false;
    }
    atomic_store_explicit(&line->frames, fresh, memory_order_release);
    return true;
}

void line_run(Line *line, uint32_t delay, float *l, float *r, uint32_t n) {
    float *ring = atomic_load_explicit(&line->frames, memory_order_acquire);
    if (!ring) return;
    const uint32_t mask = LINE_FRAMES - 1;
    uint32_t at = line->at, was = line->delay;
    for (uint32_t i = 0; i < n; i++) {
        ring[2 * ((at + i) & mask)] = l[i];
        ring[2 * ((at + i) & mask) + 1] = r[i];
    }
    line->at = (at + n) & mask;
    line->delay = delay;
    if (delay == 0 && was == 0) return;
    for (uint32_t i = 0; i < n; i++) {
        const float *now = &ring[2 * ((at + i - delay) & mask)];
        l[i] = now[0];
        r[i] = now[1];
    }
    if (delay == was) return;
    for (uint32_t i = 0; i < n; i++) {
        const float *old = &ring[2 * ((at + i - was) & mask)];
        float gone = 1 - (float)(i + 1) / (float)n;
        l[i] += (old[0] - l[i]) * gone;
        r[i] += (old[1] - r[i]) * gone;
    }
}

// A line that gets no memory leaves its path uncompensated instead of silent.
static uint32_t wait_in(Line *line, uint32_t frames) { return frames && line_prepare(line) ? frames : 0; }

static uint32_t most(uint32_t a, uint32_t b) { return a > b ? a : b; }

// What the rack and the plugins of a bus delay in all.
static uint32_t add_slots(Plan *p, uint32_t bus) {
    uint32_t sum = p->racks[bus] = buses_latency(bus);
    for (uint32_t s = 0; s < SLOTS; s++) {
        uint32_t frames = plugins_latency(bus, s);
        // Checked as a sum, since each line has to hold the difference between two paths.
        if (frames > MAX_DELAY - sum) {
            daw_log("warn", "delay.plan", (int32_t)frames, "a plugin delays more than can be compensated: the rest is ignored");
            frames = MAX_DELAY - sum;
        }
        if (s < DAW_INSERTS) wait_in(&dry_lines[bus][s], frames);
        sum += p->slots[bus][s] = frames;
    }
    return sum;
}

void plan_update(void) {
    static uint32_t warned;
    Plan next = {0};
    uint32_t own[DAW_BUSES], groups = 0, returns = 0;
    for (uint32_t b = 0; b < DAW_BUSES; b++) own[b] = add_slots(&next, b);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) next.tracks = most(next.tracks, own[t]);
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) returns = most(returns, own[DAW_BUS_AUX + a]);
    for (uint32_t g = 0; g < DAW_MAX_GROUPS; g++) groups = most(groups, own[DAW_BUS_GROUP + g]);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) next.pads[t] = wait_in(&pad_lines[t], next.tracks - own[t]);
    for (uint32_t b = DAW_BUS_AUX; b < DAW_BUS_GROUP; b++) next.pads[b] = wait_in(&pad_lines[b], returns - own[b]);
    for (uint32_t b = DAW_BUS_GROUP; b < DAW_BUS_MASTER; b++) next.pads[b] = wait_in(&pad_lines[b], groups - own[b]);
    next.gather = wait_in(&past_line, groups);
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) wait_in(&feed_lines[a], groups);
    next.direct = wait_in(&direct_line, returns);
    next.groups = next.tracks + groups;
    next.returns = next.groups + returns;
    next.master = next.returns + own[DAW_BUS_MASTER];
    next.total = next.master + master_latency();

    const Plan *old = atomic_load(&live);
    // Everything before `racks` is bookkeeping.
    size_t from = offsetof(Plan, racks);
    if (memcmp((const char *)old + from, (const char *)&next + from, sizeof next - from) == 0) return;
    Plan *fresh = malloc(sizeof *fresh);
    if (!fresh) {
        if (!warned++) daw_log("error", "delay.plan", DAW_ERR_NO_MEMORY, "delays are compensated as before");
        return;
    }
    warned = 0;
    *fresh = next;
    atomic_store_explicit(&live, fresh, memory_order_release);
    if (old != &no_delay) {
        Plan *gone = (Plan *)old;
        gone->retired_at = engine_epoch();
        gone->next_retired = retired;
        retired = gone;
    }
    daw_log("info", "delay.plan", (int32_t)next.total, "frames from the playhead to the output");
}

void plan_poll(void) {
    uint64_t epoch = engine_epoch();
    for (Plan **at = &retired; *at;) {
        Plan *old = *at;
        if (epoch < old->retired_at + 2) {
            at = &old->next_retired;
            continue;
        }
        *at = old->next_retired;
        free(old);
    }
}

static void line_reset(Line *line, uint32_t delay) {
    float *ring = atomic_load(&line->frames);
    if (ring) memset(ring, 0, LINE_FRAMES * 2 * sizeof(float));
    line->at = 0;
    line->delay = delay;
}

void delays_reset(void) {
    const Plan *p = atomic_load(&live);
    for (uint32_t b = 0; b < DAW_BUS_MASTER; b++) line_reset(&pad_lines[b], p->pads[b]);
    line_reset(&past_line, p->gather);
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) line_reset(&feed_lines[a], p->gather);
    line_reset(&direct_line, p->direct);
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < DAW_INSERTS; s++) line_reset(&dry_lines[b][s], p->slots[b][s]);
}

void delays_free(void) {
    for (uint32_t b = 0; b < DAW_BUS_MASTER; b++) free(atomic_exchange(&pad_lines[b].frames, NULL));
    free(atomic_exchange(&past_line.frames, NULL));
    for (uint32_t a = 0; a < DAW_MAX_AUX; a++) free(atomic_exchange(&feed_lines[a].frames, NULL));
    free(atomic_exchange(&direct_line.frames, NULL));
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < DAW_INSERTS; s++) free(atomic_exchange(&dry_lines[b][s].frames, NULL));
    const Plan *last = atomic_exchange(&live, &no_delay);
    if (last != &no_delay) free((void *)last);
    while (retired) {
        Plan *old = retired;
        retired = old->next_retired;
        free(old);
    }
}
