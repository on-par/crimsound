// Audio Units: version 2 components directly, and version 3 extensions through the same C API.
#include "plugins.h"
#import <AudioToolbox/AUCocoaUIView.h>
#import <CoreAudioKit/CoreAudioKit.h>
#include <CoreAudio/HostTime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    Plugin base;
    AudioUnit unit;
    // Audio thread only, valid while the unit renders.
    const float *const *in;
    uint32_t in_frames;
    PluginTime now;
    double sample_time;
    float spare[2][CHUNK]; // input for units that bring no buffers of their own
} AuPlugin;

static NSString *component_name(AudioComponent c) {
    CFStringRef name = NULL;
    OSStatus st = AudioComponentCopyName(c, &name);
    if (st != noErr) daw_log("warn", "au.name", st, "");
    return CFBridgingRelease(name) ?: @"Unnamed";
}

uint32_t au_scan(PluginFound found) {
    uint32_t count = 0;
    AudioComponentDescription any = {0};
    for (AudioComponent c = NULL; (c = AudioComponentFindNext(c, &any));) {
        count++;
        AudioComponentDescription d;
        OSStatus st = AudioComponentGetDescription(c, &d);
        if (st != noErr) {
            daw_log("warn", "au.describe", st, "");
            continue;
        }
        // Converters are left out: they may ask for more or less input than they give back.
        bool music = d.componentType == kAudioUnitType_MusicEffect;
        bool instrument = d.componentType == kAudioUnitType_MusicDevice;
        if (!music && !instrument && d.componentType != kAudioUnitType_Effect) continue;
        NSString *full = component_name(c); // "Maker: Name" by convention
        NSRange split = [full rangeOfString:@": "];
        bool has_maker = split.location != NSNotFound;
        found((PluginEntry){
            .id = [NSString stringWithFormat:@"au:%08x:%08x:%08x", d.componentType, d.componentSubType, d.componentManufacturer],
            .name = has_maker ? [full substringFromIndex:NSMaxRange(split)] : full,
            .maker = has_maker ? [full substringToIndex:split.location] : @"Other",
            .kind = instrument ? @"AU instrument" : music ? @"AU music effect" : @"AU effect",
        });
    }
    return count;
}

// Audio thread: the unit pulls the block being processed.
static OSStatus feed(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)flags, (void)ts, (void)bus;
    AuPlugin *au = ctx;
    if (frames > CHUNK) return kAudioUnitErr_TooManyFramesToProcess;
    uint32_t n = frames < au->in_frames ? frames : au->in_frames;
    for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
        AudioBuffer *buf = &io->mBuffers[b];
        if (!buf->mData) buf->mData = au->spare[b & 1];
        buf->mDataByteSize = frames * sizeof(float);
        memcpy(buf->mData, au->in[b & 1], n * sizeof(float));
        memset((float *)buf->mData + n, 0, (frames - n) * sizeof(float));
    }
    return noErr;
}

static OSStatus beat_and_tempo(void *ctx, Float64 *beat, Float64 *tempo) {
    const PluginTime *now = &((AuPlugin *)ctx)->now;
    if (beat) *beat = (double)now->pos / DAW_SAMPLE_RATE * now->tempo / 60;
    if (tempo) *tempo = now->tempo;
    return noErr;
}

static OSStatus transport_state(void *ctx, Boolean *playing, Boolean *changed, Float64 *sample, Boolean *cycling, Float64 *from, Float64 *to) {
    const PluginTime *now = &((AuPlugin *)ctx)->now;
    if (playing) *playing = now->rolling;
    if (changed) *changed = false;
    if (sample) *sample = (double)now->pos;
    if (cycling) *cycling = false;
    if (from) *from = 0;
    if (to) *to = 0;
    return noErr;
}

static OSStatus au_render(Plugin *p, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n) {
    AuPlugin *au = (AuPlugin *)p;
    au->in = in;
    au->in_frames = n;
    au->now = *now;
    struct {
        UInt32 count;
        AudioBuffer bufs[2];
    } list = {2, {{1, n * sizeof(float), out[0]}, {1, n * sizeof(float), out[1]}}};
    AudioTimeStamp ts = {.mSampleTime = au->sample_time, .mHostTime = AudioGetCurrentHostTime(),
                         .mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid};
    AudioUnitRenderActionFlags flags = 0;
    OSStatus st = AudioUnitRender(au->unit, &flags, &ts, 0, n, (AudioBufferList *)&list);
    au->sample_time += n;
    // A unit may answer with buffers of its own instead of filling ours.
    for (int s = 0; st == noErr && s < 2; s++)
        if (list.bufs[s].mData != out[s]) memcpy(out[s], list.bufs[s].mData, n * sizeof(float));
    return st;
}

static OSStatus au_midi(Plugin *p, const DawMidi *e) {
    return MusicDeviceMIDIEvent(((AuPlugin *)p)->unit, e->status, e->a, e->b, e->offset);
}

static NSDictionary *au_save(Plugin *p, OSStatus *status) {
    CFPropertyListRef info = NULL;
    UInt32 size = sizeof info;
    *status = AudioUnitGetProperty(((AuPlugin *)p)->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &info, &size);
    id state = CFBridgingRelease(info);
    return *status == noErr && [state isKindOfClass:NSDictionary.class] ? state : nil;
}

static OSStatus au_restore(Plugin *p, NSDictionary *state) {
    CFPropertyListRef info = (__bridge CFPropertyListRef)state;
    return AudioUnitSetProperty(((AuPlugin *)p)->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &info, sizeof info);
}

// The view a version 2 unit ships in a bundle of its own.
static NSView *cocoa_view(AuPlugin *au) {
    UInt32 size = 0;
    Boolean writable;
    OSStatus st = AudioUnitGetPropertyInfo(au->unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable);
    if (st != noErr || size < sizeof(AudioUnitCocoaViewInfo)) return nil; // most units without one say so here
    AudioUnitCocoaViewInfo *info = calloc(1, size);
    if (!info) return nil;
    NSView *view = nil;
    st = AudioUnitGetProperty(au->unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, info, &size);
    if (st == noErr) {
        NSURL *url = CFBridgingRelease(info->mCocoaAUViewBundleLocation);
        NSUInteger classes = (size - offsetof(AudioUnitCocoaViewInfo, mCocoaAUViewClass)) / sizeof(CFStringRef);
        NSString *name = nil;
        for (NSUInteger i = 0; i < classes; i++) {
            NSString *each = CFBridgingRelease(info->mCocoaAUViewClass[i]);
            if (i == 0) name = each;
        }
        NSBundle *bundle = url ? [NSBundle bundleWithURL:url] : nil;
        Class factory = name ? [bundle classNamed:name] : Nil;
        if ([factory instancesRespondToSelector:@selector(uiViewForAudioUnit:withSize:)])
            view = [(id<AUCocoaUIBase>)[[factory alloc] init] uiViewForAudioUnit:au->unit withSize:NSZeroSize];
    }
    free(info);
    if (!view) plugin_log("warn", "au.cocoa_view", st, au->base.id, @"announced a view but gave none");
    return view;
}

static void au_open_view(Plugin *p, PluginShowView show) {
    AuPlugin *au = (AuPlugin *)p;
    NSString *id_text = @(p->id);
    NSView *view = cocoa_view(au);
    if (view) {
        plugin_log("info", "au.view", 0, p->id, @"cocoa");
        show(view, nil, false);
        return;
    }
    // Shown at once, and replaced if a version 3 unit delivers its own view controller.
    plugin_log("info", "au.view", 0, p->id, @"generic");
    show([[AUGenericView alloc] initWithAudioUnit:au->unit], nil, true);
    void (^got)(AUViewControllerBase *) = ^(AUViewControllerBase *controller) {
        if (!controller) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            plugin_log("info", "au.view", 0, id_text.UTF8String, @"view controller");
            NSView *own = controller.view;
            if (NSIsEmptyRect(own.frame)) {
                NSSize want = controller.preferredContentSize;
                [own setFrameSize:want.width > 0 && want.height > 0 ? want : own.fittingSize];
            }
            show(own, controller, false);
        });
    };
    OSStatus st = AudioUnitSetProperty(au->unit, kAudioUnitProperty_RequestViewController, kAudioUnitScope_Global, 0, &got, sizeof got);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.view_controller", st, p->id, @"");
}

static void au_close_view(Plugin *p) { (void)p; }

static void au_destroy(Plugin *p) {
    AuPlugin *au = (AuPlugin *)p;
    OSStatus st = AudioUnitUninitialize(au->unit);
    if (st != noErr) plugin_log("warn", "au.uninitialize", st, p->id, @"");
    st = AudioComponentInstanceDispose(au->unit);
    if (st != noErr) plugin_log("warn", "au.dispose", st, p->id, @"");
    free(au);
}

static const PluginKind AU_KIND = {au_render, au_save, au_restore, au_open_view, au_close_view, au_destroy, au_midi};

static OSStatus set_up(AuPlugin *au) {
    AudioUnit unit = au->unit;
    AudioStreamBasicDescription fmt = {DAW_SAMPLE_RATE, kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                       4, 1, 4, 2, 32, 0};
    UInt32 most = CHUNK;
    AURenderCallbackStruct input = {feed, au};
    // An instrument is played, not fed. Any inputs it has are optional and stay unconnected.
    bool fed = strncmp(au->base.id, INSTRUMENT_ID, strlen(INSTRUMENT_ID)) != 0;
    OSStatus st = fed ? AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt) : noErr;
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (st == noErr && fed) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &input, sizeof input);
    if (st != noErr) return st;
    HostCallbackInfo host = {.hostUserData = au, .beatAndTempoProc = beat_and_tempo, .transportStateProc = transport_state};
    OSStatus told = AudioUnitSetProperty(unit, kAudioUnitProperty_HostCallbacks, kAudioUnitScope_Global, 0, &host, sizeof host);
    if (told != noErr && told != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.host_callbacks", told, au->base.id, @"runs without tempo");
    return AudioUnitInitialize(unit);
}

static void finish(AudioUnit unit, OSStatus st, const char *id, PluginCreated created) {
    if (st != noErr || !unit) {
        created(NULL, st != noErr ? st : DAW_ERR_NO_PLUGIN);
        return;
    }
    AuPlugin *au = calloc(1, sizeof *au);
    if (!au) {
        AudioComponentInstanceDispose(unit);
        created(NULL, DAW_ERR_NO_MEMORY);
        return;
    }
    au->base.kind = &AU_KIND;
    strlcpy(au->base.id, id, sizeof au->base.id);
    au->unit = unit;
    st = set_up(au);
    if (st != noErr) {
        au_destroy(&au->base);
        created(NULL, st);
        return;
    }
    created(&au->base, noErr);
}

void au_create(const char *id, PluginCreated created) {
    AudioComponentDescription d = {0};
    AudioComponent c = NULL;
    if (sscanf(id, "au:%8x:%8x:%8x", &d.componentType, &d.componentSubType, &d.componentManufacturer) == 3) c = AudioComponentFindNext(NULL, &d);
    if (!c) {
        created(NULL, DAW_ERR_NO_PLUGIN);
        return;
    }
    AudioComponentDescription full = d;
    OSStatus st = AudioComponentGetDescription(c, &full);
    if (st == noErr && full.componentFlags & kAudioComponentFlag_RequiresAsyncInstantiation) {
        NSString *id_text = @(id);
        AudioComponentInstantiate(c, kAudioComponentInstantiation_LoadOutOfProcess, ^(AudioComponentInstance unit, OSStatus result) {
            dispatch_async(dispatch_get_main_queue(), ^{ finish(unit, result, id_text.UTF8String, created); });
        });
        return;
    }
    AudioUnit unit = NULL;
    st = AudioComponentInstanceNew(c, &unit);
    finish(unit, st, id, created);
}
