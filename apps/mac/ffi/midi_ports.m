// The MIDI ports that CrimSound itself makes: CrimSound In, which other programs send to, CrimSound Out, which they listen
// to, and CrimSound Bus, where all that goes in comes out. What is sent to a virtual destination arrives when it is due, but
// what a virtual source gives arrives at once. So what is for CrimSound Out goes to a destination that nobody else sees, and
// from there out of the source, as it does on the bus.
#include "mac.h"
#include "midi_ports.h"
#import <Cocoa/Cocoa.h>
#include <CoreAudio/HostTime.h>
#include <stdlib.h>

// Always the same, so that other programs find them again. They are a source's or destination's own over the whole Mac.
enum { IN_ID = 0x43536969, OUT_ID = 0x43536f6f, BUS_IN_ID = 0x43536269, BUS_OUT_ID = 0x4353626f };

static MIDIEndpointRef in, out, feed, bus_in, bus_out;

// CoreMIDI's own thread. What has no time is meant for now, which a source has to say.
static void pass_on(const MIDIPacketList *list, void *ctx, void *source) {
    (void)source;
    MIDIEndpointRef to = (MIDIEndpointRef)(uintptr_t)ctx;
    const MIDIPacket *end = &list->packet[0];
    bool timeless = false;
    for (UInt32 i = 0; i < list->numPackets; i++, end = MIDIPacketNext(end)) timeless = timeless || !end->timeStamp;
    if (!timeless) {
        MIDIReceived(to, list);
        return;
    }
    size_t size = (size_t)((const uint8_t *)end - (const uint8_t *)list);
    MIDIPacketList *copy = malloc(size);
    if (!copy) return;
    memcpy(copy, list, size);
    MIDIPacket *packet = &copy->packet[0];
    for (UInt32 i = 0; i < copy->numPackets; i++, packet = MIDIPacketNext(packet))
        if (!packet->timeStamp) packet->timeStamp = AudioGetCurrentHostTime();
    MIDIReceived(to, copy);
    free(copy);
}

static OSStatus source(MIDIClientRef client, NSString *name, SInt32 id, MIDIEndpointRef *made) {
    OSStatus st = MIDISourceCreate(client, (__bridge CFStringRef)name, made);
    return st == noErr ? MIDIObjectSetIntegerProperty(*made, kMIDIPropertyUniqueID, id) : st;
}

static OSStatus destination(MIDIClientRef client, NSString *name, SInt32 id, MIDIReadProc read, void *ctx, MIDIEndpointRef *made) {
    OSStatus st = MIDIDestinationCreate(client, (__bridge CFStringRef)name, read, ctx, made);
    return st == noErr ? MIDIObjectSetIntegerProperty(*made, id ? kMIDIPropertyUniqueID : kMIDIPropertyPrivate, id ? id : 1) : st;
}

static bool taken(SInt32 id) {
    MIDIObjectRef by;
    MIDIObjectType type;
    return MIDIObjectFindByUniqueID(id, &by, &type) == noErr;
}

void midi_ports_start(MIDIClientRef client, MIDIReadProc heard) {
    if (taken(IN_ID) || taken(OUT_ID) || taken(BUS_IN_ID) || taken(BUS_OUT_ID))
        return daw_log("warn", "midi.ports", kMIDIIDNotUnique, "another CrimSound has the ports for other programs: this one is without");
    OSStatus st = source(client, MIDI_OUT_NAME, OUT_ID, &out);
    if (st == noErr) st = destination(client, MIDI_OUT_NAME, 0, pass_on, (void *)(uintptr_t)out, &feed);
    if (st == noErr) st = source(client, MIDI_BUS_NAME, BUS_OUT_ID, &bus_out);
    if (st == noErr) st = destination(client, MIDI_BUS_NAME, BUS_IN_ID, pass_on, (void *)(uintptr_t)bus_out, &bus_in);
    if (st == noErr) st = destination(client, MIDI_IN_NAME, IN_ID, heard, NULL, &in);
    if (st != noErr) midi_ports_stop();
    daw_log(st == noErr ? "info" : "warn", "midi.ports", st, st == noErr ? "other programs can reach CrimSound" : "CrimSound goes on without ports for other programs");
}

void midi_ports_stop(void) {
    MIDIEndpointRef *all[] = {&in, &feed, &bus_in, &out, &bus_out};
    for (size_t i = 0; i < sizeof all / sizeof *all; i++) {
        if (*all[i]) MIDIEndpointDispose(*all[i]);
        *all[i] = 0;
    }
}

MIDIEndpointRef midi_ports_in(void) { return in; }

MIDIEndpointRef midi_ports_feed(void) { return feed; }

bool midi_ports_hides(MIDIEndpointRef endpoint) {
    SInt32 id = 0;
    return MIDIObjectGetIntegerProperty(endpoint, kMIDIPropertyUniqueID, &id) == noErr && (id == IN_ID || id == OUT_ID);
}

NSArray<NSString *> *midi_lines(const uint8_t *lines, size_t len) {
    NSString *all = [[NSString alloc] initWithBytes:lines length:len encoding:NSUTF8StringEncoding];
    return len && all ? [all componentsSeparatedByString:@"\n"] : @[];
}

void daw_midi_open_setup(void) {
    @autoreleasepool {
        NSURL *app = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.audio.AudioMIDISetup"];
        if (!app) return daw_log("warn", "midi.open_setup", DAW_ERR_LIMIT, "Audio MIDI Setup was not found");
        [NSWorkspace.sharedWorkspace openApplicationAtURL:app configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:^(NSRunningApplication *opened, NSError *error) {
            (void)opened;
            if (error) daw_log("warn", "midi.open_setup", (int32_t)error.code, error.localizedDescription.UTF8String);
        }];
    }
}
