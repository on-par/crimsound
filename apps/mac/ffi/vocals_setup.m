// What local vocals need, for local_setup.m, which gets it.
#include "mac.h"
#include "local_setup.h"

bool vocals_ready(void); // all four are for vocals.m too
NSURL *vocals_home(void);
void vocals_set_up(dispatch_block_t then);
void vocals_renew(void);

static LocalKit *vocals_kit(void) {
    static LocalKit *kit;
    if (kit) return kit;
    kit = [LocalKit new];
    kit.slot = LOCAL_VOCALS;
    kit.folder = @"Vocals";
    kit.runner = @"render.py";
    kit.event = @"vocals.setup";
    kit.room = 2500000000;
    kit.title = @"Local Vocals";
    kit.name = @"local vocals";
    kit.asks = @"To sing on this Mac, CrimSound needs to install a singer and the software that runs it. This happens once. It downloads about 1 GB and takes about 1.5 GB of space.\n\nYou can keep working while it installs. Your lyrics and recordings stay on this Mac.";
    kit.broken = @"Local vocals could not be set up";
    kit.missing = @"Local vocals are not set up yet";
    kit.ready = @"Local vocals are ready";
    kit.goes_on = @"Everything is installed. Go on with the vocal you wanted to render?";
    kit.how = @"Turn on Vocals in the Compose bar and press Sing, or select a melody and choose File > Sing or Convert Vocals.";
    return kit;
}

NSURL *vocals_home(void) { return local_home(vocals_kit()); }
bool vocals_ready(void) { return local_ready(vocals_kit()); }
void vocals_renew(void) { local_renew(vocals_kit()); }
void vocals_set_up(dispatch_block_t then) { local_set_up(vocals_kit(), then); }

uint32_t daw_app_vocals_state(void) {
    @autoreleasepool { return local_state(vocals_kit()); }
}

void daw_app_vocals_setup(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ vocals_set_up(nil); });
}
