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
// Query the installed catalog without starting the requested application.
enum { RB_CAN_LAUNCH = 5221, RB_TERMINATE = 5222, RB_WATCH_APPS = 5223, RB_NEXT_APP = 5224 };
enum { RB_DEVICE = 5229, RB_SHUTDOWN = 5230, RB_WATCH_DEVICE = 5231 };
// RB_BY_PID is a query key for RuntimeServices. Results always carry the actual role.
enum { RB_APP = 1, RB_HOST = 2, RB_DAEMON = 3, RB_BY_PID = 4 };
enum { RB_NEXT_SERVICE = 5236, RB_ENDPOINT_QUERY = 5237, RB_SYNC_CATALOG = 5238, RB_LAUNCH_EXTENSION = 5239 };
// Only RB_ACQUIRE owns the main foreground. Other visible scenes hold independent references.
enum { RB_VISIBLE = 5225, RB_HIDDEN = 5226 };
// Only RuntimeServices grants assertions: APP pid/generation target, positive
// wait_status token, and state = holder PID. Repeating a token never renews it.
// Ordinary grants last 30 seconds; audio and location last until revoked.
enum { RB_LOCATION = 5232, RB_GRANT = 5233, RB_REVOKE = 5234, RB_AUDIO_GRANT = 5235 };
enum { RB_RUNNING = 1, RB_FOREGROUND, RB_EXITED, RB_SUSPENDED, RB_TERMINATING };

// Only the board watch receives deadline events. wait_status identifies the grant.
enum { RB_TASK_EXPIRING = 6, RB_TASK_EXPIRED, RB_IDLE_SLEEP_CHANGED };
enum {
    RB_ACCESSORY = 5240, RB_BLUETOOTH, RB_BACKGROUND_UI, RB_VIEW_SERVICE, RB_EXTENSION,
    RB_INTERAPP_AUDIO, RB_VOIP, RB_RECORDING, RB_WORKOUT, RB_LOCATION_PROCESSING,
    RB_IDLE_GRANT, RB_PREFETCH, RB_RESOURCE
};

static inline int rb_timed_operation(int op) {
    return op == RB_GRANT || op == RB_RESOURCE || (op >= RB_ACCESSORY && op <= RB_LOCATION_PROCESSING);
}

static inline int rb_grant_operation(int op) {
    return rb_timed_operation(op) || op == RB_LOCATION || op == RB_AUDIO_GRANT ||
           op == RB_REVOKE || op == RB_IDLE_GRANT;
}

// Modifiers are applied together with the grant and share its lifetime.
enum { RB_EFFECT_GPU = 1, RB_EFFECT_PROTECT = 2 };
typedef struct {
    uint32_t duration_ms, warning_ms;
    uint32_t effects, memory_priority, cpu_max_percent;
} RBDemand;

typedef struct {
    uint32_t role, generation;
    pid_t pid;
    int state, wait_status;
    uint32_t visible;  // Any visible scene, independent of the main display focus.
    RBDemand demand;
    audit_token_t audit;
    char bundle[RB_LAUNCH_PAYLOAD_MAX];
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
    kern_return_t kr = mach_msg(h, MACH_RCV_MSG | (timeout ? MACH_RCV_TIMEOUT : 0), 0,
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
        request.events.disposition = op == RB_ENDPOINT_QUERY ? MACH_MSG_TYPE_COPY_SEND : MACH_MSG_TYPE_MAKE_SEND;
        request.events.type = MACH_MSG_PORT_DESCRIPTOR;
    }
    int error = mach_msg(&request.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof request,
                         0, MACH_PORT_NULL, 2000, MACH_PORT_NULL)
        ? EIO : rb_receive(reply, RB_RESPONSE, record, op == RB_SYNC_CATALOG ? 12000 : 2000);
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    return error;
}

static inline int rb_endpoint_query(mach_port_t endpoint, RBRecord *record) {
    if (!MACH_PORT_VALID(endpoint)) return EINVAL;
    *record = (RBRecord){0};
    return rb_call(RB_ENDPOINT_QUERY, record, endpoint);
}

void rb_set_provider(pid_t pid);
void rb_identify_service(audit_token_t audit);
void rb_started(int role, pid_t pid);
void rb_started_app(pid_t pid, const char *bundle);
int runtime_control(int op, int state);
int runtime_can_launch(const char *bundle);
int runtime_prefetch(pid_t pid);
int runtime_background_mode(pid_t pid, const char *mode);
int runtime_background_location(pid_t pid);
int runtime_background_audio(pid_t pid);
int runtime_terminate(pid_t pid);
int rb_request_termination(pid_t pid);
void rb_tick(void);
void rb_exited(pid_t pid, int status);
void rb_handle(mach_msg_header_t *header, pid_t caller, pid_t endpoint_pid);
