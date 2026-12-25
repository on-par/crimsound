// Live input: every CoreMIDI source, and the computer keyboard played as a piano.
#include "internal.h"
#import <Cocoa/Cocoa.h>
#include <CoreAudio/HostTime.h>
#include <CoreMIDI/CoreMIDI.h>

#define MAX_SOURCES 64

static MIDIClientRef client;
static MIDIPortRef port;
static MIDIEndpointRef connected[MAX_SOURCES];
static uint32_t connected_count;

static uint32_t data_bytes(uint8_t status) { return (status & 0xf0) == 0xc0 || (status & 0xf0) == 0xd0 ? 1 : 2; }

// CoreMIDI's own thread. Channels are folded into one, since a track has one instrument.
static void on_packets(const MIDIPacketList *list, void *ctx, void *source) {
    (void)ctx, (void)source;
    const MIDIPacket *packet = &list->packet[0];
    for (UInt32 i = 0; i < list->numPackets; i++, packet = MIDIPacketNext(packet)) {
        uint64_t at = packet->timeStamp ? packet->timeStamp : AudioGetCurrentHostTime();
        uint8_t status = 0, data[2];
        uint32_t have = 0;
        for (UInt16 b = 0; b < packet->length; b++) {
            uint8_t byte = packet->data[b];
            if (byte >= 0xf8) continue; // clock and other real-time bytes may fall anywhere
            if (byte >= 0x80) {
                status = byte < 0xf0 ? byte : 0; // system messages are skipped with their data
                have = 0;
                continue;
            }
            if (!status) continue;
            data[have++] = byte;
            if (have < data_bytes(status)) continue;
            midi_device_event(at, status & 0xf0, data[0], have == 2 ? data[1] : 0);
            have = 0;
        }
    }
}

static NSString *source_name(MIDIEndpointRef source) {
    CFStringRef name = NULL;
    OSStatus st = MIDIObjectGetStringProperty(source, kMIDIPropertyDisplayName, &name);
    if (st != noErr) daw_log("warn", "midi.name", st, "a source has no name");
    return CFBridgingRelease(name) ?: @"unnamed source";
}

static bool is_connected(MIDIEndpointRef source) {
    for (uint32_t i = 0; i < connected_count; i++)
        if (connected[i] == source) return true;
    return false;
}

static void connect_sources(void) {
    ItemCount count = MIDIGetNumberOfSources();
    uint32_t kept = 0;
    MIDIEndpointRef now[MAX_SOURCES];
    for (ItemCount i = 0; i < count && kept < MAX_SOURCES; i++) {
        MIDIEndpointRef source = MIDIGetSource(i);
        if (!source) continue;
        if (!is_connected(source)) {
            OSStatus st = MIDIPortConnectSource(port, source, NULL);
            daw_log(st == noErr ? "info" : "warn", "midi.connect", st, source_name(source).UTF8String);
            if (st != noErr) continue;
        }
        now[kept++] = source;
    }
    if (count > MAX_SOURCES) daw_log("warn", "midi.connect", (int32_t)count, "more sources than can be connected");
    memcpy(connected, now, kept * sizeof *now);
    connected_count = kept;
}

static void on_setup(const MIDINotification *note, void *ctx) {
    (void)ctx;
    if (note->messageID != kMIDIMsgSetupChanged || !port) return;
    @autoreleasepool { connect_sources(); }
}

void midi_input_start(void) {
    @autoreleasepool {
        OSStatus st = MIDIClientCreate(CFSTR("Blood DAW"), on_setup, NULL, &client);
        if (st == noErr) st = MIDIInputPortCreate(client, CFSTR("Input"), on_packets, NULL, &port);
        if (st != noErr) {
            daw_log("warn", "midi.start", st, "CoreMIDI is unavailable: only musical typing plays live");
            midi_input_stop();
            return;
        }
        connect_sources();
        daw_log("info", "midi.start", 0, [NSString stringWithFormat:@"CoreMIDI ready, sources=%u", connected_count].UTF8String);
    }
}

void midi_input_stop(void) {
    // Takes its port and connections along.
    OSStatus st = client ? MIDIClientDispose(client) : noErr;
    if (st != noErr) daw_log("warn", "midi.stop", st, "");
    client = 0;
    port = 0;
    connected_count = 0;
}

uint32_t midi_input_sources(void) { return connected_count; }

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
