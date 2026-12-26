// The objects a VST3 plugin calls back into. See vst3_host.m.
#pragma once
#include "vst3_abi.h"
#import <Foundation/Foundation.h>
#include <stdbool.h>

#define PARAM_QUEUES 64
#define QUEUE_POINTS 48 // one every 32 frames of a chunk, and breakpoints
#define MOST_VST3_EVENTS 768

typedef struct {
    IParamValueQueue iface;
    uint32_t id;
    int32_t count;
    struct { int32_t offset; double value; } points[QUEUE_POINTS]; // by offset
} ParamQueue;

// The parameter changes of one block. No reference counts: it lives in its plugin.
typedef struct {
    IParameterChanges iface;
    int32_t count;
    ParamQueue queues[PARAM_QUEUES];
} ParamChanges;

typedef struct {
    IEventList iface;
    int32_t count;
    Event events[MOST_VST3_EVENTS];
} Events;

// Real-time safe.
void param_changes_init(ParamChanges *c);
ParamQueue *param_changes_queue(ParamChanges *c, uint32_t id); // that parameter's, added if need be; NULL when all are taken
void param_queue_put(ParamQueue *q, int32_t offset, double value); // replaces a point at the same offset; if full, the last one
IEventList *vst3_no_events(void);
void events_init(Events *e);
bool events_add(Events *e, const Event *event); // false when it is full

// Which thread renders, if any: there the host's objects come from a pool or not at all.
void vst3_rendering(bool on);
void vst3_warm_pool(void);  // before the first plugin is made
void vst3_host_poll(void);  // main thread: logs what could not be made
IHostApplication *vst3_host(void);
IBStream *vst3_stream(NSData *content); // one reference, released by the caller
NSData *vst3_stream_data(IBStream *s);
bool vst3_same(const TUID a, const TUID b);
