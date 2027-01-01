// What speech.m makes of crimsound-listener: see test-listener.sh. Everything but the microphone and the permissions.
#include "speech.m"

void app_wake_ui(void) {}
void daw_log(const char *level, const char *op, int32_t code, const char *detail) { (void)level; (void)op; (void)code; (void)detail; }
AudioDeviceID input_device_chosen(void) { return kAudioObjectUnknown; }
Input *input_now(void) { return NULL; }
bool engine_take_open(void) { return false; }

static int failed;
#define CHECK(what) do { if (!(what)) { failed++; printf("line %d: %s\n", __LINE__, #what); } } while (0)

static bool wait_for(bool (^there)(void), double seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!there() && until.timeIntervalSinceNow > 0) [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    return there();
}

// As `permitted` does it, with a microphone that is open.
static bool begin(NSString *does) {
    daw_speech_cancel();
    heard_forget();
    own_broken = false;
    run++;
    state = DAW_SPEECH_ASKING;
    if (!own_start([does componentsSeparatedByString:@"\n"])) return false;
    change(DAW_SPEECH_LISTENING, 0);
    return true;
}

static void hear(NSData *sound) {
    os_unfair_lock_lock(&swap);
    if (own_in >= 0) own_write(own_in, sound);
    os_unfair_lock_unlock(&swap);
}

static void pretended(void) {
    NSData *second = [NSMutableData dataWithLength:OWN_RATE * 2];
    CHECK(begin(@"talks\nhi-hat"));
    CHECK(wait_for(^{ return (bool)[heard_text() isEqual:@"four bars"]; }, 5));
    for (int i = 0; i < 20; i++) hear(second); // far more than a pipe holds
    CHECK(state == DAW_SPEECH_LISTENING);
    daw_speech_stop();
    CHECK(state == DAW_SPEECH_ENDING);
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_DONE); }, 5));
    CHECK([heard_text() isEqual:@"four bars at 92"] && !status && !own && own_in < 0);

    // The model is downloaded even if the key is let go, and then the person talks again.
    CHECK(begin(@"fetches"));
    CHECK(wait_for(^{ return (bool)(daw_speech_fetching() == 43); }, 5));
    daw_speech_stop();
    CHECK(state == DAW_SPEECH_ASKING);
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_IDLE); }, 5));
    CHECK(status == DAW_ERR_SPEECH_FETCHED && daw_speech_fetching() == -1);
    CHECK(begin(@"fetches"));
    CHECK(wait_for(^{ return (bool)(daw_speech_fetching() == 43); }, 5));
    daw_speech_cancel();
    CHECK(daw_speech_fetching() == -1 && !own);

    CHECK(begin(@"offline"));
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_IDLE); }, 5));
    CHECK(status == DAW_ERR_SPEECH_FETCH && !own_broken);

    CHECK(begin(@"dies"));
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_IDLE); }, 5));
    CHECK(status == DAW_ERR_SPEECH_CUT && [heard_text() isEqual:@"four bars"]);

    // One that hangs holds up nothing, and is gone once it is cancelled.
    CHECK(begin(@"hangs"));
    for (int i = 0; i < 20; i++) hear(second);
    pid_t pid = own.processIdentifier;
    daw_speech_cancel();
    CHECK(wait_for(^{ return (bool)(kill(pid, 0) != 0); }, 5));

    // It fell silent before it could say that it cannot: no Dictation now, but the next time.
    CHECK(begin(@"cannot"));
    daw_speech_stop();
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_IDLE); }, 5));
    CHECK(status == DAW_ERR_SPEECH_CUT && own_broken && !own_start(@[@"talks"]));
}

// A voice through `own_sound`, in pieces as a tap gives them, on two channels.
static void real(const char *path) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:@(path)] error:nil];
    AVAudioFormat *one = file.processingFormat, *two = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:one.sampleRate channels:2];
    AVAudioConverter *to = [[AVAudioConverter alloc] initFromFormat:one toFormat:[[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16 sampleRate:OWN_RATE channels:1 interleaved:YES]];
    CHECK(file && begin(@"chords\nbeats per minute"));
    AVAudioPCMBuffer *got = [[AVAudioPCMBuffer alloc] initWithPCMFormat:one frameCapacity:TAP_FRAMES];
    while ([file readIntoBuffer:got frameCount:TAP_FRAMES error:nil] && got.frameLength) {
        AVAudioPCMBuffer *both = [[AVAudioPCMBuffer alloc] initWithPCMFormat:two frameCapacity:TAP_FRAMES];
        both.frameLength = got.frameLength;
        for (int c = 0; c < 2; c++) memcpy(both.floatChannelData[c], got.floatChannelData[0], got.frameLength * sizeof(float));
        NSData *sound = own_sound(both, to);
        if (sound) hear(sound);
    }
    daw_speech_stop();
    CHECK(wait_for(^{ return (bool)(state == DAW_SPEECH_DONE || state == DAW_SPEECH_IDLE); }, 300));
    printf("status %d, heard: %s\n", status, heard_text().UTF8String);
    CHECK([heard_text().lowercaseString containsString:@"four bars of mellow chords at 92"]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (@available(macOS 26, *)) {} else { puts("skipped: crimsound-listener needs macOS 26"); return 0; }
        if (argc > 1) real(argv[1]); else pretended();
        daw_speech_cancel();
        if (!failed) puts("ok: speech.m and crimsound-listener");
        return failed != 0;
    }
}
