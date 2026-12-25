// The objects a VST3 plugin calls back into. See vst3_host.m.
#pragma once
#include "vst3_abi.h"
#import <Foundation/Foundation.h>
#include <stdbool.h>

#define PARAM_QUEUES 64

typedef struct {
    IParamValueQueue iface;
    uint32_t id;
    int32_t points; // 0 or 1: only the last value in a block is kept
    double value;
} ParamQueue;

// The parameter changes of one block. No reference counts: it lives in its plugin.
typedef struct {
    IParameterChanges iface;
    int32_t count;
    ParamQueue queues[PARAM_QUEUES];
} ParamChanges;

// Real-time safe.
void param_changes_init(ParamChanges *c);
bool param_changes_put(ParamChanges *c, uint32_t id, double value); // false when every queue is taken
IEventList *vst3_no_events(void);

IHostApplication *vst3_host(void);
IBStream *vst3_stream(NSData *content); // one reference, released by the caller
NSData *vst3_stream_data(IBStream *s);
bool vst3_same(const TUID a, const TUID b);
