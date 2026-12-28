// Audio Units: version 2 components directly, and version 3 extensions through the same C API.
#include "plugins.h"
#import <AudioToolbox/AUCocoaUIView.h>
#import <CoreAudioKit/CoreAudioKit.h>
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    Plugin base;
    AudioUnit unit;
    // Audio thread only, valid while the unit renders.
    const float *const *in;
    uint32_t in_frames;
    double sample_time;
    int32_t rate;      // main thread: what it was set up for
    bool stuck;        // it does not run at the engine's rate. Changes only while nothing renders
    uint32_t channels; // it gives: 2, or 1, which is heard on both sides
    // What the host callbacks tell. A unit may ask on any thread, so each is an atomic of its own.
    struct {
        _Atomic uint64_t pos;
        _Atomic double tempo, beat, cycle_from, cycle_to; // the last three in quarter notes
        _Atomic double bar; // where the bar began, as they are
        _Atomic uint32_t bar_beats, bar_unit;
        _Atomic bool rolling, changed, cycling, recording;
    } host;
    uint64_t next_pos;
    bool was_rolling, was_cycling;
    bool refuses_events; // has said so once
    AUEventListenerRef listener; // main thread
    float spare[2][CHUNK]; // input for units that bring no buffers of their own
} AuPlugin;

static NSString *component_name(AudioComponent c) {
    CFStringRef name = NULL;
    OSStatus st = AudioComponentCopyName(c, &name);
    if (st != noErr) daw_log("warn", "au.name", st, "");
    return CFBridgingRelease(name) ?: @"Unnamed";
}

static NSString *au_format(UInt32 flags) { return flags & kAudioComponentFlag_IsV3AudioUnit ? @"AUv3" : @"AUv2"; }

// How the ids of instruments begin.
#define INSTRUMENT_ID "au:61756d75:"

bool au_plays(const char *id, bool instrument) { return (strncmp(id, INSTRUMENT_ID, strlen(INSTRUMENT_ID)) == 0) == instrument; }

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
        UInt32 version = 0;
        AudioComponentGetVersion(c, &version);
        PluginEntry *e = [PluginEntry new];
        e.id = e.place = [NSString stringWithFormat:@"au:%08x:%08x:%08x", d.componentType, d.componentSubType, d.componentManufacturer];
        e.name = has_maker ? [full substringFromIndex:NSMaxRange(split)] : full;
        e.maker = has_maker ? [full substringToIndex:split.location] : @"Other";
        e.kind = [NSString stringWithFormat:@"%@ %@", au_format(d.componentFlags), instrument ? @"instrument" : music ? @"music effect" : @"effect"];
        e.role = instrument ? @"instrument" : @"effect";
        e.stamp = [NSString stringWithFormat:@"%x", version];
        found(e);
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

#define TOLD(x) atomic_load_explicit(&((AuPlugin *)ctx)->host.x, memory_order_relaxed)

static OSStatus beat_and_tempo(void *ctx, Float64 *beat, Float64 *tempo) {
    if (beat) *beat = TOLD(beat);
    if (tempo) *tempo = TOLD(tempo);
    return noErr;
}

static OSStatus musical_time(void *ctx, UInt32 *to_next_beat, Float32 *beats, UInt32 *unit, Float64 *downbeat) {
    double tempo = TOLD(tempo), beat = TOLD(beat);
    if (to_next_beat) *to_next_beat = (UInt32)llround((ceil(beat) - beat) * 60 / tempo * engine_rate());
    if (beats) *beats = TOLD(bar_beats);
    if (unit) *unit = TOLD(bar_unit);
    if (downbeat) *downbeat = TOLD(bar);
    return noErr;
}

static OSStatus transport_state(void *ctx, Boolean *playing, Boolean *changed, Float64 *sample, Boolean *cycling, Float64 *from, Float64 *to) {
    if (playing) *playing = TOLD(rolling);
    if (changed) *changed = TOLD(changed);
    if (sample) *sample = (double)TOLD(pos);
    if (cycling) *cycling = TOLD(cycling);
    if (from) *from = TOLD(cycle_from);
    if (to) *to = TOLD(cycle_to);
    return noErr;
}

static OSStatus transport_state_2(void *ctx, Boolean *playing, Boolean *recording, Boolean *changed, Float64 *sample, Boolean *cycling, Float64 *from, Float64 *to) {
    if (recording) *recording = TOLD(recording);
    return transport_state(ctx, playing, changed, sample, cycling, from, to);
}

// Notes for the host callbacks where the block about to be rendered lies.
static void tell_time(AuPlugin *au, const PluginTime *now, uint32_t n) {
    uint64_t from = 0, to = 0;
    bool cycling = !now->offline && engine_cycle(&from, &to);
    bool changed = now->rolling != au->was_rolling || cycling != au->was_cycling || now->pos != au->next_pos;
#define TELL(x, value) atomic_store_explicit(&au->host.x, value, memory_order_relaxed)
    TELL(pos, now->pos);
    TELL(tempo, now->tempo);
    TELL(beat, now->beat);
    TELL(bar, now->bar.beat);
    TELL(bar_beats, now->bar.beats);
    TELL(bar_unit, now->bar.unit);
    double from_beat = 0, to_beat = 0;
    if (cycling) tempo_at(from, &from_beat), tempo_at(to, &to_beat);
    TELL(rolling, now->rolling);
    TELL(recording, now->rolling && !now->offline && engine_recording());
    TELL(cycling, cycling);
    TELL(cycle_from, from_beat);
    TELL(cycle_to, to_beat);
    TELL(changed, changed);
#undef TELL
    au->was_rolling = now->rolling;
    au->was_cycling = cycling;
    au->next_pos = now->rolling ? now->pos + n : now->pos;
}

#define MOST_EVENTS 32

static void schedule(AuPlugin *au, const AudioUnitParameterEvent *events, uint32_t count) {
    OSStatus st = count ? AudioUnitScheduleParameters(au->unit, events, count) : noErr;
    if (st == noErr || au->refuses_events) return;
    au->refuses_events = true;
    daw_note(NOTE_RENDER, "warn", "au.schedule", st, "an Audio Unit refuses scheduled parameters: edits and automation do not reach it");
}

static AudioUnitParameterEvent event_at(const PluginParam *param, uint32_t from, uint32_t to, double start, double end) {
    double span = param->max - param->min;
    AudioUnitParameterEvent e = {.scope = kAudioUnitScope_Global, .parameter = param->id};
    if (param->ramps && start != end) {
        e.eventType = kParameterEvent_Ramped;
        e.eventValues.ramp.startBufferOffset = (SInt32)from;
        e.eventValues.ramp.durationInFrames = to - from;
        e.eventValues.ramp.startValue = (float)(param->min + start * span);
        e.eventValues.ramp.endValue = (float)(param->min + end * span);
    } else {
        e.eventType = kParameterEvent_Immediate;
        e.eventValues.immediate.bufferOffset = from;
        e.eventValues.immediate.value = (float)(param->min + start * span);
    }
    return e;
}

// Schedules a block's edits and automation, each at its own frame.
static void move_params(AuPlugin *au, const PluginTime *now, uint32_t n) {
    AudioUnitParameterEvent events[MOST_EVENTS];
    uint32_t count = 0;
    PluginEdit edit;
    while (count < MOST_EVENTS && plugin_next_edit(&au->base, &edit)) {
        const PluginParam *param = plugin_param(&au->base, edit.id);
        if (param) events[count++] = event_at(param, 0, n, edit.value, edit.value);
    }
    schedule(au, events, count);
    const Autos *a = plugin_lanes(&au->base, now);
    if (!a) return;
    uint32_t slot = atomic_load_explicit(&au->base.slot, memory_order_relaxed);
    for (uint32_t i = 0; i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_PLUGIN || lane->slot != slot) continue;
        const PluginParam *param = plugin_param(&au->base, lane->param);
        if (!param) continue;
        count = 0;
        float last = -1;
        for (uint32_t from = 0, to; from < n; from = to) {
            to = autos_step(a, now->pos, now->rolling, from, n);
            float start = lane_height(a, lane, now->rolling ? now->pos + from : now->pos, false);
            float end = now->rolling ? lane_height(a, lane, now->pos + to, true) : start;
            if (start == last && end == last) continue; // it already stands there
            last = end;
            events[count++] = event_at(param, from, to, start, end);
            if (count == MOST_EVENTS) {
                schedule(au, events, count);
                count = 0;
            }
        }
        schedule(au, events, count);
    }
}

static OSStatus au_render(Plugin *p, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n) {
    AuPlugin *au = (AuPlugin *)p;
    if (au->stuck) return kAudioUnitErr_FormatNotSupported; // so the dry signal passes
    move_params(au, now, n);
    au->in = in;
    au->in_frames = n;
    tell_time(au, now, n);
    struct {
        UInt32 count;
        AudioBuffer bufs[2];
    } list = {au->channels, {{1, n * sizeof(float), out[0]}, {1, n * sizeof(float), out[1]}}};
    // A bounce has no place in real time.
    AudioTimeStamp ts = {.mSampleTime = au->sample_time, .mHostTime = p->offline ? 0 : AudioGetCurrentHostTime(),
                         .mFlags = kAudioTimeStampSampleTimeValid | (p->offline ? 0 : kAudioTimeStampHostTimeValid)};
    AudioUnitRenderActionFlags flags = 0;
    OSStatus st = AudioUnitRender(au->unit, &flags, &ts, 0, n, (AudioBufferList *)&list);
    au->sample_time += n;
    // A unit may answer with buffers of its own instead of filling ours.
    for (uint32_t s = 0; st == noErr && s < au->channels; s++)
        if (list.bufs[s].mData != out[s]) memcpy(out[s], list.bufs[s].mData, n * sizeof(float));
    if (st == noErr && au->channels == 1) memcpy(out[1], out[0], n * sizeof(float));
    return st;
}

static OSStatus au_midi(Plugin *p, const DawMidi *e) {
    return MusicDeviceMIDIEvent(((AuPlugin *)p)->unit, e->status, e->a, e->b, e->offset);
}

// Latency, tail and reset, on the main thread

// Zero for a unit that does not have the property. In seconds.
static double seconds_of(AuPlugin *au, AudioUnitPropertyID property, const char *op) {
    Float64 value = 0;
    UInt32 size = sizeof value;
    OSStatus st = AudioUnitGetProperty(au->unit, property, kAudioUnitScope_Global, 0, &value, &size);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", op, st, au->base.id, @"taken for 0");
    return st == noErr && value > 0 ? value : 0;
}

static uint32_t au_latency(Plugin *p) {
    return (uint32_t)fmin(round(seconds_of((AuPlugin *)p, kAudioUnitProperty_Latency, "au.latency") * engine_rate()), UINT32_MAX);
}

static double au_tail(Plugin *p) { return seconds_of((AuPlugin *)p, kAudioUnitProperty_TailTime, "au.tail"); }

static void au_silence(Plugin *p) {
    OSStatus st = AudioUnitReset(((AuPlugin *)p)->unit, kAudioUnitScope_Global, 0);
    if (st != noErr) plugin_log("warn", "au.reset", st, p->id, @"may carry sound over");
}

static OSStatus set_up(AuPlugin *au);

static void au_reset(Plugin *p, bool offline) {
    AuPlugin *au = (AuPlugin *)p;
    if (au->stuck || au->rate != engine_rate()) {
        OSStatus set = AudioUnitUninitialize(au->unit);
        if (set == noErr) set = set_up(au);
        au->stuck = set != noErr;
        if (set != noErr) plugin_log("warn", "au.rate", set, p->id, @"does not run at this sample rate: the sound passes it");
    }
    UInt32 on = offline;
    OSStatus st = AudioUnitSetProperty(au->unit, kAudioUnitProperty_OfflineRender, kAudioUnitScope_Global, 0, &on, sizeof on);
    // Many units have no such property, because they render the same either way.
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.offline", st, p->id, offline ? @"renders as in real time" : @"may still render as offline");
    au_silence(p);
    au->sample_time = 0;
}

// Called on any thread.
static void latency_changed(void *ctx, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    (void)unit, (void)property, (void)scope, (void)element;
    atomic_store(&((AuPlugin *)ctx)->base.latency_changed, true);
}

static void preset_changed(void *ctx, AudioUnit unit, AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    (void)unit, (void)property, (void)scope, (void)element;
    atomic_store(&((AuPlugin *)ctx)->base.changed, true);
}

// Parameters, on the main thread

static void describe_params(AuPlugin *au) {
    UInt32 size = 0;
    OSStatus st = AudioUnitGetPropertyInfo(au->unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, &size, NULL);
    if (st == kAudioUnitErr_InvalidProperty || size == 0) return;
    AudioUnitParameterID *ids = st == noErr ? malloc(size) : NULL;
    if (ids) st = AudioUnitGetProperty(au->unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, ids, &size);
    if (st != noErr || !ids) {
        plugin_log("warn", "au.params", st, au->base.id, @"its parameters cannot be automated");
        free(ids);
        return;
    }
    uint32_t count = size / sizeof *ids;
    if (plugin_reserve_params(&au->base, count)) {
        for (uint32_t i = 0; i < count && au->base.param_count < MAX_PARAMS; i++) {
            AudioUnitParameterInfo info = {0};
            UInt32 bytes = sizeof info;
            st = AudioUnitGetProperty(au->unit, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global, ids[i], &info, &bytes);
            if (st != noErr) {
                plugin_log("warn", "au.param", st, au->base.id, [NSString stringWithFormat:@"parameter %u has no description", (unsigned)ids[i]]);
                continue;
            }
            bool named = info.flags & kAudioUnitParameterFlag_HasCFNameString && info.cfNameString;
            PluginParam *p = &au->base.params[au->base.param_count];
            if (!named || !CFStringGetCString(info.cfNameString, p->name, sizeof p->name, kCFStringEncodingUTF8)) strlcpy(p->name, info.name, sizeof p->name);
            if (named && info.flags & kAudioUnitParameterFlag_CFNameRelease) CFRelease(info.cfNameString);
            if (!(info.flags & kAudioUnitParameterFlag_IsWritable) || !(info.maxValue > info.minValue)) continue;
            p->id = ids[i];
            p->min = info.minValue;
            p->max = info.maxValue;
            p->ramps = info.flags & kAudioUnitParameterFlag_CanRamp;
            au->base.param_count++;
        }
    }
    free(ids);
}

static double height_of(const PluginParam *param, double value) { return fmax(0, fmin(1, (value - param->min) / (param->max - param->min))); }

static double au_get(Plugin *p, const PluginParam *param) {
    AudioUnitParameterValue value = param->min;
    OSStatus st = AudioUnitGetParameter(((AuPlugin *)p)->unit, param->id, kAudioUnitScope_Global, 0, &value);
    if (st != noErr) plugin_log("warn", "au.param_get", st, p->id, @(param->name));
    return height_of(param, value);
}

static AudioUnitEvent param_event(AuPlugin *au, AudioUnitEventType type, uint32_t id) {
    AudioUnitEvent e = {.mEventType = type};
    e.mArgument.mParameter = (AudioUnitParameter){au->unit, id, kAudioUnitScope_Global, 0};
    return e;
}

static void au_show(Plugin *p, const PluginParam *param, double value) {
    (void)value; // an editor asks the unit itself
    AuPlugin *au = (AuPlugin *)p;
    AudioUnitEvent e = param_event(au, kAudioUnitEvent_ParameterValueChange, param->id);
    if (au->listener) AUEventListenerNotify(au->listener, au, &e); // everyone but our own listener
}

#define MOST_WATCHED 1024
static const AudioUnitEventType WATCHED[] = {kAudioUnitEvent_BeginParameterChangeGesture, kAudioUnitEvent_ParameterValueChange, kAudioUnitEvent_EndParameterChangeGesture};

// Hears what the unit's editor does to its parameters.
static void watch_params(AuPlugin *au) {
    Plugin *base = &au->base;
    OSStatus st = AUEventListenerCreateWithDispatchQueue(&au->listener, 0.02f, 0.02f, dispatch_get_main_queue(),
                                                         ^(void *object, const AudioUnitEvent *e, UInt64 time, AudioUnitParameterValue value) {
        (void)time;
        if (object != au) return; // the listener is disposed of before `au` is freed
        const PluginParam *param = plugin_param(base, e->mArgument.mParameter.mParameterID);
        if (!param) return;
        uint32_t phase = e->mEventType == kAudioUnitEvent_BeginParameterChangeGesture ? DAW_EDIT_BEGIN
                       : e->mEventType == kAudioUnitEvent_EndParameterChangeGesture ? DAW_EDIT_END : DAW_EDIT_CHANGE;
        plugin_edited(base, param->id, phase, height_of(param, value));
    });
    for (uint32_t i = 0; st == noErr && i < base->param_count && i < MOST_WATCHED; i++)
        for (size_t k = 0; st == noErr && k < sizeof WATCHED / sizeof *WATCHED; k++) {
            AudioUnitEvent e = param_event(au, WATCHED[k], base->params[i].id);
            st = AUEventListenerAddEventType(au->listener, au, &e);
        }
    if (st != noErr) plugin_log("warn", "au.listen", st, base->id, @"moves in its editor cannot be recorded");
}

static NSDictionary *au_save(Plugin *p, OSStatus *status) {
    CFPropertyListRef info = NULL;
    UInt32 size = sizeof info;
    *status = AudioUnitGetProperty(((AuPlugin *)p)->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &info, &size);
    id state = CFBridgingRelease(info);
    return *status == noErr && [state isKindOfClass:NSDictionary.class] ? state : nil;
}

// An open editor shows new values only if somebody tells it to.
static void show_all(AudioUnit unit) {
    AudioUnitParameter any = {unit, kAUParameterListener_AnyParameter, kAudioUnitScope_Global, 0};
    AUParameterListenerNotify(NULL, NULL, &any);
}

static OSStatus au_restore(Plugin *p, NSDictionary *state) {
    CFPropertyListRef info = (__bridge CFPropertyListRef)state;
    AudioUnit unit = ((AuPlugin *)p)->unit;
    OSStatus st = AudioUnitSetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &info, sizeof info);
    if (st == noErr) show_all(unit);
    return st;
}

// `use` gets the unit's own presets, which last no longer than that. Most units have none.
static void with_presets(AuPlugin *au, void (^use)(const AUPreset *const *all, CFIndex count)) {
    CFArrayRef list = NULL;
    UInt32 size = sizeof list;
    OSStatus st = AudioUnitGetProperty(au->unit, kAudioUnitProperty_FactoryPresets, kAudioUnitScope_Global, 0, &list, &size);
    if (st != noErr || !list) {
        if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.presets", st, au->base.id, @"taken for none");
        return;
    }
    CFIndex count = CFArrayGetCount(list);
    const AUPreset **all = calloc((size_t)count + 1, sizeof *all);
    if (all) {
        CFArrayGetValues(list, CFRangeMake(0, count), (const void **)all);
        use(all, count);
    }
    free(all);
    CFRelease(list);
}

static NSArray<NSString *> *au_presets(Plugin *p) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    with_presets((AuPlugin *)p, ^(const AUPreset *const *all, CFIndex count) {
        for (CFIndex i = 0; i < count; i++) [names addObject:[(__bridge NSString *)all[i]->presetName copy] ?: @""];
    });
    return names;
}

static OSStatus au_load_preset(Plugin *p, uint32_t ix) {
    __block OSStatus st = DAW_ERR_LIMIT;
    AudioUnit unit = ((AuPlugin *)p)->unit;
    with_presets((AuPlugin *)p, ^(const AUPreset *const *all, CFIndex count) {
        if ((CFIndex)ix < count) st = AudioUnitSetProperty(unit, kAudioUnitProperty_PresentPreset, kAudioUnitScope_Global, 0, all[ix], sizeof(AUPreset));
    });
    if (st == noErr) show_all(unit);
    return st;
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
    OSStatus st = au->listener ? AUListenerDispose(au->listener) : noErr;
    if (st != noErr) plugin_log("warn", "au.unlisten", st, p->id, @"");
    st = AudioUnitRemovePropertyListenerWithUserData(au->unit, kAudioUnitProperty_Latency, latency_changed, au);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.unlisten", st, p->id, @"latency");
    st = AudioUnitRemovePropertyListenerWithUserData(au->unit, kAudioUnitProperty_PresentPreset, preset_changed, au);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.unlisten", st, p->id, @"preset");
    st = AudioUnitUninitialize(au->unit);
    if (st != noErr) plugin_log("warn", "au.uninitialize", st, p->id, @"");
    st = AudioComponentInstanceDispose(au->unit);
    if (st != noErr) plugin_log("warn", "au.dispose", st, p->id, @"");
    plugin_free(p);
}

static const PluginKind AU_KIND = {
    .render = au_render, .midi = au_midi, .save = au_save, .restore = au_restore, .presets = au_presets, .load_preset = au_load_preset, .get = au_get, .show = au_show,
    .latency = au_latency, .tail = au_tail, .reset = au_reset, .silence = au_silence,
    .open_view = au_open_view, .close_view = au_close_view, .destroy = au_destroy,
};

// Some take a stereo format although they fill one channel, so what they say they can do comes first.
static bool gives_stereo(AudioUnit unit) {
    AUChannelInfo can[64] = {{0}};
    UInt32 size = 0; // asked for first: not every unit says how much of a larger room it filled
    if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_SupportedNumChannels, kAudioUnitScope_Global, 0, &size, NULL) != noErr || size > sizeof can) return true;
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_SupportedNumChannels, kAudioUnitScope_Global, 0, can, &size) != noErr || size < sizeof *can) return true;
    for (UInt32 i = 0; i < size / sizeof *can; i++)
        if (can[i].outChannels == 2 || can[i].outChannels < 0) return true; // below 0 is any number
    return false;
}

static OSStatus set_up(AuPlugin *au) {
    AudioUnit unit = au->unit;
    AudioStreamBasicDescription fmt = {engine_rate(), kAudioFormatLinearPCM, kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                       4, 1, 4, 2, 32, 0};
    UInt32 most = CHUNK;
    AURenderCallbackStruct input = {feed, au};
    // An instrument is played, not fed. Any inputs it has are optional and stay unconnected.
    bool fed = !au->base.instrument;
    OSStatus st = fed ? AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt) : noErr;
    au->channels = 2;
    if (!fed && !gives_stereo(unit)) st = kAudioUnitErr_FormatNotSupported;
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof fmt);
    if (st != noErr && !fed) { // some give one channel only
        AudioStreamBasicDescription mono = fmt;
        mono.mChannelsPerFrame = au->channels = 1;
        if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &mono, sizeof mono) == noErr) {
            st = noErr;
            plugin_log("info", "au.layout", 1, au->base.id, @"gives one channel, which is heard on both sides");
        }
    }
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &most, sizeof most);
    if (st == noErr && fed) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &input, sizeof input);
    if (st != noErr) return st;
    au->rate = engine_rate();
    double beat;
    atomic_store(&au->host.tempo, tempo_at(engine_position(), &beat)); // it may ask before the first block
    DawSignature bar = signature_at(beat);
    atomic_store(&au->host.bar_beats, bar.beats);
    atomic_store(&au->host.bar_unit, bar.unit);
    HostCallbackInfo host = {.hostUserData = au, .beatAndTempoProc = beat_and_tempo, .musicalTimeLocationProc = musical_time,
                             .transportStateProc = transport_state, .transportStateProc2 = transport_state_2};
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
    plugin_init(&au->base, &AU_KIND, id, au_plays(id, true));
    au->unit = unit;
    st = set_up(au);
    if (st != noErr) {
        au_destroy(&au->base);
        created(NULL, st);
        return;
    }
    describe_params(au);
    watch_params(au);
    st = AudioUnitAddPropertyListener(unit, kAudioUnitProperty_Latency, latency_changed, au);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.listen", st, id, @"a change of its latency goes unnoticed");
    st = AudioUnitAddPropertyListener(unit, kAudioUnitProperty_PresentPreset, preset_changed, au);
    if (st != noErr && st != kAudioUnitErr_InvalidProperty) plugin_log("warn", "au.listen", st, id, @"presets loaded in its editor may go unnoticed");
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
