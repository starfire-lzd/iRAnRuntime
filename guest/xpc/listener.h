// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <xpc/xpc.h>

typedef struct RuntimeXpcListener RuntimeXpcListener;
typedef struct {
    void *(*open)(xpc_connection_t peer, void *context);
    void (*message)(void *peer_context, xpc_object_t event);
    void (*close)(void *peer_context);
} RuntimeXpcCallbacks;

RuntimeXpcListener *runtime_xpc_listener_start(const char *name, const char *queue_label,
        const RuntimeXpcCallbacks *callbacks, void *context, int *error);
void runtime_xpc_listener_stop(RuntimeXpcListener *listener);

// Borrowed queue; valid while the caller owns the listener.
dispatch_queue_t runtime_xpc_listener_queue(RuntimeXpcListener *listener);
