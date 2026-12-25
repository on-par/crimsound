// VST3 bundles: finding and loading them, and running one effect class from them.
#include "plugins.h"
#include "vst3_host.h"
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define MAX_BUSES 8
#define MAX_SLIDERS 200

enum { kRealtime = 0, kOffline = 2 }; // ProcessModes

// A class found while scanning. Its bundle stays loaded until shutdown.
typedef struct {
    TUID cid;
    IPluginFactory *factory;
} Effect;

static Effect *effects;
static size_t effect_count;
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
    IComponent *component;
    IAudioProcessor *processor;
    IEditController *controller; // may be NULL
    bool own_controller;         // a separate object, not another face of the component
    bool active;
    IConnectionPoint *component_end, *controller_end;
    IPlugView *view;
    __unsafe_unretained NSView *view_parent;
    Handler handler;
    Frame frame;
    // Audio thread only.
    int32_t buses[2];
    AudioBusBuffers io[2][MAX_BUSES];
    float input[2][CHUNK];
    ParamChanges in_changes, out_changes;
    ProcessContext context;
} Vst3;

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

static void add_effects(IPluginFactory *factory, NSString *fallback_maker, PluginFound found) {
    IPluginFactory *second = face_of(factory, IID_IPluginFactory2);
    PFactoryInfo info = {0};
    if (factory->v->get_factory_info(factory, &info) == kResultOk && info.vendor[0]) fallback_maker = text_of(info.vendor, sizeof info.vendor);
    int32_t classes = factory->v->count_classes(factory);
    for (int32_t i = 0; i < classes; i++) {
        PClassInfo2 c = {0};
        tresult r = second ? second->v->get_class_info2(second, i, &c) : factory->v->get_class_info(factory, i, (PClassInfo *)&c);
        if (r != kResultOk || strncmp(c.category, "Audio Module Class", sizeof c.category) != 0) continue;
        NSString *kinds = text_of(c.sub_categories, sizeof c.sub_categories);
        if ([kinds containsString:@"Instrument"] && ![kinds containsString:@"Fx"]) continue;
        Effect *more = realloc(effects, (effect_count + 1) * sizeof *effects);
        if (!more) {
            daw_log("error", "vst3.scan", DAW_ERR_NO_MEMORY, "");
            break;
        }
        effects = more;
        memcpy(effects[effect_count].cid, c.cid, sizeof(TUID));
        effects[effect_count++].factory = factory;
        NSMutableString *id = [NSMutableString stringWithString:@"vst3:"];
        for (size_t b = 0; b < sizeof(TUID); b++) [id appendFormat:@"%02x", (uint8_t)c.cid[b]];
        found((PluginEntry){
            .id = id,
            .name = text_of(c.name, sizeof c.name),
            .maker = c.vendor[0] ? text_of(c.vendor, sizeof c.vendor) : fallback_maker,
            .kind = kinds.length ? [@"VST3 " stringByAppendingString:[kinds stringByReplacingOccurrencesOfString:@"|" withString:@" "]] : @"VST3 effect",
        });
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
    add_effects(factory, url.lastPathComponent.stringByDeletingPathExtension, found);
    return true;
}

uint32_t vst3_scan(PluginFound found) {
    modules = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    factories = CFArrayCreateMutable(NULL, 0, NULL);
    uint32_t loaded = 0;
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
            loaded += load_bundle(url, found);
        }
    }
    return loaded;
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
    free(effects);
    effects = NULL;
    effect_count = 0;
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

static tresult begin_edit(void *self, uint32_t id) {
    Plugin *p = &owner_of_handler(self)->base;
    const PluginParam *param = plugin_param(p, id);
    if (param) plugin_edited(p, id, DAW_EDIT_BEGIN, p->kind->get(p, param));
    return kResultOk;
}

static tresult perform_edit(void *self, uint32_t id, double value) {
    Plugin *p = &owner_of_handler(self)->base;
    if (!plugin_push_edit(p, id, value)) return kResultFalse;
    if (plugin_param(p, id)) plugin_edited(p, id, DAW_EDIT_CHANGE, value);
    return kResultOk;
}

static tresult end_edit(void *self, uint32_t id) {
    Plugin *p = &owner_of_handler(self)->base;
    const PluginParam *param = plugin_param(p, id);
    if (param) plugin_edited(p, id, DAW_EDIT_END, p->kind->get(p, param));
    return kResultOk;
}

static tresult restart_component(void *self, int32_t flags) {
    enum { kReloadComponent = 1, kIoChanged = 2, kLatencyChanged = 8 };
    if (flags & kLatencyChanged) atomic_store(&owner_of_handler(self)->base.latency_changed, true);
    if (!(flags & (kReloadComponent | kIoChanged))) return kResultOk;
    plugin_log("warn", "vst3.restart", flags, owner_of_handler(self)->base.id, @"reload and bus changes are not supported");
    return kNotImplemented;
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

// One value per parameter and block. Lanes come first, so a flood of edits cannot crowd them out.
static void move_params(Vst3 *p, const PluginTime *now, uint32_t n) {
    const Autos *a = now->autos && now->autos->slots & 1u << p->base.slot ? now->autos : NULL;
    for (uint32_t i = 0; a && i < a->count; i++) {
        const DawLane *lane = &a->lanes[i];
        if (lane->kind != DAW_AUTO_PLUGIN || lane->slot != p->base.slot || !plugin_param(&p->base, lane->param)) continue;
        param_changes_put(&p->in_changes, lane->param, lane_height(a, lane, now->rolling ? now->pos + n : now->pos, now->rolling));
    }
    PluginEdit edit;
    while (p->in_changes.count < PARAM_QUEUES && plugin_next_edit(&p->base, &edit)) param_changes_put(&p->in_changes, edit.id, edit.value);
}

static OSStatus vst3_render(Plugin *base, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n) {
    Vst3 *p = (Vst3 *)base;
    if (!p->active) return DAW_ERR_VST3; // it did not come back from a reset
    // Copied, because the interface lets a plugin write to its input.
    for (int s = 0; s < 2; s++) memcpy(p->input[s], in[s], n * sizeof(float));
    p->io[kInput][0] = (AudioBusBuffers){2, 0, (float *[2]){p->input[0], p->input[1]}};
    p->io[kOutput][0] = (AudioBusBuffers){2, 0, (float *[2]){out[0], out[1]}};

    param_changes_init(&p->in_changes);
    param_changes_init(&p->out_changes);
    move_params(p, now, n);

    double beats = (double)now->pos / DAW_SAMPLE_RATE * now->tempo / 60;
    ProcessContext *c = &p->context;
    c->state = kProjectTimeMusicValid | kTempoValid | kTimeSigValid | kContTimeValid | (now->rolling ? kPlaying : 0);
    c->sample_rate = DAW_SAMPLE_RATE;
    c->project_samples = (int64_t)now->pos;
    c->project_beats = beats;
    c->bar_beats = (double)((int64_t)(beats / 4) * 4);
    c->tempo = now->tempo;
    c->time_sig_num = c->time_sig_den = 4;
    ProcessData data = {
        .process_mode = now->offline ? kOffline : kRealtime,
        .samples = (int32_t)n,
        .num_inputs = p->buses[kInput],
        .num_outputs = p->buses[kOutput],
        .inputs = p->io[kInput],
        .outputs = p->io[kOutput],
        .in_params = &p->in_changes,
        .out_params = &p->out_changes,
        .in_events = vst3_no_events(),
        .out_events = vst3_no_events(),
        .context = c,
    };
    tresult r = p->processor->v->process(p->processor, &data);
    c->continuous_samples += n;
    return r == kResultOk ? noErr : DAW_ERR_VST3;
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

static void vst3_reset(Plugin *base, bool offline) {
    stop((Vst3 *)base);
    // If it fails it has logged why. The plugin then refuses to process, and the dry signal passes.
    start((Vst3 *)base, offline);
}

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
    return noErr;
}

// Editor

// A slider per parameter, for plugins without a view of their own.
@interface Vst3Sliders : NSView
- (instancetype)initWithPlugin:(Vst3 *)plugin;
@end

static NSString *wide_text(const uint16_t *s) {
    NSUInteger n = 0;
    while (n < 128 && s[n]) n++;
    return [NSString stringWithCharacters:s length:n];
}

@implementation Vst3Sliders {
    Vst3 *_plugin;
    NSMutableDictionary<NSNumber *, NSTextField *> *_values;
}

- (BOOL)isFlipped { return YES; }

- (instancetype)initWithPlugin:(Vst3 *)plugin {
    if (!(self = [super initWithFrame:NSMakeRect(0, 0, 440, 40)])) return nil;
    _plugin = plugin;
    _values = [NSMutableDictionary dictionary];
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

- (void)moved:(NSSlider *)slider {
    IEditController *c = _plugin->controller;
    uint32_t param = (uint32_t)slider.tag;
    tresult r = c->v->set_normalized(c, param, slider.doubleValue);
    if (!fine(r)) failed(_plugin->base.id, @"IEditController.setParamNormalized", r);
    if (plugin_push_edit(&_plugin->base, param, slider.doubleValue) && plugin_param(&_plugin->base, param))
        plugin_edited(&_plugin->base, param, DAW_EDIT_CHANGE, slider.doubleValue);
    [self show:param];
}
@end

static void vst3_close_view(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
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
    show([[Vst3Sliders alloc] initWithPlugin:p], nil, true);
}

// Life cycle

static void vst3_destroy(Plugin *base) {
    Vst3 *p = (Vst3 *)base;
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

static const PluginKind VST3_KIND = {
    .render = vst3_render, .save = vst3_save, .restore = vst3_restore, .get = vst3_get, .show = vst3_show,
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
    SpeakerArrangement wanted[2][MAX_BUSES] = {{0}};
    for (int dir = kInput; dir <= kOutput; dir++) {
        int32_t count = p->component->v->get_bus_count(p->component, kAudio, dir);
        if (count < 1 || count > MAX_BUSES) return DAW_ERR_LAYOUT;
        p->buses[dir] = count;
        for (int32_t b = 0; b < count; b++) p->processor->v->get_bus_arrangement(p->processor, dir, b, &wanted[dir][b]);
        wanted[dir][0] = kStereo;
    }
    // Its answer does not matter, only which layout the plugin has afterwards.
    p->processor->v->set_bus_arrangements(p->processor, wanted[kInput], p->buses[kInput], wanted[kOutput], p->buses[kOutput]);
    for (int dir = kInput; dir <= kOutput; dir++) {
        SpeakerArrangement now = 0;
        tresult r = p->processor->v->get_bus_arrangement(p->processor, dir, 0, &now);
        if (r != kResultOk || now != kStereo) return DAW_ERR_LAYOUT;
        // Side buses stay inactive and are offered without channels.
        for (int32_t b = 0; b < p->buses[dir]; b++) {
            r = p->component->v->activate_bus(p->component, kAudio, dir, b, b == 0);
            if (!fine(r) && b == 0) return failed(id, @"IComponent.activateBus", r);
        }
    }
    return start(p, false);
}

void vst3_create(const char *id, PluginCreated created) {
    Effect *effect = NULL;
    for (size_t i = 0; i < effect_count && !effect; i++) {
        char hex[2 * sizeof(TUID) + 1];
        for (size_t b = 0; b < sizeof(TUID); b++) snprintf(hex + 2 * b, 3, "%02x", (uint8_t)effects[i].cid[b]);
        if (strcmp(id + strlen("vst3:"), hex) == 0) effect = &effects[i];
    }
    if (!effect) {
        created(NULL, DAW_ERR_NO_PLUGIN);
        return;
    }
    Vst3 *p = calloc(1, sizeof *p);
    if (!p) {
        created(NULL, DAW_ERR_NO_MEMORY);
        return;
    }
    p->base.kind = &VST3_KIND;
    strlcpy(p->base.id, id, sizeof p->base.id);
    p->handler.iface.v = &HANDLER;
    p->handler.owner = p;
    p->frame.iface.v = &FRAME;
    p->frame.owner = p;
    void *made = NULL;
    OSStatus st = noErr;
    tresult r = effect->factory->v->create_instance(effect->factory, effect->cid, IID_IComponent, &made);
    if (r != kResultOk || !made) {
        plugin_free(&p->base);
        created(NULL, failed(id, @"IPluginFactory.createInstance", r));
        return;
    }
    IComponent *component = made;
    r = component->v->initialize(component, vst3_host());
    if (r != kResultOk) {
        let_go(component);
        plugin_free(&p->base);
        created(NULL, failed(id, @"IComponent.initialize", r));
        return;
    }
    p->component = component;
    p->processor = face_of(component, IID_IAudioProcessor);
    if (!p->processor) st = failed(id, @"no IAudioProcessor", kNoInterface);
    if (st == noErr) {
        set_up_controller(p, effect->factory);
        st = set_up_audio(p);
        describe_params(p);
    }
    if (st != noErr) {
        vst3_destroy(&p->base);
        p = NULL;
    }
    created(p ? &p->base : NULL, st);
}
