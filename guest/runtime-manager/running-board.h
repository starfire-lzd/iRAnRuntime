// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <errno.h>
#include <mach/mach.h>
#include <stdint.h>
#include <unistd.h>

// Private RuntimeManager protocol. Handles are valid within one bootstrap namespace.
#define RB_SCENE_SERVICE "dev.iosruntime.scene-host"
enum { RB_QUERY = 5200, RB_SUBSCRIBE, RB_CANCEL, RB_ACQUIRE, RB_RELEASE, RB_RESPONSE, RB_CHANGE };
// Fire-and-forget RuntimeManager request: payload is a NUL-terminated bundle id.
enum { RB_LAUNCH_APP = 5210, RB_LAUNCH_PAYLOAD_MAX = 512 };
// Internal query used by the scene host to locate a just-launched alternate app.
enum { RB_QUERY_ALT = 5220 };
enum { RB_APP = 1, RB_HOST = 2 };
enum { RB_RUNNING = 1, RB_FOREGROUND, RB_EXITED };

typedef struct {
    uint32_t role, generation;
    pid_t pid;
    int state, wait_status;
} RBRecord;

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t events;
    RBRecord record;
    int error;
} RBMessage;

typedef struct {
    RBMessage message;
    mach_msg_max_trailer_t trailer;
} RBEnvelope;

static inline int rb_receive(mach_port_t port, int id, RBRecord *record, unsigned timeout) {
    RBEnvelope response = {0};
    mach_msg_header_t *h = &response.message.header;
    kern_return_t kr = mach_msg(h, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                                sizeof response, port, timeout, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS)
        return kr == MACH_RCV_TIMED_OUT ? ETIMEDOUT : EIO;
    if (h->msgh_id != id || h->msgh_size != sizeof(RBMessage) ||
        (h->msgh_bits & MACH_MSGH_BITS_COMPLEX)) {
        mach_msg_destroy(h);
        return EPROTO;
    }
    if (!response.message.error)
        *record = response.message.record;
    return response.message.error;
}

static inline int rb_call(int op, RBRecord *record, mach_port_t events) {
    mach_port_t reply;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply))
        return ENOMEM;
    RBMessage request = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
            .msgh_remote_port = bootstrap_port, .msgh_local_port = reply,
            .msgh_size = sizeof request, .msgh_id = op,
        },
        .record = *record,
    };
    if (events) {
        request.header.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        request.body.msgh_descriptor_count = 1;
        request.events.name = events;
        request.events.disposition = MACH_MSG_TYPE_MAKE_SEND;
        request.events.type = MACH_MSG_PORT_DESCRIPTOR;
    }
    int error = mach_msg(&request.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof request,
                         0, MACH_PORT_NULL, 2000, MACH_PORT_NULL)
        ? EIO : rb_receive(reply, RB_RESPONSE, record, 2000);
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    return error;
}

void rb_set_provider(pid_t pid);
void rb_started(int role, pid_t pid);
void rb_exited(pid_t pid, int status);
void rb_handle(mach_msg_header_t *header, pid_t caller);
