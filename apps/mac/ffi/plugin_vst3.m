// VST3 bundles: finding and loading them, and running one effect class from them.
#include "plugins.h"
#include "vst3_host.h"
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_BUSES 64
#define MAX_SLIDERS 200
#define PARAM_STEP 32 // moving automation is told at least this often

enum { kRealtime = 0, kOffline = 2 }; // ProcessModes

// A class found while scanning. Its bundle stays loaded until shutdown.
typedef struct {
    TUID cid;
    IPluginFactory *factory;
    bool instrument, effect; // or both
} Found;

static Found *classes;
static size_t class_count;
static CFMutableArrayRef modules;   // CFBundleRef
static CFMutableArrayRef factories; // IPluginFactory *, one reference each

struct Vst3;
typedef struct {
    IComponentHandler iface;
    struct Vst3 *owner;
} Handler;
typedef struct {
    IPlugFrame iface;
    struct Vst3 *owner;
} Frame;

typedef struct Vst3 {
    Plugin base;
    struct Vst3 *next;
    IComponent *component;
    IAudioProcessor *processor;
    IEditController *controller; // may be NULL
    bool own_controller;         // a separate object, not another face of the component
    bool active;
    IConnectionPoint *component_end, *controller_end;
    IPlugView *view;
    __unsafe_unretained NSView *sliders; // instead of a view of its own
    __unsafe_unretained NSView *view_parent;
    Handler handler;
    Frame frame;
    _Atomic int32_t restarts; // what it asked for with restartComponent, on any thread
    int32_t buses[2];
    int32_t channels; // of its main output: 2, or 1, which is heard on both sides
    // Which parameter a channel's controller moves. Written by the main thread.
    _Atomic uint32_t mapping[16][kCountCtrlNumber];
    Events *events; // of instruments
    // Audio thread only.
    AudioBusBuffers io[2][MAX_BUSES];
    float input[2][CHUNK];
    ParamChanges in_changes, out_changes;
    ProcessContext context;
} Vst3;

static Vst3 *running;           // main thread: every one there is
static _Atomic bool restarted;  // some of them has `restarts`

static void let_go(void *object) {
    if (object) ((FUnknown *)object)->v->release(object);
}

static void *face_of(void *object, const TUID iid) {
    void *out = NULL;
    return object && ((FUnknown *)object)->v->query(object, iid, &out) == kResultOk ? out : NULL;
}

static bool fine(tresult r) { return r == kResultOk || r == kNotImplemented; }

static OSStatus failed(const char *id, NSString *call, tresult r) {
    plugin_log("warn", "vst3.call", r, id, call);
    return DAW_ERR_VST3;
}

// Scanning

static NSString *text_of(const char *s, size_t cap) {
    NSData *bytes = [NSData dataWithBytes:s length:strnlen(s, cap)];
    return [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:bytes encoding:NSISOLatin1StringEncoding];
}

static void add_classes(IPluginFactory *factory, NSString *fallback_maker, PluginFound found) {
    IPluginFactory *second = face_of(factory, IID_IPluginFactory2);
    PFactoryInfo info = {0};
    if (factory->v->get_factory_info(factory, &info) == kResultOk && info.vendor[0]) fallback_maker = text_of(info.vendor, sizeof info.vendor);
    int32_t count = factory->v->count_classes(factory);
    for (int32_t i = 0; i < count; i++) {
        PClassInfo2 c = {0};
        tresult r = second ? second->v->get_class_info2(second, i, &c) : factory->v->get_class_info(factory, i, (PClassInfo *)&c);
        if (r != kResultOk || strncmp(c.category, "Audio Module Class", sizeof c.category) != 0) continue;
        NSString *kinds = text_of(c.sub_categories, sizeof c.sub_categories);
        bool instrument = [kinds containsString:@"Instrument"], effect = !instrument || [kinds containsString:@"Fx"];
        Found *more = realloc(classes, (class_count + 1) * sizeof *classes);
        if (!more) {
            daw_log("error", "vst3.scan", DAW_ERR_NO_MEMORY, "");
            break;
        }
        classes = more;
        classes[class_count] = (Found){.factory = factory, .instrument = instrument, .effect = effect};
        memcpy(classes[class_count++].cid, c.cid, sizeof(TUID));
        NSMutableString *id = [NSMutableString stringWithString:@"vst3:"];
        for (size_t b = 0; b < sizeof(TUID); b++) [id appendFormat:@"%02x", (uint8_t)c.cid[b]];
        if (!found) continue;
        PluginEntry *e = [PluginEntry new];
        e.id = id;
        e.name = text_of(c.name, sizeof c.name);
        e.maker = c.vendor[0] ? text_of(c.vendor, sizeof c.vendor) : fallback_maker;
        e.kind = kinds.length ? [@"VST3 " stringByAppendingString:[kinds stringByReplacingOccurrencesOfString:@"|" withString:@" "]] : @"VST3 effect";
        e.role = instrument && effect ? @"both" : instrument ? @"instrument" : @"effect";
        found(e);
    }
    let_go(second);
}

static bool load_bundle(NSURL *url, PluginFound found) {
    // Logged before any of the plugin's code runs, so a crash in it names the culprit.
    daw_log("info", "vst3.load", 0, url.path.UTF8String);
    CFBundleRef bundle = CFBundleCreate(NULL, (__bridge CFURLRef)url);
    CFErrorRef error = NULL;
    if (!bundle || !CFBundleLoadExecutableAndReturnError(bundle, &error)) {
        NSError *why = CFBridgingRelease(error);
        daw_log("warn", "vst3.load", (int32_t)why.code, (why.localizedDescription ?: @"not a bundle").UTF8String);
        if (bundle) CFRelease(bundle);
        return false;
    }
    bool (*entry)(CFBundleRef) = CFBundleGetFunctionPointerForName(bundle, CFSTR("bundleEntry"));
    void *(*get_factory)(void) = CFBundleGetFunctionPointerForName(bundle, CFSTR("GetPluginFactory"));
    IPluginFactory *factory = entry && get_factory && entry(bundle) ? get_factory() : NULL;
    if (!factory) {
        // Left loaded: code that has started may not survive being unmapped.
        daw_log("warn", "vst3.load", DAW_ERR_VST3, "no bundleEntry, no GetPluginFactory, or they failed");
        CFRelease(bundle);
        return false;
    }
    CFArrayAppendValue(modules, bundle);
    CFRelease(bundle);
    CFArrayAppendValue(factories, factory);
    IPluginFactory *third = face_of(factory, IID_IPluginFactory3);
    if (third) {
        tresult r = third->v->set_host_context(third, vst3_host());
        if (!fine(r)) daw_log("warn", "vst3.host_context", r, url.path.UTF8String);
        let_go(third);
    }
    add_classes(factory, url.lastPathComponent.stringByDeletingPathExtension, found);
    return true;
}

bool vst3_bring(NSString *path, PluginFound found) {
    static NSMutableSet<NSString *> *tried;
    if (!modules) {
        modules = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
        factories = CFArrayCreateMutable(NULL, 0, NULL);
        vst3_warm_pool();
        tried = [NSMutableSet set];
    }
    if ([tried containsObject:path]) return false;
    [tried addObject:path];
    return load_bundle([NSURL fileURLWithPath:path], found);
}

// A bundle is another one once its version or its program is.
static NSString *stamp_of(NSURL *url) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[url URLByAppendingPathComponent:@"Contents/Info.plist"] error:NULL];
    NSString *program = [info[@"CFBundleExecutable"] isKindOfClass:NSString.class] ? info[@"CFBundleExecutable"] : @"";
    NSString *path = [[url URLByAppendingPathComponent:@"Contents/MacOS"] URLByAppendingPathComponent:program].path;
    NSDate *when = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL].fileModificationDate;
    return [NSString stringWithFormat:@"%@ %.0f", info[@"CFBundleVersion"] ?: @"", when.timeIntervalSince1970];
}

uint32_t vst3_scan(PluginFound found) {
    uint32_t count = 0;
    NSArray<NSString *> *roots = @[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Audio/Plug-Ins/VST3"], @"/Library/Audio/Plug-Ins/VST3"];
    for (NSString *root in roots) {
        BOOL folder = NO;
        if (![NSFileManager.defaultManager fileExistsAtPath:root isDirectory:&folder] || !folder) {
            daw_log("debug", "vst3.scan", 0, [root stringByAppendingString:@" does not exist"].UTF8String);
            continue;
        }
        NSDirectoryEnumerator<NSURL *> *each =
            [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:root] includingPropertiesForKeys:nil
                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                             errorHandler:^BOOL(NSURL *url, NSError *why) {
                                                 daw_log("warn", "vst3.scan", (int32_t)why.code, url.path.UTF8String);
                                                 return YES;
                                             }];
        for (NSURL *url in each) {
            if ([url.pathExtension caseInsensitiveCompare:@"vst3"] != NSOrderedSame) continue;
            [each skipDescendants];
            PluginEntry *e = [PluginEntry new];
            e.id = e.maker = @"";
            e.name = url.lastPathComponent.stringByDeletingPathExtension;
            e.kind = @"VST3";
            e.role = @"both";
            e.place = url.path;
            e.stamp = stamp_of(url);
            found(e);
            count++;
        }
    }
    return count;
}

void vst3_unload(void) {
    for (CFIndex i = 0; factories && i < CFArrayGetCount(factories); i++) let_go((void *)CFArrayGetValueAtIndex(factories, i));
    for (CFIndex i = 0; modules && i < CFArrayGetCount(modules); i++) {
        CFBundleRef bundle = (CFBundleRef)CFArrayGetValueAtIndex(modules, i);
        bool (*leave)(void) = CFBundleGetFunctionPointerForName(bundle, CFSTR("bundleExit"));
        if (leave && !leave()) daw_log("warn", "vst3.exit", DAW_ERR_VST3, "bundleExit reported a failure");
    }
    // The code stays mapped: the process is about to end, and plugins may still own threads.
    if (factories) CFRelease(factories);
    if (modules) CFRelease(modules);
    factories = modules = NULL;
    free(classes);
    classes = NULL;
    class_count = 0;
}

// What the plugin calls back

static uint32_t kept(void *self) {
    (void)self;
    return 1000; // lives in its Vst3
}

static tresult handler_query(void *self, const TUID iid, void **out) {
    bool known = vst3_same(iid, IID_FUnknown) || vst3_same(iid, IID_IComponentHandler);
    *out = known ? self : NULL;
    return known ? kResultOk : kNoInterface;
}

static Vst3 *owner_of_handler(void *self) { return ((Handler *)self)->owner; }

// Plugins are to call these on the main thread, but some do it while they render or from a thread of
// their own. So they only leave a message.

static tresult begin_edit(void *self, uint32_t id) {
    plugin_edited(&owner_of_handler(self)->base, id, DAW_EDIT_BEGIN, 0);
    return kResultOk;
}

static tresult perform_edit(void *self, uint32_t id, double value) {
    Plugin *p = &owner_of_handler(self)->base;
    bool taken = plugin_push_edit(p, id, value);
    plugin_edited(p, id, DAW_EDIT_CHANGE, value);
    return taken ? kResultOk : kResultFalse;
}

static tresult end_edit(void *self, uint32_t id) {
    plugin_edited(&owner_of_handler(self)->base, id, DAW_EDIT_END, 0);
    return kResultOk;
}

static tresult restart_component(void *self, int32_t flags) {
    Vst3 *p = owner_of_handler(self);
    if (flags & kLatencyChanged) atomic_store(&p->base.latency_changed, true);
    if (flags & kParamValuesChanged) atomic_store(&p->base.changed, true);
    atomic_fetch_or(&p->restarts, flags & (kReloadComponent | kIoChanged | kMidiCCAssignmentChanged));
    if (flags & (kReloadComponent | kIoChanged | kMidiCCAssignmentChanged)) atomic_store(&restarted, true);
    return flags & (kReloadComponent | kIoChanged) ? kNotImplemented : kResultOk;
}

static const struct IComponentHandlerTable HANDLER = {handler_query, kept, kept, begin_edit, perform_edit, end_edit, restart_component};

static tresult frame_query(void *self, const TUID iid, void **out) {
    bool known = vst3_same(iid, IID_FUnknown) || vst3_same(iid, IID_IPlugFrame);
    *out = known ? self : NULL;
    return known ? kResultOk : kNoInterface;
}

static tresult resize_view(void *self, IPlugView *view, ViewRect *size) {
    Vst3 *p = ((Frame *)self)->owner;
    if (!p->view_parent || !size) return kResultFalse;
    [p->view_parent setFrameSize:NSMakeSize(size->right - size->left, size->bottom - size->top)]; // the window follows
    return view->v->on_size(view, size);
}

static const struct IPlugFrameTable FRAME = {frame_query, kept, kept, resize_view};

// Rendering

// The points of one lane in a block. A plugin draws straight lines between points, from the last of
// the block before on, so a jump takes two of them on neighbouring frames.
static void follow_lane(ParamQueue *q, const Autos *a, const DawLane *lane, const PluginTime *now, uint32_t n) {
    if (!now->rolling) {
        param_queue_put(q, 0, lane_height(a, lane, now->pos, false));
        return;
    }
    float last = -1;
    bool flat = false; // `last` still held where the stretch before this one began
    for (uint32_t from = 0, to; from < n; from = to) {
        to = autos_step(a, now->pos, true, from, n);
        if (to > from + PARAM_STEP) to = from + PARAM_STEP;
        float value = lane_height(a, lane, now->pos + from, false);
        if (from > 0) {
            float before = lane_height(a, lane, now->pos + from, true);
            if (before != value) param_queue_put(q, (int32_t)from - 1, lane_height(a, lane, now->pos + from - 1, false));
        }
        // Where the lane stands still its first and last point will do.
        float next = lane_height(a, lane, now->pos + to, true);
        if (value != last || !flat || next != value) param_queue_put(q, (int32_t)from, value);
        flat = value == last && next == value;
        last = value;
    }
    if (n > 1) param_queue_put(q, (int32_t)n - 1, lane_height(a, lane, now->pos + n - 1, false));
}

static void move_params(Vst3 *p, const PluginTime *now, uint32_t n) {
    uint32_t automated = 0;
    const Autos *a = plugin_lanes(&p->base, now);
    uint32_t slot = atomic_load_explicit(&p->base.slot, memory_order_relaxed);
    for (uint32_t i = 0; a && i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_PLUGIN || lane->slot != slot || !plugin_param(&p->base, lane->param)) continue;
        ParamQueue *q = param_changes_queue(&p->in_changes, lane->param);
        if (!q) break;
        q->count = 0; // the lane decides, not a controller
        follow_lane(q, a, lane, now, n);
        automated |= 1u << i % 32;
    }
    PluginEdit edit;
    while (p->in_changes.count < PARAM_QUEUES && plugin_next_edit(&p->base, &edit)) {
        bool led = false;
        for (uint32_t i = 0; automated && i < a->count && !led; i++) led = a->lanes[i].kind == DAW_AUTO_PLUGIN && a->lanes[i].slot == slot && a->lanes[i].param == edit.id;
        ParamQueue *q = led ? NULL : param_changes_queue(&p->in_changes, edit.id);
        if (q) param_queue_put(q, 0, edit.value);
    }
}

// Notes are events. What else a keyboard sends moves the parameter that the plugin has chosen for it, if
// any. Offsets are those of the next `render`.
static OSStatus vst3_midi(Plugin *base, const DawMidi *e) {
    Vst3 *p = (Vst3 *)base;
    int16_t channel = e->status & 0xf, controller = -1;
    double value = 0;
    Event event = {.offset = (int32_t)e->offset};
    switch (e->status & 0xf0) {
    case 0x90:
        if (e->b > 0) {
            event.type = kNoteOnEvent;
            event.on.channel = channel;
            event.on.pitch = e->a;
            event.on.velocity = (float)e->b / 127;
            event.on.note_id = -1;
            return events_add(p->events, &event) ? noErr : DAW_ERR_LIMIT;
        } // fall through: a start without velocity is an end
    case 0x80:
        event.type = kNoteOffEvent;
        event.off.channel = channel;
        event.off.pitch = e->a;
        event.off.velocity = (e->status & 0xf0) == 0x80 ? (float)e->b / 127 : 0;
        event.off.note_id = -1;
        return events_add(p->events, &event) ? noErr : DAW_ERR_LIMIT;
    case 0xa0:
        event.type = kPolyPressureEvent;
        event.poly_pressure.channel = channel;
        event.poly_pressure.pitch = e->a;
        event.poly_pressure.pressure = (float)e->b / 127;
        event.poly_pressure.note_id = -1;
        return events_add(p->events, &event) ? noErr : DAW_ERR_LIMIT;
    case 0xb0:
        controller = e->a & 127;
        value = (double)e->b / 127;
        break;
    case 0xd0:
        controller = kAfterTouch;
        value = (double)e->a / 127;
        break;
    case 0xe0:
        controller = kPitchBend;
        value = (double)((e->b & 127) << 7 | (e->a & 127)) / 16383;
        break;
    default:
        return noErr;
    }
    uint32_t id = atomic_load_explicit(&p->mapping[channel][controller], memory_order_relaxed);
    if (id == kNoParamId) return noErr;
    ParamQueue *q = param_changes_queue(&p->in_changes, id);
    if (q) param_queue_put(q, (int32_t)e->offset, value);
    return q ? noErr : DAW_ERR_LIMIT;
}

static void tell_time(Vst3 *p, const PluginTime *now) {
    ProcessContext *c = &p->context;
    uint64_t from = 0, to = 0;
    bool cycling = !now->offline && engine_cycle(&from, &to), recording = now->rolling && !now->offline && engine_recording();
    double beats = now->beat, from_beat = 0, to_beat = 0;
    if (cycling) tempo_at(from, &from_beat), tempo_at(to, &to_beat);
    c->state = kProjectTimeMusicValid | kBarPositionValid | kTempoValid | kTimeSigValid | kContTimeValid | (now->rolling ? kPlaying : 0)
             | (cycling ? kCycleActive | kCycleValid : 0) | (recording ? kRecording : 0) | (p->base.offline ? 0 : kSystemTimeValid);
    c->sample_rate = DAW_SAMPLE_RATE;
    c->project_samples = (int64_t)now->pos;
    c->system_time = p->base.offline ? 0 : (int64_t)AudioConvertHostTimeToNanos(AudioGetCurrentHostTime());
    c->project_beats = beats;
    c->bar_beats = now->bar.beat;
    c->cycle_start_beats = from_beat;
    c->cycle_end_beats = to_beat;
    c->tempo = now->tempo;
    c->time_sig_num = (int32_t)now->bar.beats;
    c->time_sig_den = (int32_t)now->bar.unit;
}

static OSStatus vst3_render(Plugin *base, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n) {
    Vst3 *p = (Vst3 *)base;
    // Copied, because the interface lets a plugin write to its input.
    for (int s = 0; s < 2; s++) memcpy(p->input[s], in[s], n * sizeof(float));
    // An instrument's inputs are side chains, if it has any.
    float *from[2] = {p->input[0], p->input[1]}, *to[2] = {out[0], out[1]};
    if (!base->instrument) p->io[kInput][0] = (AudioBusBuffers){2, 0, from};
    p->io[kOutput][0] = (AudioBusBuffers){p->channels, 0, to};
    move_params(p, now, n);
    tell_time(p, now);
    for (int32_t i = 0; p->events && i < p->events->count; i++) p->events->events[i].beats = now->beat + (now->rolling ? (uint32_t)p->events->events[i].offset : 0) * now->tempo / 60 / DAW_SAMPLE_RATE;
    ProcessData data = {
        .process_mode = base->offline ? kOffline : kRealtime,
        .samples = (int32_t)n,
        .num_inputs = p->buses[kInput],
        .num_outputs = p->buses[kOutput],
        .inputs = p->buses[kInput] ? p->io[kInput] : NULL,
        .outputs = p->io[kOutput],
        .in_params = &p->in_changes,
        .out_params = &p->out_changes,
        .in_events = p->events ? &p->events->iface : vst3_no_events(),
        .out_events = vst3_no_events(),
        .context = &p->context,
    };
    vst3_rendering(true);
    tresult r = p->active ? p->processor->v->process(p->processor, &data) : kResultFalse; // it may not have come back from a reset
    vst3_rendering(false);
    p->context.continuous_samples += n;
    param_changes_init(&p->in_changes);
    param_changes_init(&p->out_changes);
    if (p->events) p->events->count = 0;
    if (r != kResultOk) return DAW_ERR_VST3;
    if (p->channels == 1) memcpy(out[1], out[0], n * sizeof(float));
    return noErr;
}

// Latency, tail and reset, on the main thread

static uint32_t vst3_latency(Plugin *base) {
    IAudioProcessor *a = ((Vst3 *)base)->processor;
    return a->v->get_latency(a);
}

static double vst3_tail(Plugin *base) {
    IAudioProcessor *a = ((Vst3 *)base)->processor;
    uint32_t frames = a->v->get_tail(a);
    return frames == UINT32_MAX ? HUGE_VAL : (double)frames / DAW_SAMPLE_RATE;
}

static OSStatus start(Vst3 *p, bool offline) {
    const char *id = p->base.id;
    ProcessSetup setup = {.process_mode = offline ? kOffline : kRealtime, .max_samples = CHUNK, .sample_rate = DAW_SAMPLE_RATE};
    tresult r = p->processor->v->setup_processing(p->processor, &setup);
    if (!fine(r)) return failed(id, @"IAudioProcessor.setupProcessing", r);
    r = p->component->v->set_active(p->component, 1);
    if (!fine(r)) return failed(id, @"IComponent.setActive", r);
    p->active = true;
    r = p->processor->v->set_processing(p->processor, 1);
    if (!fine(r)) return failed(id, @"IAudioProcessor.setProcessing", r);
    p->context.continuous_samples = 0;
    return noErr;
}

static void stop(Vst3 *p) {
    if (!p->active) return;
    p->active = false;
    p->processor->v->set_processing(p->processor, 0);
    tresult r = p->component->v->set_active(p->component, 0);
    if (!fine(r)) failed(p->base.id, @"IComponent.setActive", r);
}

// Meant for just this, and lighter than taking its memory away and giving it back.
static void vst3_silence(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
    if (!p->active) return;
    p->processor->v->set_processing(p->processor, 0);
    tresult r = p->processor->v->set_processing(p->processor, 1);
    if (!fine(r)) failed(base->id, @"IAudioProcessor.setProcessing", r);
}

static void vst3_reset(Plugin *base, bool offline) {
    param_changes_init(&((Vst3 *)base)->in_changes);
    if (((Vst3 *)base)->events) ((Vst3 *)base)->events->count = 0;
    stop((Vst3 *)base);
    // If it fails it has logged why. The plugin then refuses to process, and the dry signal passes.
    start((Vst3 *)base, offline);
}

static void refresh_sliders(Vst3 *p);

// State: what the component and the controller each wrote, kept apart.

static NSData *written_by(tresult (*get_state)(void *, IBStream *), void *object, tresult *r) {
    IBStream *s = vst3_stream(nil);
    *r = s ? get_state(object, s) : kResultFalse;
    NSData *data = s && *r == kResultOk ? vst3_stream_data(s) : nil;
    let_go(s);
    return data;
}

static tresult read_by(tresult (*set_state)(void *, IBStream *), void *object, NSData *data) {
    IBStream *s = vst3_stream(data);
    tresult r = s ? set_state(object, s) : kResultFalse;
    let_go(s);
    return r;
}

static NSDictionary *vst3_save(Plugin *base, OSStatus *status) {
    Vst3 *p = (Vst3 *)base;
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    tresult r;
    NSData *component = written_by(p->component->v->get_state, p->component, &r);
    if (!component) {
        *status = failed(base->id, @"IComponent.getState", r);
        return nil;
    }
    state[@"component"] = component;
    if (p->controller) {
        NSData *controller = written_by(p->controller->v->get_state, p->controller, &r);
        if (controller) state[@"controller"] = controller;
        else if (r != kNotImplemented && r != kResultFalse) failed(base->id, @"IEditController.getState", r);
    }
    return state;
}

static OSStatus vst3_restore(Plugin *base, NSDictionary *state) {
    Vst3 *p = (Vst3 *)base;
    NSData *component = state[@"component"], *controller = state[@"controller"];
    if (![component isKindOfClass:NSData.class] || (controller && ![controller isKindOfClass:NSData.class])) return DAW_ERR_STATE;
    tresult r = read_by(p->component->v->set_state, p->component, component);
    if (!fine(r)) return failed(base->id, @"IComponent.setState", r);
    if (!p->controller) return noErr;
    r = read_by(p->controller->v->set_component_state, p->controller, component);
    if (!fine(r)) failed(base->id, @"IEditController.setComponentState", r);
    r = controller ? read_by(p->controller->v->set_state, p->controller, controller) : kResultOk;
    if (!fine(r)) failed(base->id, @"IEditController.setState", r);
    refresh_sliders(p);
    return noErr;
}

// Editor

// A slider per parameter, for plugins without a view of their own.
@interface Vst3Sliders : NSView
- (instancetype)initWithPlugin:(Vst3 *)plugin;
- (void)refresh;
@end

static void refresh_sliders(Vst3 *p) { [(Vst3Sliders *)p->sliders refresh]; }

static NSString *wide_text(const uint16_t *s) {
    NSUInteger n = 0;
    while (n < 128 && s[n]) n++;
    return [NSString stringWithCharacters:s length:n];
}

@implementation Vst3Sliders {
    Vst3 *_plugin;
    NSMutableDictionary<NSNumber *, NSTextField *> *_values;
    NSMutableDictionary<NSNumber *, NSSlider *> *_sliders;
}

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithPlugin:(Vst3 *)plugin {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, 440, 40)])) return nil;
    _plugin = plugin;
    _values = [NSMutableDictionary dictionary];
    _sliders = [NSMutableDictionary dictionary];
    IEditController *c = plugin->controller;
    int32_t count = c ? c->v->get_parameter_count(c) : 0;
    CGFloat y = 10;
    for (int32_t i = 0; i < count && _values.count < MAX_SLIDERS; i++) {
        ParameterInfo info = {0};
        if (c->v->get_parameter_info(c, i, &info) != kResultOk || info.flags & (kIsHidden | kIsReadOnly)) continue;
        NSTextField *title = [NSTextField labelWithString:wide_text(info.title)];
        title.frame = NSMakeRect(12, y, 130, 18);
        NSSlider *slider = [NSSlider sliderWithValue:c->v->get_normalized(c, info.id) minValue:0 maxValue:1 target:self action:@selector(moved:)];
        slider.frame = NSMakeRect(150, y, 180, 18);
        slider.tag = info.id;
        if (info.step_count > 0 && info.step_count < 32) {
            slider.numberOfTickMarks = info.step_count + 1;
            slider.allowsTickMarkValuesOnly = YES;
        }
        NSTextField *value = [NSTextField labelWithString:@""];
        value.frame = NSMakeRect(340, y, 90, 18);
        _values[@(info.id)] = value;
        _sliders[@(info.id)] = slider;
        for (NSView *v in @[title, slider, value]) [self addSubview:v];
        [self show:info.id];
        y += 24;
    }
    if (_values.count == 0) {
        NSTextField *none = [NSTextField labelWithString:@"This plugin has no editor and no parameters."];
        none.frame = NSMakeRect(12, y, 416, 18);
        [self addSubview:none];
        y += 24;
    }
    [self setFrameSize:NSMakeSize(440, y + 8)];
    return self;
}

- (void)show:(uint32_t)param {
    IEditController *c = _plugin->controller;
    String128 text = {0};
    double at = c->v->get_normalized(c, param);
    tresult r = c->v->get_string_by_value(c, param, at, text);
    _values[@(param)].stringValue = r == kResultOk ? wide_text(text) : [NSString stringWithFormat:@"%.3f", at];
}

// The values were changed elsewhere.
- (void)refresh {
    IEditController *c = _plugin->controller;
    for (NSNumber *id in _sliders) {
        NSSlider *slider = _sliders[id];
        double at = c->v->get_normalized(c, id.unsignedIntValue);
        if (slider.doubleValue == at) continue;
        slider.doubleValue = at;
        [self show:id.unsignedIntValue];
    }
}

- (void)moved:(NSSlider *)slider {
    IEditController *c = _plugin->controller;
    uint32_t param = (uint32_t)slider.tag;
    tresult r = c->v->set_normalized(c, param, slider.doubleValue);
    if (!fine(r)) failed(_plugin->base.id, @"IEditController.setParamNormalized", r);
    if (plugin_push_edit(&_plugin->base, param, slider.doubleValue))
        plugin_edited(&_plugin->base, param, DAW_EDIT_CHANGE, slider.doubleValue);
    [self show:param];
}
@end

static void vst3_close_view(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
    p->sliders = nil;
    if (!p->view) return;
    if (p->view_parent) p->view->v->removed(p->view);
    p->view->v->set_frame(p->view, NULL);
    let_go(p->view);
    p->view = NULL;
    p->view_parent = nil;
}

static void vst3_open_view(Plugin *base, PluginShowView show) {
    Vst3 *p = (Vst3 *)base;
    ViewRect size = {0};
    p->view = p->controller ? p->controller->v->create_view(p->controller, "editor") : NULL;
    if (p->view && p->view->v->is_platform_type_supported(p->view, "NSView") == kResultOk && p->view->v->get_size(p->view, &size) == kResultOk) {
        p->view->v->set_frame(p->view, &p->frame);
        NSView *parent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.right - size.left, size.bottom - size.top)];
        show(parent, nil, false); // first, so that the plugin finds a window around its parent
        p->view_parent = parent;
        tresult r = p->view->v->attached(p->view, (__bridge void *)parent, "NSView");
        if (r == kResultOk) {
            plugin_log("info", "vst3.view", 0, base->id, @"plugin view");
            return;
        }
        p->view_parent = nil;
        failed(base->id, @"IPlugView.attached", r);
    }
    vst3_close_view(base);
    plugin_log("info", "vst3.view", 0, base->id, @"sliders");
    Vst3Sliders *sliders = [[Vst3Sliders alloc] initWithPlugin:p];
    p->sliders = sliders; // the window keeps it until vst3_close_view
    show(sliders, nil, true);
}

// Life cycle

static void vst3_destroy(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
    for (Vst3 **at = &running; *at; at = &(*at)->next) {
        if (*at != p) continue;
        *at = p->next;
        break;
    }
    stop(p);
    if (p->component_end && p->controller_end) {
        p->component_end->v->disconnect(p->component_end, p->controller_end);
        p->controller_end->v->disconnect(p->controller_end, p->component_end);
    }
    let_go(p->component_end);
    let_go(p->controller_end);
    if (p->controller) {
        p->controller->v->set_component_handler(p->controller, NULL);
        if (p->own_controller) p->controller->v->terminate(p->controller);
        let_go(p->controller);
    }
    let_go(p->processor);
    if (p->component) {
        p->component->v->terminate(p->component);
        let_go(p->component);
    }
    free(p->events);
    plugin_free(base);
}

// Parameters

static double vst3_get(Plugin *base, const PluginParam *param) {
    IEditController *c = ((Vst3 *)base)->controller;
    return c ? c->v->get_normalized(c, param->id) : 0;
}

static void vst3_show(Plugin *base, const PluginParam *param, double value) {
    IEditController *c = ((Vst3 *)base)->controller;
    tresult r = c ? c->v->set_normalized(c, param->id, value) : kResultOk;
    if (!fine(r)) failed(base->id, @"IEditController.setParamNormalized", r);
    refresh_sliders((Vst3 *)base);
}

#define MOST_PRESETS 1024

// The parameter whose steps are the presets the plugin comes with. `steps` is one less than how many it has, or 0 if it
// has no such parameter.
typedef struct { uint32_t id, steps; } Programs;

static Programs find_programs(Vst3 *p) {
    IEditController *c = p->controller;
    int32_t count = c ? c->v->get_parameter_count(c) : 0;
    for (int32_t i = 0; i < count; i++) {
        ParameterInfo info = {0};
        if (c->v->get_parameter_info(c, i, &info) != kResultOk || !(info.flags & kIsProgramChange) || info.flags & kIsReadOnly || info.step_count < 1) continue;
        return (Programs){info.id, (uint32_t)info.step_count};
    }
    return (Programs){0};
}

static NSArray<NSString *> *vst3_presets(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
    Programs all = find_programs(p);
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (uint32_t i = 0; all.steps && i <= all.steps && i < MOST_PRESETS; i++) {
        String128 text = {0};
        tresult r = p->controller->v->get_string_by_value(p->controller, all.id, (double)i / all.steps, text);
        NSString *name = r == kResultOk ? wide_text(text) : @"";
        [names addObject:name.length ? name : [NSString stringWithFormat:@"Preset %u", i + 1]];
    }
    return names;
}

static OSStatus vst3_load_preset(Plugin *base, uint32_t ix) {
    Vst3 *p = (Vst3 *)base;
    Programs all = find_programs(p);
    if (!all.steps || ix > all.steps) return DAW_ERR_LIMIT;
    double at = (double)ix / all.steps;
    if (!plugin_push_edit(base, all.id, at)) return DAW_ERR_BUSY; // for the sound
    tresult r = p->controller->v->set_normalized(p->controller, all.id, at); // and for its editor
    refresh_sliders(p);
    return fine(r) ? noErr : failed(base->id, @"IEditController.setParamNormalized", r);
}

static void describe_params(Vst3 *p) {
    IEditController *c = p->controller;
    int32_t count = c ? c->v->get_parameter_count(c) : 0;
    if (count <= 0 || !plugin_reserve_params(&p->base, (uint32_t)count)) return;
    for (int32_t i = 0; i < count && p->base.param_count < MAX_PARAMS; i++) {
        ParameterInfo info = {0};
        tresult r = c->v->get_parameter_info(c, i, &info);
        if (r != kResultOk) failed(p->base.id, @"IEditController.getParameterInfo", r);
        if (r != kResultOk || !(info.flags & kCanAutomate) || info.flags & (kIsHidden | kIsReadOnly)) continue;
        PluginParam *param = &p->base.params[p->base.param_count++];
        *param = (PluginParam){.id = info.id, .min = 0, .max = 1};
        strlcpy(param->name, wide_text(info.title).UTF8String ?: "", sizeof param->name);
    }
}

// Asks which parameters MIDI controllers move.
static void read_mapping(Vst3 *p) {
    IMidiMapping *m = p->events ? face_of(p->controller, IID_IMidiMapping) : NULL;
    uint32_t found = 0;
    for (int16_t ch = 0; ch < 16; ch++)
        for (int16_t c = 0; c < kCountCtrlNumber; c++) {
            uint32_t id = kNoParamId;
            if (!m || m->v->get_assignment(m, 0, ch, c, &id) != kResultOk) id = kNoParamId;
            found += id != kNoParamId;
            atomic_store_explicit(&p->mapping[ch][c], id, memory_order_relaxed);
        }
    if (p->events) plugin_log("info", "vst3.mapping", (OSStatus)found, p->base.id, m ? @"controllers move its parameters" : @"it takes notes only");
    let_go(m);
}

void vst3_poll(void) {
    vst3_host_poll();
    if (!atomic_exchange(&restarted, false)) return;
    for (Vst3 *p = running; p; p = p->next) {
        int32_t flags = atomic_exchange(&p->restarts, 0);
        if (flags & kMidiCCAssignmentChanged) read_mapping(p);
        if (flags & (kReloadComponent | kIoChanged)) plugin_log("warn", "vst3.restart", flags, p->base.id, @"reload and bus changes are not supported");
    }
}

static const PluginKind VST3_KIND = {
    .render = vst3_render, .midi = vst3_midi, .silence = vst3_silence, .save = vst3_save, .restore = vst3_restore, .presets = vst3_presets, .load_preset = vst3_load_preset, .get = vst3_get, .show = vst3_show,
    .latency = vst3_latency, .tail = vst3_tail, .reset = vst3_reset, .rests = true,
    .open_view = vst3_open_view, .close_view = vst3_close_view, .destroy = vst3_destroy,
};

// A plugin without a usable controller still processes audio, so nothing here is fatal.
static void set_up_controller(Vst3 *p, IPluginFactory *factory) {
    const char *id = p->base.id;
    p->controller = face_of(p->component, IID_IEditController);
    if (!p->controller) {
        TUID cid = {0};
        void *made = NULL;
        tresult r = p->component->v->get_controller_class_id(p->component, cid);
        if (r == kResultOk) r = factory->v->create_instance(factory, cid, IID_IEditController, &made);
        if (r != kResultOk || !made) {
            failed(id, @"no IEditController", r);
            return;
        }
        p->controller = made;
        r = p->controller->v->initialize(p->controller, vst3_host());
        if (r != kResultOk) {
            failed(id, @"IEditController.initialize", r);
            let_go(p->controller);
            p->controller = NULL;
            return;
        }
        p->own_controller = true;
        p->component_end = face_of(p->component, IID_IConnectionPoint);
        p->controller_end = face_of(p->controller, IID_IConnectionPoint);
        if (p->component_end && p->controller_end) {
            p->component_end->v->connect(p->component_end, p->controller_end);
            p->controller_end->v->connect(p->controller_end, p->component_end);
        }
    }
    p->controller->v->set_component_handler(p->controller, &p->handler);
    tresult r;
    NSData *state = written_by(p->component->v->get_state, p->component, &r);
    if (state) r = read_by(p->controller->v->set_component_state, p->controller, state);
    if (!fine(r)) failed(id, @"IEditController.setComponentState", r);
}

static OSStatus set_up_audio(Vst3 *p) {
    const char *id = p->base.id;
    bool instrument = p->base.instrument;
    SpeakerArrangement wanted[2][MAX_BUSES] = {{0}};
    for (int dir = kInput; dir <= kOutput; dir++) {
        int32_t count = p->component->v->get_bus_count(p->component, kAudio, dir);
        bool needed = !instrument || dir == kOutput;
        if (count < needed || count > MAX_BUSES) return DAW_ERR_LAYOUT;
        p->buses[dir] = count;
        for (int32_t b = 0; b < count; b++) p->processor->v->get_bus_arrangement(p->processor, dir, b, &wanted[dir][b]);
        if (needed) wanted[dir][0] = kStereo;
    }
    // Its answer does not matter, only which layout the plugin has afterwards.
    p->processor->v->set_bus_arrangements(p->processor, wanted[kInput], p->buses[kInput], wanted[kOutput], p->buses[kOutput]);
    p->channels = 2;
    for (int dir = kInput; dir <= kOutput; dir++) {
        bool needed = !instrument || dir == kOutput;
        SpeakerArrangement now = 0;
        tresult r = needed ? p->processor->v->get_bus_arrangement(p->processor, dir, 0, &now) : kResultOk;
        bool mono = instrument && __builtin_popcountll(now) == 1;
        if (needed && (r != kResultOk || (now != kStereo && !mono))) return DAW_ERR_LAYOUT;
        if (needed && mono) p->channels = 1;
        // Side buses stay inactive and are offered without channels.
        for (int32_t b = 0; b < p->buses[dir]; b++) {
            bool on = needed && b == 0;
            r = p->component->v->activate_bus(p->component, kAudio, dir, b, on);
            if (!fine(r) && on) return failed(id, @"IComponent.activateBus", r);
        }
    }
    if (instrument) {
        if (p->component->v->get_bus_count(p->component, kEvent, kInput) < 1) return failed(id, @"no event input, so it cannot be played", kResultFalse);
        tresult r = p->component->v->activate_bus(p->component, kEvent, kInput, 0, 1);
        if (!fine(r)) return failed(id, @"IComponent.activateBus for events", r);
    }
    return start(p, false);
}

static Found *class_of(const char *id) {
    for (size_t i = 0; i < class_count; i++) {
        char hex[2 * sizeof(TUID) + 1];
        for (size_t b = 0; b < sizeof(TUID); b++) snprintf(hex + 2 * b, 3, "%02x", (uint8_t)classes[i].cid[b]);
        if (strcmp(id + strlen("vst3:"), hex) == 0) return &classes[i];
    }
    return NULL;
}

bool vst3_plays(const char *id, bool instrument) {
    const Found *c = class_of(id);
    return !c || (instrument ? c->instrument : c->effect);
}

void vst3_create(const char *id, bool instrument, PluginCreated created) {
    Found *class = class_of(id);
    if (!class) {
        created(NULL, DAW_ERR_NO_PLUGIN);
        return;
    }
    Vst3 *p = calloc(1, sizeof *p);
    if (!p) {
        created(NULL, DAW_ERR_NO_MEMORY);
        return;
    }
    plugin_init(&p->base, &VST3_KIND, id, instrument);
    param_changes_init(&p->in_changes);
    param_changes_init(&p->out_changes);
    if (instrument) {
        p->events = calloc(1, sizeof *p->events);
        if (!p->events) {
            plugin_free(&p->base);
            created(NULL, DAW_ERR_NO_MEMORY);
            return;
        }
        events_init(p->events);
    }
    p->handler.iface.v = &HANDLER;
    p->handler.owner = p;
    p->frame.iface.v = &FRAME;
    p->frame.owner = p;
    void *made = NULL;
    OSStatus st = noErr;
    tresult r = class->factory->v->create_instance(class->factory, class->cid, IID_IComponent, &made);
    if (r != kResultOk || !made) {
        free(p->events);
        plugin_free(&p->base);
        created(NULL, failed(id, @"IPluginFactory.createInstance", r));
        return;
    }
    IComponent *component = made;
    r = component->v->initialize(component, vst3_host());
    if (r != kResultOk) {
        let_go(component);
        free(p->events);
        plugin_free(&p->base);
        created(NULL, failed(id, @"IComponent.initialize", r));
        return;
    }
    p->component = component;
    p->next = running;
    running = p;
    p->processor = face_of(component, IID_IAudioProcessor);
    if (!p->processor) st = failed(id, @"no IAudioProcessor", kNoInterface);
    if (st == noErr) {
        set_up_controller(p, class->factory);
        st = set_up_audio(p);
        describe_params(p);
        read_mapping(p);
    }
    if (st != noErr) {
        vst3_destroy(&p->base);
        p = NULL;
    }
    created(p ? &p->base : NULL, st);
}
