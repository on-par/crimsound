// Live input: every CoreMIDI source, CrimSound In, and the computer keyboard played as a piano.
#include "mac.h"
#import <Cocoa/Cocoa.h>
#include <CoreAudio/HostTime.h>
#include <CoreMIDI/CoreMIDI.h>
#include "midi_ports.h"

// A connected source keeps its place, which is its number on the audio thread, until it is unplugged.
typedef struct {
    MIDIEndpointRef endpoint; // 0 if the place is free
    NSString *name;
} Source;

static MIDIClientRef client;
static MIDIPortRef port;
static Source sources[DAW_MIDI_DEVICES];
static uint32_t source_count, setup; // without CrimSound's own
static struct {
    NSString *source; // nil for all
    uint32_t channel;
} filters[DAW_MAX_TRACKS];
static uint64_t masks[DAW_MAX_TRACKS]; // the places each track hears
static NSArray<NSString *> *unheard, *unlearned; // whose switch for tracks, or for controls, is off
static NSDictionary<NSString *, NSNumber *> *clocks; // whose switch for the clock is on, and how late the song is behind it, in ms

// CoreMIDI's own thread.
static void on_packets(const MIDIPacketList *list, void *ctx, void *source) {
    (void)ctx;
    const MIDIPacket *packet = &list->packet[0];
    for (UInt32 i = 0; i < list->numPackets; i++, packet = MIDIPacketNext(packet))
        daw_surface_bytes((uint32_t)(uintptr_t)source, packet->timeStamp ? packet->timeStamp : AudioGetCurrentHostTime(), packet->data, packet->length);
}

// What is sent to CrimSound In, whose place is the first.
static void on_sent(const MIDIPacketList *list, void *ctx, void *source) {
    (void)source;
    on_packets(list, NULL, ctx);
}

NSString *midi_endpoint_name(MIDIEndpointRef source) {
    CFStringRef name = NULL;
    OSStatus st = MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name);
    if (st != noErr) daw_log("warn", "midi.name", st, "a source or destination has no name");
    return CFBridgingRelease(name) ?: @"unnamed device";
}

static uint32_t place_of(MIDIEndpointRef source) {
    uint32_t i = 0;
    while (i < DAW_MIDI_DEVICES && sources[i].endpoint != source) i++;
    return i;
}

// Whether what it hears gets to CrimSound Bus, on this track or on one that hears it.
static bool plays_bus(uint32_t track) {
    TrackSet all = midi_heard_by(track);
    track_add(&all, track);
    for (uint32_t t = track_next(&all, 0); t < DAW_MAX_TRACKS; t = track_next(&all, t + 1))
        if (midi_out_wants(t, MIDI_BUS_NAME)) return true;
    return false;
}

static void apply_filter(uint32_t track, bool release) {
    NSString *only = filters[track].source;
    uint64_t mask = only ? 0 : UINT64_MAX;
    const bool bus = plays_bus(track);
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        NSString *name = sources[i].name;
        if (!name) continue;
        if (only && [name isEqualToString:only]) mask |= 1ull << i;
        if ([unheard containsObject:name] || (bus && [name isEqualToString:MIDI_BUS_NAME])) mask &= ~(1ull << i);
    }
    masks[track] = mask;
    midi_accept(track, mask, filters[track].channel, release);
}

void midi_input_refilter(uint32_t track) {
    uint64_t was = masks[track];
    apply_filter(track, false);
    // What it no longer hears may hold keys.
    if (was & ~masks[track]) apply_filter(track, true);
}

// `release` if a switch was moved: when a port comes, nobody holds keys on it yet.
static void apply_all(bool release) {
    uint64_t deaf = 0, timed = 0;
    float late[DAW_MIDI_DEVICES] = {0};
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        if (!sources[i].name) continue;
        if ([unlearned containsObject:sources[i].name]) deaf |= 1ull << i;
        NSNumber *ms = clocks[sources[i].name];
        if (!ms) continue;
        timed |= 1ull << i;
        late[i] = ms.floatValue / 1000;
    }
    surface_leave(deaf);
    follow_listen(timed, late);
    for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) {
        if (release) midi_input_refilter(t);
        else apply_filter(t, false);
    }
}

static void connect_sources(void) {
    ItemCount count = MIDIGetNumberOfSources();
    bool present[DAW_MIDI_DEVICES] = {false};
    for (ItemCount i = 0; i < count; i++) {
        uint32_t at = place_of(MIDIGetSource(i));
        if (at < DAW_MIDI_DEVICES && sources[at].endpoint) present[at] = true;
    }
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
        if (!sources[i].endpoint || present[i] || sources[i].endpoint == midi_ports_in()) continue;
        // Nobody will tell us that its keys were let go. An error only says that it is gone already.
        OSStatus st = MIDIPortDisconnectSource(port, sources[i].endpoint);
        daw_log("info", "midi.disconnect", st, sources[i].name.UTF8String);
        midi_device_gone(i);
        sources[i] = (Source){0};
    }
    for (ItemCount i = 0; i < count; i++) {
        MIDIEndpointRef source = MIDIGetSource(i);
        if (!source || place_of(source) < DAW_MIDI_DEVICES || midi_ports_hides(source)) continue;
        uint32_t at = place_of(0);
        if (at == DAW_MIDI_DEVICES) {
            daw_log("warn", "midi.connect", (int32_t)count, "more sources than can be connected");
            break;
        }
        NSString *name = midi_endpoint_name(source);
        // First who may hear it, then what it says.
        sources[at] = (Source){source, name};
        apply_all(false);
        OSStatus st = MIDIPortConnectSource(port, source, (void *)(uintptr_t)at);
        daw_log(st == noErr ? "info" : "warn", "midi.connect", st, name.UTF8String);
        if (st != noErr) sources[at] = (Source){0};
    }
    source_count = 0;
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++)
        source_count += sources[i].endpoint && sources[i].endpoint != midi_ports_in() && ![sources[i].name isEqualToString:MIDI_BUS_NAME];
    setup++;
    apply_all(false);
}

static void on_setup(const MIDINotification *note, void *ctx) {
    (void)ctx;
    if (note->messageID != kMIDIMsgSetupChanged || !port) return;
    @autoreleasepool {
        connect_sources();
        midi_out_setup();
    }
}

void midi_input_start(void) {
    @autoreleasepool {
        OSStatus st = MIDIClientCreate(CFSTR("CrimSound"), on_setup, NULL, &client);
        if (st == noErr) st = MIDIInputPortCreate(client, CFSTR("Input"), on_packets, NULL, &port);
        if (st != noErr) {
            daw_log("warn", "midi.start", st, "CoreMIDI is unavailable: only musical typing plays live");
            midi_input_stop();
            return;
        }
        midi_out_start(client);
        midi_ports_start(client, on_sent);
        if (midi_ports_in()) sources[0] = (Source){midi_ports_in(), MIDI_IN_NAME};
        connect_sources();
        midi_out_setup();
        daw_log("info", "midi.start", 0, [NSString stringWithFormat:@"CoreMIDI ready, sources=%u", source_count].UTF8String);
    }
}

void midi_input_stop(void) {
    daw_midi_type_stop();
    midi_out_stop();
    midi_ports_stop();
    // Takes its port and connections along.
    OSStatus st = client ? MIDIClientDispose(client) : noErr;
    if (st != noErr) daw_log("warn", "midi.stop", st, "");
    client = 0;
    port = 0;
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) sources[i] = (Source){0};
    source_count = 0;
}

uint32_t midi_input_sources(void) { return source_count; }

uint32_t daw_midi_setup(void) { return setup; }

int64_t daw_midi_source_name(uint32_t ix, uint8_t *out, size_t cap) {
    @autoreleasepool {
        for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++) {
            if (!sources[i].endpoint || ix-- > 0) continue;
            NSData *text = [sources[i].name dataUsingEncoding:NSUTF8StringEncoding];
            if (text.length <= cap) memcpy(out, text.bytes, text.length);
            return (int64_t)text.length;
        }
        return -1;
    }
}

int64_t daw_midi_place_name(uint32_t place, uint8_t *out, size_t cap) {
    @autoreleasepool {
        if (place >= DAW_MIDI_DEVICES || !sources[place].endpoint) return 0;
        NSData *text = [sources[place].name dataUsingEncoding:NSUTF8StringEncoding];
        if (text.length <= cap) memcpy(out, text.bytes, text.length);
        return (int64_t)text.length;
    }
}

void daw_midi_set_filter(uint32_t track, const uint8_t *source, size_t source_len, uint32_t channel) {
    @autoreleasepool {
        if (track >= DAW_MAX_TRACKS || channel > 16) return daw_log("warn", "midi.filter", DAW_ERR_LIMIT, "no such track or channel");
        NSString *name = source_len ? [[NSString alloc] initWithBytes:source length:source_len encoding:NSUTF8StringEncoding] : nil;
        if (source_len && !name) return daw_log("warn", "midi.filter", DAW_ERR_LIMIT, "the source's name is not text");
        if (filters[track].channel == channel && (name == filters[track].source || [name isEqualToString:filters[track].source])) return;
        filters[track].source = name;
        filters[track].channel = channel;
        apply_filter(track, true);
    }
}

void daw_midi_set_inputs(const uint8_t *not_played, size_t not_played_len, const uint8_t *not_learned, size_t not_learned_len) {
    @autoreleasepool {
        unheard = midi_lines(not_played, not_played_len);
        unlearned = midi_lines(not_learned, not_learned_len);
        apply_all(true);
    }
}

void daw_midi_in_follow_routes(void) {
    @autoreleasepool {
        for (uint32_t t = 0; t < DAW_MAX_TRACKS; t++) midi_input_refilter(t);
    }
}

void daw_midi_set_clocks(const uint8_t *names, size_t len, const float *ms, size_t count) {
    @autoreleasepool {
        NSArray<NSString *> *all = midi_lines(names, len);
        NSMutableDictionary *next = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < all.count && i < count; i++) next[all[i]] = @(ms[i]);
        clocks = next;
        apply_all(false);
    }
}

void daw_midi_in_test(uint32_t devices) {
    for (uint32_t i = 0; i < DAW_MIDI_DEVICES; i++)
        sources[i] = i < devices ? (Source){i + 1, i ? [NSString stringWithFormat:@"Device %u", i] : MIDI_BUS_NAME} : (Source){0};
    apply_all(true);
}

uint64_t daw_midi_in_heard(uint32_t track) { return masks[track]; }

// Musical typing. The UI shell reports key presses but not releases, so while a key is down its
// state is checked every few milliseconds.
typedef struct {
    uint32_t ch, pitch;
    CGKeyCode code;
} TypedKey;

static TypedKey typed[32];
static uint32_t typed_count;
static dispatch_source_t watch;

// Key codes of `awsedftgyhujkolp;'` on a US keyboard, for a press whose event has already gone.
static CGKeyCode us_key_code(uint32_t ch) {
    static const char keys[] = "awsedftgyhujkolp;'";
    static const CGKeyCode codes[] = {0, 13, 1, 14, 2, 3, 17, 5, 16, 4, 32, 38, 40, 31, 37, 35, 41, 39};
    const char *at = ch && ch < 128 ? strchr(keys, (int)ch) : NULL;
    return at ? codes[at - keys] : 0;
}

static CGKeyCode code_of(uint32_t ch) {
    NSEvent *e = NSApp.currentEvent;
    if (e.type != NSEventTypeKeyDown) return us_key_code(ch);
    NSString *text = e.charactersIgnoringModifiers;
    return text.length && [text characterAtIndex:0] == ch ? e.keyCode : us_key_code(ch);
}

static void release_typed(bool all) {
    for (uint32_t i = 0; i < typed_count;) {
        if (!all && CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, typed[i].code)) {
            i++;
            continue;
        }
        daw_midi_send(DAW_LIVE, 0x80, typed[i].pitch, 0);
        typed[i] = typed[--typed_count];
    }
    if (typed_count == 0 && watch) {
        dispatch_source_cancel(watch);
        watch = nil;
    }
}

void daw_midi_type(uint32_t ch, uint32_t pitch, uint32_t velocity) {
    @autoreleasepool {
        for (uint32_t i = 0; i < typed_count; i++)
            if (typed[i].ch == ch) return; // the key repeats
        if (typed_count == sizeof typed / sizeof *typed) return daw_log("warn", "midi.type", DAW_ERR_LIMIT, "too many keys at once");
        typed[typed_count++] = (TypedKey){ch, pitch, code_of(ch)};
        daw_midi_send(DAW_LIVE, 0x90, pitch, velocity);
        if (watch) return;
        watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(watch, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_MSEC), 5 * NSEC_PER_MSEC, NSEC_PER_MSEC);
        dispatch_source_set_event_handler(watch, ^{ release_typed(false); });
        dispatch_resume(watch);
    }
}

void daw_midi_type_stop(void) { release_typed(true); }
