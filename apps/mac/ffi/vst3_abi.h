// The part of the VST 3 binary interface this host uses, declared for C: interfaces are pointers to
// a table of functions, in the order of the C++ declarations. macOS 64-bit only.
// VST is a registered trademark of Steinberg Media Technologies GmbH.
#pragma once
#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>

typedef int32_t tresult;
typedef char TUID[16];
typedef uint16_t String128[128];
enum { kResultOk = 0, kResultFalse = 1, kInvalidArgument = 2, kNotImplemented = 3, kNoInterface = -1 };

// The four words of an id in reading order. Only Windows, whose ids are COM's, swaps bytes in them.
#define UID_BYTES(x) (char)((uint32_t)(x) >> 24), (char)((uint32_t)(x) >> 16), (char)((uint32_t)(x) >> 8), (char)(x)
#define DECLARE_UID(name, a, b, c, d) static const TUID name = {UID_BYTES(a), UID_BYTES(b), UID_BYTES(c), UID_BYTES(d)}
DECLARE_UID(IID_FUnknown, 0x00000000, 0x00000000, 0xC0000000, 0x00000046);
DECLARE_UID(IID_IPluginFactory2, 0x0007B650, 0xF24B4C0B, 0xA464EDB9, 0xF00B2ABB);
DECLARE_UID(IID_IPluginFactory3, 0x4555A2AB, 0xC1234E57, 0x9B122910, 0x36878931);
DECLARE_UID(IID_IBStream, 0xC3BF6EA2, 0x30994752, 0x9B6BF990, 0x1EE33E9B);
DECLARE_UID(IID_IComponent, 0xE831FF31, 0xF2D54301, 0x928EBBEE, 0x25697802);
DECLARE_UID(IID_IAudioProcessor, 0x42043F99, 0xB7DA453C, 0xA569E79D, 0x9AAEC33D);
DECLARE_UID(IID_IEditController, 0xDCD7BBE3, 0x7742448D, 0xA874AACC, 0x979C759E);
DECLARE_UID(IID_IConnectionPoint, 0x70A4156F, 0x6E6E4026, 0x989148BF, 0xAA60D8D1);
DECLARE_UID(IID_IHostApplication, 0x58E595CC, 0xDB2D4969, 0x8B6AAF8C, 0x36A664E5);
DECLARE_UID(IID_IComponentHandler, 0x93A0BEA3, 0x0BD045DB, 0x8E890B0C, 0xC1E46AC6);
DECLARE_UID(IID_IPlugFrame, 0x367FAF01, 0xAFA94693, 0x8D4DA2A0, 0xED0882A3);
DECLARE_UID(IID_IMessage, 0x936F033B, 0xC6C047DB, 0xBB0882F8, 0x13C1E613);
DECLARE_UID(IID_IAttributeList, 0x1E5F0AEB, 0xCC7F4533, 0xA2544011, 0x38AD5EE4);
DECLARE_UID(IID_IParameterChanges, 0xA4779663, 0x0BB64A56, 0xB44384A8, 0x466FEB9D);
DECLARE_UID(IID_IParamValueQueue, 0x01263A18, 0xED074F6F, 0x98C9D356, 0x4686F9BA);
DECLARE_UID(IID_IEventList, 0x3A2C4214, 0x346349FE, 0xB2C4F397, 0xB9695A44);
DECLARE_UID(IID_IMidiMapping, 0xDF0FF9F7, 0x49B74669, 0xB63AB732, 0x7ADBF5E5);

// Every table starts with these three.
#define UNKNOWN_METHODS                                        \
    tresult (*query)(void *self, const TUID iid, void **out);  \
    uint32_t (*add_ref)(void *self);                           \
    uint32_t (*release)(void *self)
#define PLUGIN_BASE_METHODS                                    \
    UNKNOWN_METHODS;                                           \
    tresult (*initialize)(void *self, void *host);             \
    tresult (*terminate)(void *self)
#define INTERFACE(Name) typedef struct Name { const struct Name##Table *v; } Name; struct Name##Table

INTERFACE(FUnknown) { UNKNOWN_METHODS; };

typedef struct {
    TUID cid;
    int32_t cardinality;
    char category[32], name[64];
} PClassInfo;
typedef struct {
    TUID cid;
    int32_t cardinality;
    char category[32], name[64];
    uint32_t class_flags;
    char sub_categories[128], vendor[64], version[64], sdk_version[64];
} PClassInfo2;
typedef struct {
    char vendor[64], url[256], email[128];
    int32_t flags;
} PFactoryInfo;

#define FACTORY_METHODS                                                                      \
    UNKNOWN_METHODS;                                                                         \
    tresult (*get_factory_info)(void *self, PFactoryInfo *out);                              \
    int32_t (*count_classes)(void *self);                                                    \
    tresult (*get_class_info)(void *self, int32_t ix, PClassInfo *out);                      \
    tresult (*create_instance)(void *self, const char *cid, const char *iid, void **out);    \
    /* IPluginFactory2 */                                                                    \
    tresult (*get_class_info2)(void *self, int32_t ix, PClassInfo2 *out);                    \
    /* IPluginFactory3 */                                                                    \
    tresult (*get_class_info_unicode)(void *self, int32_t ix, void *out);                    \
    tresult (*set_host_context)(void *self, void *host)
// Methods past create_instance exist only on a pointer obtained for the later interface.
INTERFACE(IPluginFactory) { FACTORY_METHODS; };

INTERFACE(IBStream) {
    UNKNOWN_METHODS;
    tresult (*read)(void *self, void *to, int32_t n, int32_t *done);
    tresult (*write)(void *self, void *from, int32_t n, int32_t *done);
    tresult (*seek)(void *self, int64_t pos, int32_t mode, int64_t *now);
    tresult (*tell)(void *self, int64_t *pos);
};

enum { kAudio = 0, kEvent = 1 };
enum { kInput = 0, kOutput = 1 };
typedef struct {
    int32_t media_type, direction, channel_count;
    String128 name;
    int32_t bus_type;
    uint32_t flags;
} BusInfo;

INTERFACE(IComponent) {
    PLUGIN_BASE_METHODS;
    tresult (*get_controller_class_id)(void *self, TUID out);
    tresult (*set_io_mode)(void *self, int32_t mode);
    int32_t (*get_bus_count)(void *self, int32_t type, int32_t dir);
    tresult (*get_bus_info)(void *self, int32_t type, int32_t dir, int32_t ix, BusInfo *out);
    tresult (*get_routing_info)(void *self, void *in, void *out);
    tresult (*activate_bus)(void *self, int32_t type, int32_t dir, int32_t ix, uint8_t on);
    tresult (*set_active)(void *self, uint8_t on);
    tresult (*set_state)(void *self, IBStream *state);
    tresult (*get_state)(void *self, IBStream *state);
};

typedef uint64_t SpeakerArrangement;
#define kStereo ((SpeakerArrangement)3)
typedef struct {
    int32_t process_mode, sample_size, max_samples;
    double sample_rate;
} ProcessSetup;
typedef struct {
    int32_t channels;
    uint64_t silence_flags;
    float **buffers;
} AudioBusBuffers;

enum {
    kPlaying = 1 << 1, kCycleActive = 1 << 2, kRecording = 1 << 3, kSystemTimeValid = 1 << 8, kProjectTimeMusicValid = 1 << 9,
    kTempoValid = 1 << 10, kBarPositionValid = 1 << 11, kCycleValid = 1 << 12, kTimeSigValid = 1 << 13, kContTimeValid = 1 << 17
};
typedef struct {
    uint32_t state;
    double sample_rate;
    int64_t project_samples, system_time, continuous_samples;
    double project_beats, bar_beats, cycle_start_beats, cycle_end_beats, tempo;
    int32_t time_sig_num, time_sig_den;
    struct { uint8_t key, root; int16_t mask; } chord;
    int32_t smpte_offset;
    struct { uint32_t fps, flags; } frame_rate;
    int32_t samples_to_clock;
} ProcessContext;
typedef struct {
    int32_t process_mode, sample_size, samples, num_inputs, num_outputs;
    AudioBusBuffers *inputs, *outputs;
    void *in_params, *out_params, *in_events, *out_events;
    ProcessContext *context;
} ProcessData;

// One entry of an event list. `flags` and `type` are 16 bits wide, and the union starts at 24.
enum { kNoteOnEvent = 0, kNoteOffEvent = 1, kPolyPressureEvent = 3 };
typedef struct {
    int32_t bus, offset;
    double beats;
    uint16_t flags, type;
    union {
        struct { int16_t channel, pitch; float tuning, velocity; int32_t length, note_id; } on;
        struct { int16_t channel, pitch; float velocity; int32_t note_id; float tuning; } off;
        struct { int16_t channel, pitch; float pressure; int32_t note_id; } poly_pressure;
        struct { uint32_t type_id; int32_t note_id; uint32_t text_len; const uint16_t *text; } text; // the largest
    };
} Event;

INTERFACE(IAudioProcessor) {
    UNKNOWN_METHODS;
    tresult (*set_bus_arrangements)(void *self, SpeakerArrangement *in, int32_t n_in, SpeakerArrangement *out, int32_t n_out);
    tresult (*get_bus_arrangement)(void *self, int32_t dir, int32_t ix, SpeakerArrangement *out);
    tresult (*can_process_sample_size)(void *self, int32_t size);
    uint32_t (*get_latency)(void *self);
    tresult (*setup_processing)(void *self, ProcessSetup *setup);
    tresult (*set_processing)(void *self, uint8_t on);
    tresult (*process)(void *self, ProcessData *data);
    uint32_t (*get_tail)(void *self);
};

enum { kCanAutomate = 1 << 0, kIsReadOnly = 1 << 1, kIsHidden = 1 << 4, kIsProgramChange = 1 << 15 };
typedef struct {
    uint32_t id;
    String128 title, short_title, units;
    int32_t step_count;
    double default_value;
    int32_t unit_id, flags;
} ParameterInfo;

INTERFACE(IEditController) {
    PLUGIN_BASE_METHODS;
    tresult (*set_component_state)(void *self, IBStream *state);
    tresult (*set_state)(void *self, IBStream *state);
    tresult (*get_state)(void *self, IBStream *state);
    int32_t (*get_parameter_count)(void *self);
    tresult (*get_parameter_info)(void *self, int32_t ix, ParameterInfo *out);
    tresult (*get_string_by_value)(void *self, uint32_t id, double value, String128 out);
    tresult (*get_value_by_string)(void *self, uint32_t id, uint16_t *text, double *out);
    double (*to_plain)(void *self, uint32_t id, double value);
    double (*to_normalized)(void *self, uint32_t id, double value);
    double (*get_normalized)(void *self, uint32_t id);
    tresult (*set_normalized)(void *self, uint32_t id, double value);
    tresult (*set_component_handler)(void *self, void *handler);
    void *(*create_view)(void *self, const char *name);
};

// Another face of the edit controller. Controllers past MIDI's 128 are channel pressure and pitch bend.
enum { kAfterTouch = 128, kPitchBend = 129, kCountCtrlNumber = 130 };
#define kNoParamId UINT32_MAX
INTERFACE(IMidiMapping) {
    UNKNOWN_METHODS;
    tresult (*get_assignment)(void *self, int32_t bus, int16_t channel, int16_t controller, uint32_t *id);
};

INTERFACE(IConnectionPoint) {
    UNKNOWN_METHODS;
    tresult (*connect)(void *self, void *other);
    tresult (*disconnect)(void *self, void *other);
    tresult (*notify)(void *self, void *message);
};

typedef struct { int32_t left, top, right, bottom; } ViewRect;
INTERFACE(IPlugView) {
    UNKNOWN_METHODS;
    tresult (*is_platform_type_supported)(void *self, const char *type);
    tresult (*attached)(void *self, void *parent, const char *type);
    tresult (*removed)(void *self);
    tresult (*on_wheel)(void *self, float distance);
    tresult (*on_key_down)(void *self, uint16_t key, int16_t code, int16_t mods);
    tresult (*on_key_up)(void *self, uint16_t key, int16_t code, int16_t mods);
    tresult (*get_size)(void *self, ViewRect *out);
    tresult (*on_size)(void *self, ViewRect *size);
    tresult (*on_focus)(void *self, uint8_t on);
    tresult (*set_frame)(void *self, void *frame);
    tresult (*can_resize)(void *self);
    tresult (*check_size)(void *self, ViewRect *size);
};

// Implemented by the host, in vst3_host.m.
INTERFACE(IHostApplication) {
    UNKNOWN_METHODS;
    tresult (*get_name)(void *self, String128 out);
    tresult (*create_instance)(void *self, const TUID cid, const TUID iid, void **out);
};
INTERFACE(IComponentHandler) {
    UNKNOWN_METHODS;
    tresult (*begin_edit)(void *self, uint32_t id);
    tresult (*perform_edit)(void *self, uint32_t id, double value);
    tresult (*end_edit)(void *self, uint32_t id);
    tresult (*restart_component)(void *self, int32_t flags);
};
enum { kReloadComponent = 1 << 0, kIoChanged = 1 << 1, kParamValuesChanged = 1 << 2, kLatencyChanged = 1 << 3, kMidiCCAssignmentChanged = 1 << 5 };
INTERFACE(IPlugFrame) {
    UNKNOWN_METHODS;
    tresult (*resize_view)(void *self, IPlugView *view, ViewRect *size);
};
INTERFACE(IMessage) {
    UNKNOWN_METHODS;
    const char *(*get_id)(void *self);
    void (*set_id)(void *self, const char *id);
    void *(*get_attributes)(void *self);
};
INTERFACE(IAttributeList) {
    UNKNOWN_METHODS;
    tresult (*set_int)(void *self, const char *key, int64_t value);
    tresult (*get_int)(void *self, const char *key, int64_t *out);
    tresult (*set_float)(void *self, const char *key, double value);
    tresult (*get_float)(void *self, const char *key, double *out);
    tresult (*set_string)(void *self, const char *key, const uint16_t *text);
    tresult (*get_string)(void *self, const char *key, uint16_t *out, uint32_t bytes);
    tresult (*set_binary)(void *self, const char *key, const void *data, uint32_t bytes);
    tresult (*get_binary)(void *self, const char *key, const void **out, uint32_t *bytes);
};
INTERFACE(IParameterChanges) {
    UNKNOWN_METHODS;
    int32_t (*get_count)(void *self);
    void *(*get_data)(void *self, int32_t ix);
    void *(*add_data)(void *self, const uint32_t *id, int32_t *ix);
};
INTERFACE(IParamValueQueue) {
    UNKNOWN_METHODS;
    uint32_t (*get_id)(void *self);
    int32_t (*get_point_count)(void *self);
    tresult (*get_point)(void *self, int32_t ix, int32_t *offset, double *value);
    tresult (*add_point)(void *self, int32_t offset, double value, int32_t *ix);
};
INTERFACE(IEventList) {
    UNKNOWN_METHODS;
    int32_t (*get_count)(void *self);
    tresult (*get_event)(void *self, int32_t ix, Event *out);
    tresult (*add_event)(void *self, Event *event);
};

_Static_assert(sizeof(PClassInfo) == 116 && sizeof(PClassInfo2) == 440, "class info layout");
_Static_assert(sizeof(BusInfo) == 276 && sizeof(ParameterInfo) == 792, "info layout");
_Static_assert(sizeof(ProcessSetup) == 24 && sizeof(AudioBusBuffers) == 24 && sizeof(ProcessData) == 80, "process layout");
_Static_assert(sizeof(ProcessContext) == 112 && offsetof(ProcessContext, project_beats) == 40 && offsetof(ProcessContext, tempo) == 72, "context layout");
_Static_assert(sizeof(Event) == 48 && offsetof(Event, type) == 18 && offsetof(Event, on) == 24, "event layout");
_Static_assert(offsetof(Event, on.velocity) == 32 && offsetof(Event, on.note_id) == 40 && offsetof(Event, off.velocity) == 28 && offsetof(Event, off.note_id) == 32, "note layout");
_Static_assert(offsetof(ParameterInfo, step_count) == 772 && offsetof(ParameterInfo, default_value) == 776 && offsetof(ParameterInfo, flags) == 788, "parameter layout");
