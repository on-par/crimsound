// What of a MIDI device works CrimSound's own controls instead of playing: messages the UI thread has claimed, all that
// could be learned while it waits for one, and MMC, the transport keys of tape machines.
#include "mac.h"
#include <string.h>

void app_wake_ui(void); // window.m

#define CHANNELS 16
#define RING 1024 // a power of two

// A bit per number: controllers, keys, and the bend.
static _Atomic uint64_t claims[DAW_MIDI_DEVICES][DAW_CLAIM_WORDS];
_Static_assert(DAW_CLAIM_WORDS == CHANNELS * 5, "two words for controllers, two for keys and one for the bend on every channel");
static _Atomic uint32_t learning;
static _Atomic uint64_t left; // the places whose controls work nothing: a bit per place
static DawSurfaceEvent events[RING];
static _Atomic uint32_t head, tail;

// CoreMIDI's thread only. A system message may take several packets.
static struct { uint8_t bytes[4]; uint32_t len; bool open; } exclusive[DAW_MIDI_DEVICES];

static uint32_t data_bytes(uint8_t status) { return (status & 0xf0) == 0xc0 || (status & 0xf0) == 0xd0 ? 1 : 2; }

static void push(uint32_t source, uint32_t kind, uint32_t channel, uint32_t number, float value) {
    uint32_t at = atomic_load_explicit(&head, memory_order_relaxed);
    // The UI thread is far behind, and what is lost is one place of a knob that moves on.
    if (at - atomic_load_explicit(&tail, memory_order_acquire) == RING) return;
    events[at % RING] = (DawSurfaceEvent){source, kind, channel, number, value};
    atomic_store_explicit(&head, at + 1, memory_order_release);
    app_wake_ui(); // which looks only twice a second while nothing moves
}

static bool left_alone(uint32_t source) { return atomic_load_explicit(&left, memory_order_relaxed) >> source & 1; }

// True if the message is for a control. The end of a note never is, as one that began before its key was claimed must end.
// But if the key is claimed, the app hears of it too: some controls are on for as long as a key is down.
static bool takes(uint32_t source, uint8_t status, uint8_t a, uint8_t b) {
    if (left_alone(source)) return false;
    uint32_t channel = status & 15u, wants = atomic_load_explicit(&learning, memory_order_relaxed);
    uint32_t kind, word = channel * 5, bit = a & 63;
    float value;
    bool ends = (status & 0xf0) == 0x80 || ((status & 0xf0) == 0x90 && b == 0);
    switch (status & 0xf0) {
        case 0xb0:
            if (a >= 120) return false;
            kind = DAW_SURFACE_CONTROL, word += a >> 6, value = b / 127.0f;
            break;
        case 0x80:
        case 0x90:
            kind = DAW_SURFACE_KEY, word += 2 + (a >> 6), value = ends ? 0 : b / 127.0f;
            break;
        case 0xe0: kind = DAW_SURFACE_BEND, word += 4, bit = 0, value = (float)(b << 7 | a) / 16383.0f; break;
        default: return false;
    }
    bool learns = wants == DAW_LEARN_ANY && !ends;
    if (!learns && !(atomic_load_explicit(&claims[source][word], memory_order_relaxed) >> bit & 1)) return false;
    push(source, kind, channel, kind == DAW_SURFACE_BEND ? 0 : a, value);
    return !ends;
}

uint32_t daw_surface_bytes(uint32_t source, uint64_t host_time, const uint8_t *bytes, size_t len) {
    if (source >= DAW_MIDI_DEVICES) return 0;
    follow_bytes(source, host_time, bytes, len);
    uint8_t status = 0, data[2];
    uint32_t have = 0, played = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t byte = bytes[i];
        if (byte >= 0xf8) continue; // clock and other real-time bytes may fall anywhere
        if (byte >= 0x80) {
            // To any device: 7f, which one, 06, the command.
            const uint8_t *x = exclusive[source].bytes;
            if (byte == 0xf7 && exclusive[source].open && exclusive[source].len >= 4 && x[0] == 0x7f && x[2] == 6 && !left_alone(source)) push(source, DAW_SURFACE_MACHINE, 0, x[3], 1);
            exclusive[source].open = byte == 0xf0;
            exclusive[source].len = 0;
            status = byte < 0xf0 ? byte : 0; // other system messages are skipped with their data
            have = 0;
            continue;
        }
        if (exclusive[source].open) {
            if (exclusive[source].len < 4) exclusive[source].bytes[exclusive[source].len] = byte;
            exclusive[source].len++;
            continue;
        }
        if (!status) continue;
        data[have++] = byte;
        if (have < data_bytes(status)) continue;
        uint8_t b = have == 2 ? data[1] : 0;
        have = 0;
        if (takes(source, status, data[0], b)) continue;
        midi_device_event(source, host_time, status, data[0], b);
        played++;
    }
    return played;
}

void daw_surface_claim(uint32_t place, const uint64_t *words, size_t count) {
    if (place >= DAW_MIDI_DEVICES || count != DAW_CLAIM_WORDS) return daw_log("warn", "surface.claim", DAW_ERR_LIMIT, "no such place");
    for (size_t i = 0; i < count; i++) atomic_store_explicit(&claims[place][i], words[i], memory_order_relaxed);
}

void surface_leave(uint64_t places) { atomic_store(&left, places); }

void daw_surface_learn(uint32_t what) { atomic_store(&learning, what); }

uint64_t daw_surface_take(DawSurfaceEvent *out, size_t cap) {
    uint32_t at = atomic_load_explicit(&tail, memory_order_relaxed), end = atomic_load_explicit(&head, memory_order_acquire);
    uint64_t n = 0;
    while (at != end && n < cap) out[n++] = events[at++ % RING];
    atomic_store_explicit(&tail, at, memory_order_release);
    return n;
}
