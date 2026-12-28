// Between midi_input.m, which has the CoreMIDI client and hears of what comes and goes, and midi_output.m. Main thread.
#pragma once
#import <Foundation/Foundation.h>
#include <CoreMIDI/CoreMIDI.h>

NSString *midi_endpoint_name(MIDIEndpointRef endpoint);
void midi_out_start(MIDIClientRef client);
void midi_out_setup(void); // after a destination may have come or gone
void midi_out_stop(void);  // ends all that hardware holds, before the client goes
