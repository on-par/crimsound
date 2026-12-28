// A VST3 effect that does nothing, or that goes wrong in the way BEHAVES says. For plugin_tests.m only.
#include "vst3_abi.h"
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define FINE 0
#define CRASHES_LOADING 1
#define CRASHES_MADE 2
#define CRASHES_PLAYING 3
#define HANGS 4
#define REFUSES 5
#define EXITS 6
#define SPAWNS 7

static void crash(void) { *(volatile int *)8 = 1; }

static uint32_t one(void *self) { (void)self; return 1; }
static tresult no(void *self) { (void)self; return kNotImplemented; }
static tresult yes(void *self) { (void)self; return kResultOk; }

static tresult component_query(void *self, const TUID iid, void **out);
static uint8_t program; // which of its three presets it has loaded
static tresult write_state(void *self, IBStream *s) { (void)self; int32_t done; return s->v->write(s, &program, 1, &done); }
static tresult read_state(void *self, IBStream *s) { (void)self; int32_t done; return s->v->read(s, &program, 1, &done); }
static tresult start(void *self, void *host) { (void)self, (void)host; return kResultOk; }
static tresult no_controller(void *self, TUID out) { (void)self, (void)out; return kNotImplemented; }
static tresult io_mode(void *self, int32_t mode) { (void)self, (void)mode; return kNotImplemented; }
static int32_t buses(void *self, int32_t type, int32_t dir) { (void)self, (void)dir; return type == kAudio; }
static tresult bus_info(void *self, int32_t type, int32_t dir, int32_t ix, BusInfo *out) { (void)self, (void)type, (void)dir, (void)ix, (void)out; return kNotImplemented; }
static tresult routing(void *self, void *in, void *out) { (void)self, (void)in, (void)out; return kNotImplemented; }
static tresult activate_bus(void *self, int32_t type, int32_t dir, int32_t ix, uint8_t on) { (void)self, (void)type, (void)dir, (void)ix, (void)on; return kResultOk; }
static tresult active(void *self, uint8_t on) { (void)self, (void)on; return kResultOk; }
static tresult state(void *self, IBStream *s) { (void)self, (void)s; return kResultOk; }
static const struct IComponentTable COMPONENT = {component_query, one, one, start, yes, no_controller, io_mode, buses, bus_info, routing, activate_bus, active, read_state, write_state};
static IComponent component = {&COMPONENT};

// Only the fine one has a controller, with a parameter that automation cannot have before the one that chooses a preset.
#define PROGRAM 7
static int32_t two(void *self) { (void)self; return 2; }
static tresult param_info(void *self, int32_t ix, ParameterInfo *out) {
    (void)self;
    *out = (ParameterInfo){.id = ix ? PROGRAM : 3, .title = {'P'}, .step_count = ix ? 2 : 0, .flags = ix ? kIsProgramChange : kIsReadOnly};
    return kResultOk;
}
static tresult value_text(void *self, uint32_t id, double value, String128 out) {
    (void)self, (void)id;
    const char *name = value < 0.25 ? "Soft" : value < 0.75 ? "" : "Two\nlines";
    for (size_t i = 0; i <= strlen(name); i++) out[i] = (uint16_t)name[i];
    return kResultOk;
}
static double program_value(void *self, uint32_t id) { (void)self, (void)id; return program / 2.0; }
static tresult set_value(void *self, uint32_t id, double value) { (void)self, (void)id, (void)value; return kResultOk; }
static tresult set_handler(void *self, void *handler) { (void)self, (void)handler; return kResultOk; }
static const struct IEditControllerTable CONTROLLER = {component_query, one, one, start, yes, state, state, state, two, param_info, value_text, NULL, NULL, NULL, program_value, set_value, set_handler, NULL};
static IEditController controller = {&CONTROLLER};

static tresult set_layout(void *self, SpeakerArrangement *in, int32_t a, SpeakerArrangement *out, int32_t b) { (void)self, (void)in, (void)a, (void)out, (void)b; return kResultOk; }
static tresult layout(void *self, int32_t dir, int32_t ix, SpeakerArrangement *out) { (void)self, (void)dir, (void)ix; *out = kStereo; return kResultOk; }
static tresult can_size(void *self, int32_t size) { (void)self; return size == 0 ? kResultOk : kResultFalse; }
static uint32_t none(void *self) { (void)self; return 0; }
static tresult setup(void *self, ProcessSetup *s) { (void)self, (void)s; return kResultOk; }
static tresult process(void *self, ProcessData *d) {
    (void)self;
    if (BEHAVES == CRASHES_PLAYING) crash();
    IParameterChanges *in = d->in_params;
    for (int32_t i = 0; in && i < in->v->get_count(in); i++) {
        IParamValueQueue *q = in->v->get_data(in, i);
        int32_t at;
        double value;
        if (q->v->get_id(q) == PROGRAM && q->v->get_point(q, q->v->get_point_count(q) - 1, &at, &value) == kResultOk) program = (uint8_t)(value * 2 + 0.5);
    }
    for (int c = 0; d->num_outputs && c < 2; c++) memcpy(d->outputs[0].buffers[c], d->inputs[0].buffers[c], (size_t)d->samples * sizeof(float));
    return kResultOk;
}
static const struct IAudioProcessorTable PROCESSOR = {component_query, one, one, set_layout, layout, can_size, none, setup, active, process, none};
static IAudioProcessor processor = {&PROCESSOR};

static tresult component_query(void *self, const TUID iid, void **out) {
    (void)self;
    *out = !memcmp(iid, IID_IComponent, 16) || !memcmp(iid, IID_FUnknown, 16) ? (void *)&component : !memcmp(iid, IID_IAudioProcessor, 16) ? (void *)&processor : BEHAVES == FINE && !memcmp(iid, IID_IEditController, 16) ? (void *)&controller : NULL;
    return *out ? kResultOk : kNoInterface;
}

static tresult factory_query(void *self, const TUID iid, void **out) { *out = memcmp(iid, IID_FUnknown, 16) ? NULL : self; return *out ? kResultOk : kNoInterface; }
static tresult factory_info(void *self, PFactoryInfo *out) { (void)self; strcpy(out->vendor, "Test Maker"); return kResultOk; }
static int32_t count(void *self) { (void)self; return 1; }
static tresult class_info(void *self, int32_t ix, PClassInfo *out) {
    (void)self, (void)ix;
    memset(out->cid, 0x10 + BEHAVES, sizeof out->cid);
    strcpy(out->category, "Audio Module Class");
    strcpy(out->name, NAME);
    return kResultOk;
}
static tresult make(void *self, const char *cid, const char *iid, void **out) {
    (void)self, (void)cid, (void)iid;
    if (BEHAVES == CRASHES_MADE) abort();
    if (BEHAVES == EXITS) exit(0);
    *out = BEHAVES == REFUSES ? NULL : &component;
    return *out ? kResultOk : kResultFalse;
}
static const struct IPluginFactoryTable FACTORY = {factory_query, one, one, factory_info, count, class_info, make, NULL, NULL, NULL};
static IPluginFactory factory = {&FACTORY};

__attribute__((visibility("default"))) bool bundleEntry(CFBundleRef b) {
    (void)b, (void)no;
    write(1, "noise\n", 6); // must not get into the report
    if (BEHAVES == CRASHES_LOADING) crash();
    while (BEHAVES == HANGS) pause();
    pid_t pid;
    if (BEHAVES == SPAWNS && (fork() >= 0 || posix_spawn(&pid, "/usr/bin/true", NULL, NULL, (char *[]){"true", NULL}, NULL) == 0)) abort();
    return true;
}
__attribute__((visibility("default"))) bool bundleExit(void) { return true; }
__attribute__((visibility("default"))) void *GetPluginFactory(void) { return &factory; }
