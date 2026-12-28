// Plugin hosting. plugins.m keeps the catalog and the insert slots, plugin_au.m and plugin_vst3.m
// each implement one PluginKind, and plugin_window.m shows editors. All of it runs on the main
// thread except what says otherwise. Plugins call back on any thread they like: see PluginRing.
#pragma once
#include "mac.h"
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
    uint32_t id, phase; // DAW_EDIT_*
    double value;
} PluginEdit;

#define MAX_PARAMS 4096
#define EDIT_RING 1024 // a power of two

// Any number of threads put edits in without waiting, and one takes them out. A cell's turn says whose
// it is: the writer's of that number, or one more once it is written.
typedef struct {
    struct { _Atomic uint32_t turn; PluginEdit edit; } cells[EDIT_RING];
    _Atomic uint32_t head;
    uint32_t tail;           // the reader's
    _Atomic uint32_t lost;   // did not fit
} PluginRing;

typedef struct {
    // Audio thread. Reads `n` <= CHUNK frames from `in` and writes as many to `out`; never in place.
    // Also applies the edits in `to_audio`, and the lanes `plugin_lanes` gives.
    OSStatus (*render)(Plugin *p, const PluginTime *now, const float *const in[2], float *const out[2], uint32_t n);
    NSDictionary *(*save)(Plugin *p, OSStatus *status); // a property list
    OSStatus (*restore)(Plugin *p, NSDictionary *state);
    NSArray<NSString *> *(*presets)(Plugin *p);     // the names of those it comes with
    OSStatus (*load_preset)(Plugin *p, uint32_t ix);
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
    void (*silence)(Plugin *p);     // only cuts what still sounds, as quickly as it can; instruments only
    bool rests;                     // a new latency holds only after `reset`
} PluginKind;

// How a plugin is taken out of the audio thread's hands for a moment, and an instrument silenced after a
// stop. The audio thread asks, the main thread shuts and opens. While it is shut nothing renders it.
enum { GATE_OPEN, GATE_ASKED, GATE_SHUT };
#define LATE_EVENTS 128

// The first member of every hosted plugin.
struct Plugin {
    const PluginKind *kind;
    char id[64];
    _Atomic OSStatus fault; // last render failure not reported yet
    bool fault_logged;
    uint32_t latency;               // main thread only
    _Atomic bool latency_changed;   // set on any thread
    bool instrument;
    bool offline;           // changes only while nothing renders
    _Atomic uint32_t gate;
    _Atomic(void *) inside; // the thread that has it render
    uint64_t born;          // follows only automation newer than this
    // Audio thread only.
    float wet;              // 0 dry, 1 processed
    bool parting;           // on its way to another slot
    bool displaced;         // has come to another slot and may still have keys down from the last
    float level;            // of an instrument
    bool rolled, hushing, muted;
    uint64_t next_pos;      // where it should go on, if it rolled
    uint32_t down[16][4], channels; // the keys that are down, and channels used so far, as bits
    uint32_t late_count;
    DawMidi late[LATE_EVENTS]; // came while the gate was shut
    uint64_t retired_at;
    Plugin *next_retired;
    _Atomic uint32_t slot;
    // Main thread only: whether its state may have changed unseen, since when, and until when that means
    // nothing because we did it; and the state handed over last.
    bool stirred, by_hand, fickle;
    uint64_t stirred_ms, deaf_until_ms;
    CFDictionaryRef known;
    // Never change once the plugin is live. `by_id` lists the places in `params` by rising id.
    PluginParam *params;
    uint16_t *by_id;
    uint32_t param_count;
    PluginRing to_audio; // edits to apply
    PluginRing to_main;  // what its editor or the plugin itself did
    _Atomic bool changed; // it says that its state is another one, without saying how
};

void plugin_init(Plugin *p, const PluginKind *kind, const char *id, bool instrument); // in zeroed memory

const PluginParam *plugin_param(const Plugin *p, uint32_t id); // any thread; NULL if it has no such parameter
bool plugin_push_edit(Plugin *p, uint32_t id, double value);   // any thread, never waits
bool plugin_next_report(Plugin *p, PluginEdit *out);           // main thread: what it did by itself
bool plugin_next_edit(Plugin *p, PluginEdit *out);             // audio thread
// Audio thread: the lanes that may drive the plugin, or NULL. Not all of them do.
const Autos *plugin_lanes(const Plugin *p, const PluginTime *now);
// Makes room for up to `count` parameters. A kind then fills some of them in and sets `param_count`.
bool plugin_reserve_params(Plugin *p, uint32_t count);
void plugin_free(Plugin *p); // what the functions above allocated, and `p`
// Any thread, never waits: a parameter was moved in the plugin's own editor. The value of a beginning
// or an end does not matter.
void plugin_edited(Plugin *p, uint32_t param, uint32_t phase, double value);
void plugin_stir(Plugin *p, bool by_hand); // main thread: something, or the user, may have changed its state
uint64_t plugin_now_ms(void);

void plugin_log(const char *level, const char *op, OSStatus status, const char *id, NSString *detail);

// `place` is where it is: a VST3 bundle's path, or an Audio Unit's id. `stamp` changes with its version.
@interface PluginEntry : NSObject
@property NSString *id, *name, *maker, *kind, *role, *place, *stamp;
@end

typedef void (^PluginFound)(PluginEntry *entry);

// Ids are `au:<type>:<subtype>:<manufacturer>` in hex and `vst3:<class id>` in hex.
uint32_t au_scan(PluginFound found);   // returns how many Audio Units of any type are installed
bool au_plays(const char *id, bool instrument); // whether it can be one, or an effect
void au_create(const char *id, PluginCreated created);
uint32_t vst3_scan(PluginFound found); // finds bundles without loading them, so they have no ids yet. Returns how many
bool vst3_bring(NSString *path, PluginFound found); // loads a bundle, once. False if that fails
bool vst3_plays(const char *id, bool instrument); // true too if it is not installed
void vst3_create(const char *id, bool instrument, PluginCreated created);
void vst3_poll(void);  // what plugins asked for on some thread
void vst3_unload(void);

// plugin_note.m. Main thread, around loading a plugin, with NULL afterwards.
void plugin_loading(const char *id);
void plugin_note_close(void);
const char *plugins_inside(void *thread); // whose plugin this thread is in now, or NULL. For the handler of a crash

void plugin_checks_stop(void); // plugin_check.m

int32_t plugin_window_open(Plugin *p, NSString *title);
void plugin_window_close(Plugin *p);
bool plugin_window_showing(Plugin *p);
void plugin_window_retitle(Plugin *p, NSString *title);
Plugin *plugin_window_key(void); // whose editor has the keyboard, or NULL
