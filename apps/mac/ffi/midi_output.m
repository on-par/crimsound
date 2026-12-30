// MIDI out: what the engine has for hardware goes from the audio thread through a ring to a thread that hands it to CoreMIDI,
// each message with the time it is to leave. That thread knows what every track holds down on which device, so that whatever
// becomes of the track, the device or the engine, the notes end.
#include "mac.h"
#include "midi_ports.h"
#include <CoreAudio/HostTime.h>
#include <mach/mach_init.h>
#include <mach/semaphore.h>
#include <mach/task.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <unistd.h>

#define RING 8192 // a power of two
#define PORTS 128 // names that automation or the app itself has sent to
#define NO_LANES 0x100 // beside the place of one of them: its switch for tracks is off
#define ENDS 0    // as a status: the track, or every one, lets go of all it holds
#define STUCK_MS 500 // without a block rendered, after which nothing will end the notes but us
#define LOOK_MS 100
enum { STOP = 0xfc, START = 0xfa, GO_ON = 0xfb, SONG_PLACE = 0xf2 };

typedef struct {
    uint64_t at;
    uint32_t track;
    uint8_t status, a, b;
} Message;

// What the engine sends, and what the main thread does, each with one writer. A track from DAW_MAX_TRACKS on is a port, by
// its number.
typedef struct {
    Message messages[RING];
    _Atomic uint32_t head, tail;
} Queue;
static Queue engine_queue, app_queue;
static _Atomic bool lost, asleep, quits;
static semaphore_t sem;
static pthread_t thread;
static bool runs;

// Written by the main thread. A destination keeps its place while it is connected. A route is a place from 1 and a channel
// from 0, or 0 for none.
static _Atomic MIDIEndpointRef places[DAW_MIDI_DEVICES];
static _Atomic uint32_t routes[DAW_MAX_TRACKS];
static _Atomic uint64_t clocked; // the places that get the clock
static _Atomic uint32_t ports[PORTS]; // a port's place from 1, or 0 while it is not there
static NSString *names[DAW_MIDI_DEVICES], *port_names[PORTS]; // the second are kept for good, as numbers are given out
static uint32_t port_count;
static struct { NSString *to; uint32_t channel; } wishes[DAW_MAX_TRACKS];
static NSArray<NSString *> *clock_names, *unplayed; // that get the clock, and whose switch for tracks is off
static MIDIPortRef port;

// The sending thread's own.
static const uint8_t resting[] = {64, 66, 67, 1}; // controllers that go back to 0; behind them the pressure and the bend
enum { PRESSED = 4, BENT };
static struct {
    uint32_t route; // where it was last sent anything
    uint64_t last;  // when, so that nothing overtakes what came before it
    uint64_t keys[2];
    uint8_t moved;
} lanes[DAW_MAX_TRACKS];
static struct { uint64_t to, last; bool ticks; } ticker;
static uint64_t seen_epoch, seen_at;

// For the tests: there is no CoreMIDI, and what would be sent is kept.
static bool tested;
static DawSent sent[4096];
static uint32_t sent_count;

static void wake(void) {
    if (atomic_exchange(&asleep, false)) semaphore_signal(sem);
}

static bool put(Queue *q, Message m) {
    uint32_t at = atomic_load_explicit(&q->head, memory_order_relaxed);
    bool fits = at - atomic_load_explicit(&q->tail, memory_order_acquire) < RING;
    if (fits) {
        q->messages[at % RING] = m;
        atomic_store_explicit(&q->head, at + 1, memory_order_release);
    }
    return fits;
}

static void push(Message m) {
    if (!put(&engine_queue, m)) atomic_store(&lost, true);
    wake();
}

void midi_out_send(uint32_t track, uint64_t host_time, uint8_t status, uint8_t a, uint8_t b) {
    bool heard = track == DAW_LIVE ? atomic_load_explicit(&clocked, memory_order_relaxed) != 0 : atomic_load_explicit(&routes[track], memory_order_relaxed) != 0;
    if (heard) push((Message){host_time, track, status, a, b});
}

void midi_out_control(uint32_t number, uint64_t host_time, uint8_t status, uint8_t a, uint8_t value) {
    uint32_t at = number && number <= PORTS ? atomic_load_explicit(&ports[number - 1], memory_order_relaxed) : 0;
    if (at && !(at & NO_LANES)) push((Message){host_time, DAW_MAX_TRACKS + number, status, a, value});
}

void midi_out_rest(uint32_t track) { push((Message){0, track, ENDS, 0, 0}); }

static void deliver(uint32_t place, uint64_t at, uint8_t status, uint8_t a, uint8_t b) {
    MIDIEndpointRef to = atomic_load(&places[place]);
    if (!to) return;
    uint32_t len = status == SONG_PLACE ? 3 : status >= 0xf0 ? 1 : (status & 0xf0) == 0xc0 || (status & 0xf0) == 0xd0 ? 2 : 3;
    if (tested) {
        if (sent_count < sizeof sent / sizeof *sent) sent[sent_count++] = (DawSent){at, place, status, a, b, 0};
        return;
    }
    MIDIPacketList list;
    const Byte bytes[] = {status, a, b};
    MIDIPacketListAdd(&list, sizeof list, MIDIPacketListInit(&list), at, len, bytes);
    // An error only says that the device has just gone.
    MIDISend(port, to, &list);
}

static void lane_send(uint32_t track, uint64_t at, uint8_t kind, uint8_t a, uint8_t b) {
    uint32_t route = lanes[track].route;
    if (!route) return;
    if (at <= lanes[track].last) at = lanes[track].last + 1;
    lanes[track].last = at;
    deliver((route >> 8) - 1, at, kind | (route & 15), a, b);
}

static void end_lane(uint32_t track) {
    uint64_t now = AudioGetCurrentHostTime();
    for (uint32_t p = 0; p < 128; p++)
        if (lanes[track].keys[p >> 6] >> (p & 63) & 1) lane_send(track, now, 0x80, (uint8_t)p, 0);
    for (uint32_t i = 0; i < sizeof resting; i++)
        if (lanes[track].moved >> i & 1) lane_send(track, now, 0xb0, resting[i], 0);
    if (lanes[track].moved >> PRESSED & 1) lane_send(track, now, 0xd0, 0, 0);
    if (lanes[track].moved >> BENT & 1) lane_send(track, now, 0xe0, 0, 64);
    lanes[track].keys[0] = lanes[track].keys[1] = lanes[track].moved = 0;
}

static void tick(uint64_t to, uint64_t at, uint8_t status, uint8_t a, uint8_t b) {
    if (at <= ticker.last) at = ticker.last + 1;
    ticker.last = at;
    for (; to; to &= to - 1) deliver((uint32_t)__builtin_ctzll(to), at, status, a, b);
}

static void end_clock(void) {
    if (ticker.ticks) tick(ticker.to, AudioGetCurrentHostTime(), STOP, 0, 0);
    ticker.ticks = false;
}

static void end_all(void) {
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) end_lane(t);
    end_clock();
}

// Follows what the main thread has changed. Notes end where they began.
static void follow(void) {
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        uint32_t route = atomic_load(&routes[t]);
        if (route == lanes[t].route) continue;
        end_lane(t);
        lanes[t].route = route;
    }
    uint64_t to = atomic_load(&clocked), gone = ticker.to & ~to;
    if (gone && ticker.ticks) tick(gone, AudioGetCurrentHostTime(), STOP, 0, 0);
    ticker.to = to;
    if (!to) ticker.ticks = false;
}

static void handle(const Message *m) {
    if (m->status == ENDS) {
        if (m->track == DAW_LIVE) end_all();
        else end_lane(m->track);
        return;
    }
    if (m->track == DAW_LIVE) {
        if (m->status == START || m->status == GO_ON) ticker.ticks = true;
        // One that joined in while the song ran waits for the next start, as all do.
        if (m->status != STOP || ticker.ticks) tick(ticker.to, m->at, m->status, m->a, m->b);
        if (m->status == STOP) ticker.ticks = false;
        return;
    }
    if (m->track > DAW_MAX_TRACKS) {
        uint32_t at = atomic_load(&ports[m->track - DAW_MAX_TRACKS - 1]) & ~NO_LANES;
        if (at) deliver(at - 1, m->at, m->status, m->a, m->b);
        return;
    }
    uint8_t kind = m->status & 0xf0;
    uint64_t *keys = &lanes[m->track].keys[m->a >> 6 & 1], bit = 1ull << (m->a & 63);
    if (kind == 0x90 && m->b) *keys |= bit;
    else if (kind == 0x80 || kind == 0x90) *keys &= ~bit;
    for (uint32_t i = 0; kind == 0xb0 && i < sizeof resting; i++)
        if (resting[i] == m->a) lanes[m->track].moved |= 1u << i;
    if (kind == 0xd0) lanes[m->track].moved |= 1u << PRESSED;
    if (kind == 0xe0) lanes[m->track].moved |= 1u << BENT;
    lane_send(m->track, m->at, kind, m->a, m->b);
}

static bool holds(void) {
    if (ticker.ticks) return true;
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++)
        if (lanes[t].keys[0] | lanes[t].keys[1] | lanes[t].moved) return true;
    return false;
}

static void take_all(Queue *q) {
    uint32_t at = atomic_load_explicit(&q->tail, memory_order_relaxed);
    for (; at != atomic_load_explicit(&q->head, memory_order_acquire); at++) {
        handle(&q->messages[at % RING]);
        atomic_store_explicit(&q->tail, at + 1, memory_order_release);
    }
}

static bool has_any(Queue *q) { return atomic_load(&q->head) != atomic_load(&q->tail); }

static void turn(void) {
    follow();
    take_all(&engine_queue);
    take_all(&app_queue);
    if (atomic_exchange(&lost, false)) {
        end_all();
        daw_log("warn", "midi.out", DAW_ERR_LIMIT, "messages for hardware were lost: all of its notes were ended");
    }
    uint64_t now = AudioGetCurrentHostTime(), epoch = engine_epoch();
    if (epoch != seen_epoch) {
        seen_epoch = epoch;
        seen_at = now;
    } else if (!tested && now - seen_at > AudioConvertNanosToHostTime(STUCK_MS * 1000000ull) && holds()) {
        end_all(); // the output device is gone, or somebody renders to a file
    }
}

static bool waiting(void) { return has_any(&engine_queue) || has_any(&app_queue) || atomic_load(&lost) || atomic_load(&quits); }

static void *work(void *ctx) {
    (void)ctx;
    pthread_setname_np("CrimSound MIDI out");
    while (!atomic_load(&quits)) {
        @autoreleasepool { turn(); }
        // Said first and looked at once more after that, so that nothing comes unseen in between.
        atomic_store(&asleep, true);
        if (waiting() && atomic_exchange(&asleep, false)) continue;
        if (holds()) {
            semaphore_timedwait(sem, (mach_timespec_t){0, LOOK_MS * 1000000});
            atomic_store(&asleep, false);
        } else semaphore_wait(sem);
    }
    turn();
    end_all();
    // What is still to leave would go down with the port.
    uint64_t last = ticker.last, now = AudioGetCurrentHostTime();
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) last = lanes[t].last > last ? lanes[t].last : last;
    uint64_t ms = last > now ? AudioConvertHostTimeToNanos(last - now) / 1000000 + 5 : 0;
    usleep((useconds_t)(ms < STUCK_MS ? ms : STUCK_MS) * 1000);
    return NULL;
}

// The main thread from here on.

static uint32_t place_named(NSString *name) {
    uint32_t i = 0;
    while (i < DAW_MIDI_DEVICES && !(name && atomic_load(&places[i]) && [names[i] isEqualToString:name])) i++;
    return i;
}

static void apply_route(uint32_t track) {
    uint32_t at = [unplayed containsObject:wishes[track].to ?: @""] ? DAW_MIDI_DEVICES : place_named(wishes[track].to);
    atomic_store(&routes[track], at < DAW_MIDI_DEVICES ? (at + 1) << 8 | (wishes[track].channel - 1) : 0);
}

static void apply_port(uint32_t i) {
    uint32_t at = place_named(port_names[i]);
    atomic_store(&ports[i], at < DAW_MIDI_DEVICES ? (at + 1) | ([unplayed containsObject:port_names[i]] ? NO_LANES : 0) : 0);
}

static void apply_all(void) {
    uint64_t to = 0;
    for (NSString *name in clock_names) {
        uint32_t at = place_named(name);
        if (at < DAW_MIDI_DEVICES) to |= 1ull << at;
    }
    atomic_store(&clocked, to);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) apply_route(t);
    for (uint32_t i = 0; i < port_count; i++) apply_port(i);
    autos_tell(); // to one that has just come, or been switched on
    wake();
}

void midi_out_setup(void) {
    if (!port) return;
    ItemCount count = MIDIGetNumberOfDestinations();
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        MIDIEndpointRef own = atomic_load(&places[i]);
        bool there = own && own == midi_ports_feed();
        for (ItemCount k = 0; own && k < count; k++) there = there || MIDIGetDestination(k) == own;
        if (own && !there) {
            daw_log("info", "midi.out_gone", 0, names[i].UTF8String);
            atomic_store(&places[i], 0);
            names[i] = nil;
        }
    }
    for (ItemCount k = 0; k <= count; k++) {
        MIDIEndpointRef to = k < count ? MIDIGetDestination(k) : midi_ports_feed();
        if (to && midi_ports_hides(to)) continue;
        uint32_t i = 0, vacant = DAW_MIDI_DEVICES;
        for (; to && i < DAW_MIDI_DEVICES && atomic_load(&places[i]) != to; i++)
            if (!atomic_load(&places[i]) && vacant == DAW_MIDI_DEVICES) vacant = i;
        if (!to || i < DAW_MIDI_DEVICES) continue;
        if (vacant == DAW_MIDI_DEVICES) {
            daw_log("warn", "midi.out", (int32_t)count, "more destinations than can be played");
            break;
        }
        names[vacant] = midi_endpoint_name(to);
        atomic_store(&places[vacant], to);
        daw_log("info", "midi.out_found", 0, names[vacant].UTF8String);
    }
    apply_all();
}

void midi_out_start(MIDIClientRef client) {
    OSStatus st = MIDIOutputPortCreate(client, CFSTR("Output"), &port);
    if (st == noErr && !sem) st = semaphore_create(mach_task_self(), &sem, SYNC_POLICY_FIFO, 0);
    if (st == noErr) {
        atomic_store(&quits, false);
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
        st = pthread_create(&thread, &attr, work, NULL);
        pthread_attr_destroy(&attr);
        runs = st == 0;
    }
    if (st != noErr) {
        port = 0;
        daw_log("warn", "midi.out", st, "no hardware can be played");
    }
}

void midi_out_stop(void) {
    if (runs) {
        atomic_store(&quits, true);
        wake();
        pthread_join(thread, NULL);
    }
    runs = false;
    port = 0; // goes with its client
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        atomic_store(&places[i], 0);
        names[i] = nil;
    }
}

void daw_midi_set_out(uint32_t track, const uint8_t *to, size_t len, uint32_t channel) {
    @autoreleasepool {
        if (track >= DAW_MAX_TRACKS || channel < 1 || channel > 16) return daw_log("warn", "midi.set_out", DAW_ERR_LIMIT, "no such track or channel");
        wishes[track].to = len ? [[NSString alloc] initWithBytes:to length:len encoding:NSUTF8StringEncoding] : nil;
        wishes[track].channel = channel;
        apply_route(track);
        midi_input_refilter(track);
        wake();
    }
}

uint32_t daw_midi_port(const uint8_t *text, size_t len) {
    @autoreleasepool {
        NSString *name = len ? [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding] : nil;
        if (!name) return 0;
        for (uint32_t i = 0; i < port_count; i++)
            if ([port_names[i] isEqualToString:name]) return i + 1;
        if (port_count == PORTS) {
            daw_log("warn", "midi.port", DAW_ERR_LIMIT, "more ports than can be sent to");
            return 0;
        }
        port_names[port_count] = name;
        apply_port(port_count);
        return ++port_count;
    }
}

uint32_t daw_midi_tell(uint32_t number, uint32_t status, uint32_t a, uint32_t b) {
    if (!number || number > port_count || !atomic_load(&ports[number - 1])) return 0;
    bool fits = put(&app_queue, (Message){AudioGetCurrentHostTime(), DAW_MAX_TRACKS + number, (uint8_t)status, a & 127, b & 127});
    wake();
    return fits;
}

bool midi_out_wants(uint32_t track, NSString *to) { return [wishes[track].to isEqualToString:to]; }

void daw_midi_set_outputs(const uint8_t *not_played, size_t not_played_len, const uint8_t *clock, size_t clock_len) {
    @autoreleasepool {
        unplayed = midi_lines(not_played, not_played_len);
        clock_names = midi_lines(clock, clock_len);
        apply_all();
    }
}

int64_t daw_midi_out_name(uint32_t ix, uint8_t *out, size_t cap) {
    @autoreleasepool {
        for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
            if (!atomic_load(&places[i]) || ix-- > 0) continue;
            NSData *text = [names[i] dataUsingEncoding:NSUTF8StringEncoding];
            if (text.length <= cap) memcpy(out, text.bytes, text.length);
            return (int64_t)text.length;
        }
        return -1;
    }
}

void daw_midi_out_test(uint32_t devices) {
    tested = true;
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        names[i] = i < devices ? [NSString stringWithFormat:@"Device %u", i] : nil;
        atomic_store(&places[i], i < devices ? i + 1 : 0);
    }
    apply_all();
}

uint64_t daw_midi_out_sent(DawSent *out, size_t cap) {
    turn();
    uint32_t n = sent_count < cap ? sent_count : (uint32_t)cap;
    memcpy(out, sent, n * sizeof *out);
    sent_count = 0;
    return n;
}

void daw_midi_out_push(uint32_t track, uint32_t status, uint32_t a, uint32_t b) {
    if (status) midi_out_send(track, AudioGetCurrentHostTime(), (uint8_t)status, (uint8_t)a, (uint8_t)b);
    else midi_out_rest(track);
}
