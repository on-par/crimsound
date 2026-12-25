// Plugin hosting. plugins.m keeps the catalog and the insert slots, plugin_au.m and plugin_vst3.m
// each implement one PluginKind, and plugin_window.m shows editors. All of it runs on the main
// thread except PluginKind.render and plugins_run.
#pragma once
#include "internal.h"
#import <Cocoa/Cocoa.h>

typedef struct Plugin Plugin;

// Shows `view` in the plugin's window; `owner` lives as long as the view does. A `resizable` view
// follows the window, any other view dictates the window's size.
typedef void (^PluginShowView)(NSView *view, id owner, bool resizable);
// Receives a plugin that is ready to render, or NULL and why not.
typedef void (^PluginCreated)(Plugin *plugin, OSStatus status);

// A parameter automation can drive. Lanes and edits carry values from 0 to 1.
typedef struct {
    uint32_t id;
    float min, max; // what 0 and 1 stand for
    bool ramps;     // the plugin interpolates by itself
    char name[64];
} PluginParam;

typedef struct {
    uint32_t id;
    double value;
} PluginEdit;

#define MAX_PARAMS 4096
#define EDIT_RING 1024 // a power of two

typedef struct {
    // Audio thread. Reads `n` <= CHUNK frames from `in` and writes as many to `out`; never in place.
    // First applies the edits in the ring, then the lanes in `now->autos` that drive this slot.
    OSStatus (*render)(Plugin *p, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n);
    NSDictionary *(*save)(Plugin *p, OSStatus *status); // a property list
    OSStatus (*restore)(Plugin *p, NSDictionary *state);
    void (*open_view)(Plugin *p, PluginShowView show);
    void (*close_view)(Plugin *p);
    void (*destroy)(Plugin *p);
    double (*get)(Plugin *p, const PluginParam *param);              // from 0 to 1
    void (*show)(Plugin *p, const PluginParam *param, double value); // tells the editor, not the audio
    OSStatus (*midi)(Plugin *p, const DawMidi *event); // audio thread, before `render`; instruments only
    uint32_t (*latency)(Plugin *p); // in frames
    double (*tail)(Plugin *p);      // in seconds, HUGE_VAL if it never ends
    // While it is not rendered: back to silence, and ready for real time or for a bounce.
    void (*reset)(Plugin *p, bool offline);
    bool rests;                     // a new latency holds only after `reset`
} PluginKind;

// The first member of every hosted plugin.
struct Plugin {
    const PluginKind *kind;
    char id[64];
    _Atomic OSStatus fault; // last render failure not reported yet
    bool fault_logged;
    uint32_t latency;               // main thread only
    _Atomic bool latency_changed;   // set on any thread
    float wet;              // audio thread only: 0 dry, 1 processed
    uint64_t retired_at;
    Plugin *next_retired;
    uint32_t slot;
    // Never change once the plugin is live. `by_id` lists the places in `params` by rising id.
    PluginParam *params;
    uint16_t *by_id;
    uint32_t param_count;
    // Edits on their way from the main thread to the audio thread.
    PluginEdit ring[EDIT_RING];
    _Atomic uint32_t ring_head, ring_tail;
};

const PluginParam *plugin_param(const Plugin *p, uint32_t id); // any thread; NULL if it has no such parameter
bool plugin_push_edit(Plugin *p, uint32_t id, double value);   // main thread
bool plugin_next_edit(Plugin *p, PluginEdit *out);             // audio thread
// Makes room for up to `count` parameters. A kind then fills some of them in and sets `param_count`.
bool plugin_reserve_params(Plugin *p, uint32_t count);
void plugin_free(Plugin *p); // what the functions above allocated, and `p`
// Main thread: a parameter was moved in the plugin's own editor.
void plugin_edited(Plugin *p, uint32_t param, uint32_t phase, double value);

void plugin_log(const char *level, const char *op, OSStatus status, const char *id, NSString *detail);

typedef struct {
    NSString *id, *name, *maker, *kind;
} PluginEntry;

// How the ids of Audio Unit instruments begin.
#define INSTRUMENT_ID "au:61756d75:"
typedef void (^PluginFound)(PluginEntry entry);

// Ids are `au:<type>:<subtype>:<manufacturer>` in hex and `vst3:<class id>` in hex.
uint32_t au_scan(PluginFound found);   // returns how many Audio Units of any type are installed
void au_create(const char *id, PluginCreated created);
uint32_t vst3_scan(PluginFound found); // returns how many bundles were loaded
void vst3_create(const char *id, PluginCreated created);
void vst3_unload(void);

int32_t plugin_window_open(Plugin *p, NSString *title);
void plugin_window_close(Plugin *p);
bool plugin_window_showing(Plugin *p);
