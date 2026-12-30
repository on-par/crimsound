// Delay compensation. The main thread adds up what racks, plugins and the limiter delay and works out what
// every other path has to wait. The result is an immutable Plan behind one atomic pointer.
#include "internal.h"
#include <stdlib.h>
#include <string.h>

#define LINE_FRAMES 65536 // a power of two
_Static_assert(MAX_DELAY == LINE_FRAMES - CHUNK, "a line holds its delay and the chunk being written");

Line send_lines[DAW_MAX_TRACKS], out_lines[DAW_BUS_MASTER], pad_lines[DAW_BUS_MASTER], wait_lines[DAW_BUS_MASTER], key_lines[DAW_BUSES][DAW_KEYS], past_lines[STAGES][2],
    feed_lines[STAGES][2][DAW_MAX_AUX], hold_lines[STAGES][DAW_MAX_GROUPS], direct_line, dry_lines[DAW_BUSES][DAW_INSERTS];

static const Plan no_delay; // before the first plan, when nothing is rendered
static _Atomic(const Plan *) live = &no_delay;
static struct { uint32_t from, pre; } wishes[DAW_BUSES][DAW_KEYS]; // main thread
static uint8_t chains[DAW_BUSES][DAW_CHAIN]; // main thread, as in Plan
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
static uint32_t wait_in(Line *line, uint32_t frames) {
    if (frames > MAX_DELAY) frames = MAX_DELAY;
    return frames && line_prepare(line) ? frames : 0;
}

static uint32_t most(uint32_t a, uint32_t b) { return a > b ? a : b; }

// What the rack and the plugins of a bus delay in all.
static uint32_t add_slots(Plan *p, uint32_t bus) {
    uint32_t sum = p->racks[bus] = buses_latency(bus);
    for (uint32_t s = 0; s < SLOTS; s++) {
        uint32_t frames = s == DAW_INSTRUMENT_SLOT && bus < DAW_MAX_TRACKS && midi_lateness(bus) ? midi_lateness(bus) : plugins_latency(bus, s);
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

static const uint8_t listeners[DAW_KEYS] = {[DAW_KEY_COMP] = COMP_DEVICE, [DAW_KEY_GATE] = GATE_DEVICE};

// Once the racks and the slots are known: the order of a bus's devices, and what is late by when it listens.
static void put_chain(Plan *p, uint32_t bus) {
    uint32_t sum = 0;
    for (uint32_t i = 0; i < DAW_CHAIN; i++) {
        uint32_t d = chains[bus][i] ? chains[bus][i] - 1u : i;
        p->chain[bus][i] = (uint8_t)(d + 1);
        for (int k = 0; k < DAW_KEYS; k++)
            if (d == listeners[k]) p->leads[bus][k] = sum;
        sum += d >= DAW_RACK_DEVICES ? p->slots[bus][d - DAW_RACK_DEVICES] : d == TUNE_DEVICE ? p->racks[bus] : 0;
    }
}

// How late the audio of a bus is if what it listens to is to be there in time. `own` is how late it is by itself.
static uint32_t arrival(const Plan *p, uint32_t bus, uint32_t own) {
    uint32_t at = own;
    for (int k = 0; k < DAW_KEYS; k++) {
        uint32_t from = p->keys[bus][k].from, late = from ? p->leave[from - 1] : 0;
        if (late > p->leads[bus][k]) at = most(at, late - p->leads[bus][k]);
    }
    return at;
}

// Whether all that a track or a group needs was rendered before it.
static bool ready(const Plan *p, const bool *done, uint32_t bus) {
    for (int k = 0; k < DAW_KEYS; k++)
        if (p->keys[bus][k].from && !done[p->keys[bus][k].from - 1]) return false;
    for (uint32_t t = 0; bus >= DAW_BUS_GROUP && t < DAW_MAX_TRACKS; t++)
        if (!done[t] && buses_through(t) == bus - DAW_BUS_GROUP + 1) return false;
    return true;
}

// Appends those of `count` buses from `first` that are ready, until none is.
static uint32_t append(Plan *p, bool *done, uint32_t *at, uint32_t first, uint32_t count) {
    uint32_t was = *at;
    for (bool more = true; more;) {
        more = false;
        for (uint32_t b = first; b < first + count; b++) {
            if (done[b] || !ready(p, done, b)) continue;
            done[b] = more = true;
            p->order[(*at)++] = b;
        }
    }
    return *at - was;
}

// Puts tracks and groups in stages. False if some wait for themselves; then nothing after the last stage is in order.
static bool put_in_order(Plan *p, bool *done) {
    uint32_t at = 0;
    memset(done, 0, DAW_BUSES * sizeof *done);
    // There are never more stages: each but the first follows one with a group.
    for (p->stage_count = 0; at < STRIPS; p->stage_count++) {
        uint32_t was = at;
        Stage s = {.tracks = append(p, done, &at, 0, DAW_MAX_TRACKS), .groups = append(p, done, &at, DAW_BUS_GROUP, DAW_MAX_GROUPS)};
        if (at == was) return false;
        p->stages[p->stage_count] = s;
    }
    return true;
}

// The same without the sidechains of what waits for itself.
static void order(Plan *p) {
    bool done[DAW_BUSES];
    while (!put_in_order(p, done)) {
        uint32_t b = 0;
        while ((b >= DAW_BUS_AUX && b < DAW_BUS_GROUP) || done[b] || (!p->keys[b][0].from && !p->keys[b][1].from)) b++;
        memset(p->keys[b], 0, sizeof p->keys[b]);
    }
}

void plan_update(void) {
    static uint32_t warned;
    Plan next = {0};
    uint32_t rest[DAW_BUSES], returns = 0;
    for (uint32_t b = 0; b < DAW_BUSES; b++) {
        // What an instrument delays comes before the rack.
        rest[b] = add_slots(&next, b) - next.slots[b][DAW_INSTRUMENT_SLOT];
        put_chain(&next, b);
        for (int k = 0; k < DAW_KEYS; k++) next.keys[b][k] = (Key){wishes[b][k].from, wishes[b][k].from ? wishes[b][k].pre : 0, 0};
    }
    order(&next);
    uint32_t at = 0, late = 0;
    for (uint32_t i = 0; i < next.stage_count; i++) {
        Stage *s = &next.stages[i];
        const uint32_t *tracks = next.order + at, *groups = tracks + s->tracks;
        at += s->tracks + s->groups;
        s->at_tracks = late;
        for (uint32_t k = 0; k < s->tracks; k++) {
            uint32_t t = tracks[k], own = next.slots[t][DAW_INSTRUMENT_SLOT];
            next.waits[t] = wait_in(&wait_lines[t], arrival(&next, t, own) - own);
            next.arrive[t] = own + next.waits[t];
            next.leave[t] = next.arrive[t] + rest[t];
            s->at_tracks = most(s->at_tracks, next.leave[t]);
        }
        for (uint32_t k = 0; k < s->tracks; k++) {
            next.pads[tracks[k]] = wait_in(&pad_lines[tracks[k]], s->at_tracks - next.leave[tracks[k]]);
            next.faders[tracks[k]] = s->at_tracks;
        }
        s->at_groups = s->at_tracks;
        for (uint32_t k = 0; k < s->groups; k++) {
            uint32_t g = groups[k];
            next.waits[g] = wait_in(&wait_lines[g], arrival(&next, g, s->at_tracks) - s->at_tracks);
            next.arrive[g] = s->at_tracks + next.waits[g];
            next.leave[g] = next.arrive[g] + rest[g];
            s->at_groups = most(s->at_groups, next.leave[g]);
        }
        for (uint32_t k = 0; k < s->groups; k++) {
            next.pads[groups[k]] = wait_in(&pad_lines[groups[k]], s->at_groups - next.leave[groups[k]]);
            next.faders[groups[k]] = s->at_groups;
        }
        s->hop = wait_in(&past_lines[i][0], s->at_tracks - late);
        s->gather = wait_in(&past_lines[i][1], s->at_groups - s->at_tracks);
        // The first stage begins with nothing mixed.
        if (i == 0) s->hop = 0;
        for (uint32_t a = 0; a < DAW_MAX_AUX; a++) wait_in(&feed_lines[i][0][a], s->hop), wait_in(&feed_lines[i][1][a], s->gather);
        for (uint32_t g = 0; i > 0 && g < DAW_MAX_GROUPS; g++) wait_in(&hold_lines[i][g], s->at_tracks - next.stages[i - 1].at_tracks);
        late = s->at_groups;
    }
    for (uint32_t a = DAW_BUS_AUX; a < DAW_BUS_GROUP; a++) {
        next.arrive[a] = late;
        next.leave[a] = late + rest[a];
        returns = most(returns, rest[a]);
    }
    for (uint32_t a = DAW_BUS_AUX; a < DAW_BUS_GROUP; a++) next.pads[a] = wait_in(&pad_lines[a], returns - rest[a]);
    next.direct = wait_in(&direct_line, returns);
    next.groups = late;
    next.returns = late + returns;
    next.master = next.returns + rest[DAW_BUS_MASTER];
    next.total = next.master + master_latency();
    for (uint32_t a = DAW_BUS_AUX; a < DAW_BUS_GROUP; a++) next.faders[a] = next.returns;
    next.arrive[DAW_BUS_MASTER] = next.returns;
    next.leave[DAW_BUS_MASTER] = next.faders[DAW_BUS_MASTER] = next.master;
    // One that went there before keeps its wait, so that it fades out where it was.
    for (uint32_t b = 0; b < DAW_BUS_MASTER; b++)
        if (buses_goes_out(b) || atomic_load(&out_lines[b].frames)) next.outs[b] = wait_in(&out_lines[b], next.total - next.faders[b]);
    for (uint32_t b = 0; b < DAW_BUSES; b++) {
        for (int k = 0; k < DAW_KEYS; k++) {
            Key *key = &next.keys[b][k];
            if (!key->from) continue;
            next.taps[key->from - 1] |= key->pre ? TAP_PRE : TAP_POST;
            uint32_t there = next.arrive[b] + next.leads[b][k], ripe = next.leave[key->from - 1];
            key->wait = wait_in(&key_lines[b][k], there > ripe ? there - ripe : 0);
        }
    }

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

void daw_audio_set_key(uint32_t bus, uint32_t key, uint32_t source, uint32_t pre) {
    bool none = source == DAW_NO_KEY, strip = source < DAW_MAX_TRACKS || (source >= DAW_BUS_GROUP && source < DAW_BUS_MASTER);
    if (bus >= DAW_BUSES || key >= DAW_KEYS || (!none && (!strip || source == bus))) {
        daw_log("warn", "key.set", DAW_ERR_LIMIT, "no such bus, or one that cannot be listened to");
        return;
    }
    uint32_t from = none ? 0 : source + 1;
    if (wishes[bus][key].from == from && wishes[bus][key].pre == (pre != 0)) return;
    wishes[bus][key].from = from;
    wishes[bus][key].pre = pre != 0;
    plan_update();
    if (from && plan_now()->keys[bus][key].from != from) daw_log("warn", "key.set", (int32_t)bus, "what it listens to waits for the bus itself: left out");
}

void daw_audio_set_chain(uint32_t bus, const uint32_t *devices, size_t count) {
    if (bus >= DAW_BUSES) {
        daw_log("warn", "chain.set", DAW_ERR_LIMIT, "no such bus");
        return;
    }
    uint8_t want[DAW_CHAIN];
    bool in[DAW_CHAIN] = {0};
    uint32_t n = 0;
    for (size_t i = 0; i < count; i++)
        if (devices[i] < DAW_CHAIN && !in[devices[i]]) in[devices[i]] = true, want[n++] = (uint8_t)(devices[i] + 1);
    for (uint32_t d = 0; d < DAW_CHAIN; d++)
        if (!in[d]) want[n++] = (uint8_t)(d + 1);
    if (memcmp(chains[bus], want, sizeof want) == 0) return;
    memcpy(chains[bus], want, sizeof want);
    plan_update();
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
    for (uint32_t b = 0; b < DAW_BUS_MASTER; b++) line_reset(&out_lines[b], p->outs[b]);
    for (uint32_t b = 0; b < DAW_BUS_MASTER; b++) line_reset(&wait_lines[b], p->waits[b]);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) line_reset(&send_lines[t], p->faders[t] < MAX_DELAY ? p->faders[t] : MAX_DELAY);
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (int k = 0; k < DAW_KEYS; k++) line_reset(&key_lines[b][k], p->keys[b][k].wait);
    for (uint32_t i = 0; i < STAGES; i++) {
        const Stage *s = &p->stages[i];
        line_reset(&past_lines[i][0], s->hop);
        line_reset(&past_lines[i][1], s->gather);
        for (uint32_t a = 0; a < DAW_MAX_AUX; a++) line_reset(&feed_lines[i][0][a], s->hop), line_reset(&feed_lines[i][1][a], s->gather);
        for (uint32_t g = 0; g < DAW_MAX_GROUPS; g++) line_reset(&hold_lines[i][g], i ? s->at_tracks - p->stages[i - 1].at_tracks : 0);
    }
    line_reset(&direct_line, p->direct);
    for (uint32_t b = 0; b < DAW_BUSES; b++)
        for (uint32_t s = 0; s < DAW_INSERTS; s++) line_reset(&dry_lines[b][s], p->slots[b][s]);
}

static void lines_free(Line *lines, size_t count) {
    for (size_t i = 0; i < count; i++) free(atomic_exchange(&lines[i].frames, NULL));
}

void delays_free(void) {
#define FREE_ALL(lines) lines_free((Line *)(lines), sizeof(lines) / sizeof(Line))
    FREE_ALL(pad_lines);
    FREE_ALL(send_lines);
    FREE_ALL(out_lines);
    FREE_ALL(wait_lines);
    FREE_ALL(key_lines);
    FREE_ALL(past_lines);
    FREE_ALL(feed_lines);
    FREE_ALL(hold_lines);
    FREE_ALL(dry_lines);
#undef FREE_ALL
    lines_free(&direct_line, 1);
    memset(wishes, 0, sizeof wishes);
    memset(chains, 0, sizeof chains);
    const Plan *last = atomic_exchange(&live, &no_delay);
    if (last != &no_delay) free((void *)last);
    while (retired) {
        Plan *old = retired;
        retired = old->next_retired;
        free(old);
    }
}
