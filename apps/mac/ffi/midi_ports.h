// Between midi_input.m, which has the CoreMIDI client and hears of what comes and goes, midi_output.m, and midi_ports.m, which
// makes CrimSound's own ports. Main thread.
#pragma once
#import <Foundation/Foundation.h>
#include <CoreMIDI/CoreMIDI.h>

#define MIDI_IN_NAME @"CrimSound In"
#define MIDI_OUT_NAME @"CrimSound Out"
#define MIDI_BUS_NAME @"CrimSound Bus"

NSString *midi_endpoint_name(MIDIEndpointRef endpoint);
// After what a track plays has changed: one that plays the bus, or is heard by one that does, does not hear it, or a note would go round without an end.
void midi_input_refilter(uint32_t track);

void midi_out_start(MIDIClientRef client);
void midi_out_setup(void); // after a destination may have come or gone
void midi_out_stop(void);  // ends all that hardware holds, before the client goes
bool midi_out_wants(uint32_t track, NSString *to);

// All of them or, if another CrimSound has them, none. `heard` gets what is sent to CrimSound In, with NULL as its context.
void midi_ports_start(MIDIClientRef client, MIDIReadProc heard);
void midi_ports_stop(void);
MIDIEndpointRef midi_ports_in(void);   // a destination, but an input here. 0 if there is none
MIDIEndpointRef midi_ports_feed(void); // what is sent there comes out of CrimSound Out when it is due
bool midi_ports_hides(MIDIEndpointRef endpoint); // CrimSound In is no output here and CrimSound Out no input, whichever CrimSound has them

NSArray<NSString *> *midi_lines(const uint8_t *lines, size_t len);
