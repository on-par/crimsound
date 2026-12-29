// Something that runs on this Mac beside the app and has to be installed first: local vocals, and splitting into stems.
#pragma once
#import <Cocoa/Cocoa.h>
#include <stdbool.h>
#include <stdint.h>

enum { LOCAL_VOCALS, LOCAL_STEMS, LOCAL_KITS };

@interface LocalKit : NSObject
@property uint32_t slot;       // LOCAL_*
@property NSString *folder;    // in Application Support/CrimSound and in the bundle; in lower case, in apps/mac
@property NSString *runner;    // what the app starts with env/bin/python: setup.sh puts it there last
@property NSString *event;     // in the log
@property long long room;      // what setting it up takes at its peak, with some to spare
@property NSString *title, *name; // of the window, and within a sentence
@property NSString *asks;      // before it is installed
@property NSString *broken, *missing, *ready; // it could not be set up, it is not set up yet, it is ready
@property NSString *goes_on, *how; // once it is ready: whether to go on with what the user wanted, or how to use it
@end

NSURL *local_home(LocalKit *kit);
bool local_ready(LocalKit *kit);
// Asks, and installs if the answer is yes. `then` is offered once it is done, and may be nil.
void local_set_up(LocalKit *kit, dispatch_block_t then);
void local_renew(LocalKit *kit);
uint32_t local_state(LocalKit *kit); // DAW_LOCAL_*
