// SPDX-License-Identifier: GPL-3.0-or-later
#include "listener.h"
#include <dispatch/dispatch.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>

extern xpc_connection_t mach_listener(const char *, dispatch_queue_t, uint64_t)
    __asm__("_xpc_connection_create_mach_service");

typedef struct RuntimeXpcPeer {
    xpc_connection_t connection;
    void *context;
    struct RuntimeXpcPeer *next;
} RuntimeXpcPeer;

struct RuntimeXpcListener {
    xpc_connection_t connection;
    dispatch_queue_t queue;
    dispatch_group_t drained;
    RuntimeXpcCallbacks callbacks;
    void *context;
    RuntimeXpcPeer *peers;
    atomic_uint references;
    bool stopped;
};

static void listener_release(RuntimeXpcListener *listener) {
    if (atomic_fetch_sub(&listener->references, 1) == 1) {
        dispatch_release(listener->queue);
        dispatch_release(listener->drained);
        free(listener);
    }
}

static void close_peer(RuntimeXpcListener *listener, RuntimeXpcPeer *peer) {
    if (peer->context) {
        void *context = peer->context;
        peer->context = NULL;
        listener->callbacks.close(context);
    }
}

RuntimeXpcListener *runtime_xpc_listener_start(const char *name, const char *queue_label,
        const RuntimeXpcCallbacks *callbacks, void *context, int *error) {
    RuntimeXpcListener *listener = calloc(1, sizeof *listener);
    if (!listener) { if (error) *error = ENOMEM; return NULL; }
    atomic_init(&listener->references, 2);
    listener->callbacks = *callbacks;
    listener->context = context;
    listener->drained = dispatch_group_create();
    listener->queue = dispatch_queue_create(queue_label, DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(listener->queue, listener, listener, NULL);
    listener->connection = mach_listener(name, listener->queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (!listener->connection) {
        if (error) *error = EIO;
        listener_release(listener);
        listener_release(listener);
        return NULL;
    }
    dispatch_group_enter(listener->drained);
    xpc_connection_set_event_handler(listener->connection, ^(xpc_object_t event) {
        if (event == XPC_ERROR_CONNECTION_INVALID) {
            dispatch_group_leave(listener->drained);
            listener_release(listener);
            return;
        }
        if (xpc_get_type(event) != XPC_TYPE_CONNECTION) return;
        xpc_connection_t connection = (xpc_connection_t)event;
        RuntimeXpcPeer *peer = calloc(1, sizeof *peer);
        if (!peer) {
            xpc_connection_set_event_handler(connection, ^(xpc_object_t ignored) { (void)ignored; });
            xpc_connection_resume(connection);
            xpc_connection_cancel(connection);
            return;
        }
        atomic_fetch_add(&listener->references, 1);
        dispatch_group_enter(listener->drained);
        peer->connection = xpc_retain(connection);
        xpc_connection_set_target_queue(connection, listener->queue);
        peer->next = listener->peers;
        listener->peers = peer;
        if (!listener->stopped) peer->context = listener->callbacks.open(connection, listener->context);
        xpc_connection_set_event_handler(connection, ^(xpc_object_t message) {
            if (xpc_get_type(message) == XPC_TYPE_DICTIONARY) {
                if (peer->context && !listener->stopped) listener->callbacks.message(peer->context, message);
                return;
            }
            if (xpc_get_type(message) != XPC_TYPE_ERROR) return;
            close_peer(listener, peer);
            if (message != XPC_ERROR_CONNECTION_INVALID) { xpc_connection_cancel(connection); return; }
            RuntimeXpcPeer **position = &listener->peers;
            while (*position && *position != peer) position = &(*position)->next;
            if (*position) *position = peer->next;
            xpc_release(peer->connection);
            free(peer);
            dispatch_group_leave(listener->drained);
            listener_release(listener);
        });
        xpc_connection_resume(connection);
        if (!peer->context) xpc_connection_cancel(connection);
    });
    xpc_connection_resume(listener->connection);
    if (error) *error = 0;
    return listener;
}

void runtime_xpc_listener_stop(RuntimeXpcListener *listener) {
    if (!listener) return;
    void (^stop)(void) = ^{
        if (listener->stopped) return;
        listener->stopped = true;
        for (RuntimeXpcPeer *peer = listener->peers; peer; peer = peer->next) {
            close_peer(listener, peer);
            xpc_connection_cancel(peer->connection);
        }
        xpc_connection_cancel(listener->connection);
        xpc_release(listener->connection);
        listener->connection = NULL;
    };
    if (dispatch_get_specific(listener)) stop();
    else {
        dispatch_sync(listener->queue, stop);
        dispatch_group_wait(listener->drained, DISPATCH_TIME_FOREVER);
    }
    listener_release(listener);
}

dispatch_queue_t runtime_xpc_listener_queue(RuntimeXpcListener *listener) {
    return listener ? listener->queue : NULL;
}
