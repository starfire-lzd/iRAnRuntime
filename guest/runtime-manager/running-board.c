// SPDX-License-Identifier: GPL-3.0-or-later
#include "running-board.h"
#include <stdbool.h>
#include <stdio.h>

// Single foreground app and single scene host. Each can monitor the other.
// Only the manager's spawn/reap loop mutates these records.
typedef struct {
    RBRecord record;
    mach_port_t observer;
} Slot;

static Slot app, host;
static uint32_t generation;

static void unsubscribe(Slot *slot) {
    if (slot->observer)
        mach_port_deallocate(mach_task_self(), slot->observer);
    slot->observer = MACH_PORT_NULL;
}

static bool deliver(mach_port_t port, const RBRecord *record, int error, bool change) {
    RBMessage response = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(change ? MACH_MSG_TYPE_COPY_SEND : MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
            .msgh_size = sizeof response, .msgh_remote_port = port,
            .msgh_id = change ? RB_CHANGE : RB_RESPONSE,
        },
        .error = error,
    };
    if (!error)
        response.record = *record;
    if (mach_msg(&response.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof response,
                 0, MACH_PORT_NULL, 0, MACH_PORT_NULL) == KERN_SUCCESS)
        return true;
    if (!change)
        mach_port_deallocate(mach_task_self(), port);
    return false;
}

static void transition(Slot *slot, int state, int status) {
    slot->record.state = state;
    slot->record.wait_status = status;
    if (slot->observer && !deliver(slot->observer, &slot->record, 0, true))
        unsubscribe(slot);
    fprintf(stderr, "RuntimeBoard role=%u pid=%d generation=%u state=%d wait=%d\n",
            slot->record.role, slot->record.pid, slot->record.generation, state, status);
}

static pid_t provider;

void rb_set_provider(pid_t pid) {
    provider = pid;
}

void rb_started(int role, pid_t pid) {
    Slot *slot = role == RB_APP ? &app : &host;
    slot->record = (RBRecord){.role = role, .pid = pid, .generation = ++generation};
    transition(slot, RB_RUNNING, 0);
}

void rb_exited(pid_t pid, int status) {
    if (pid == provider)
        provider = 0;
    Slot *slot = pid == app.record.pid ? &app : pid == host.record.pid ? &host : NULL;
    if (!slot)
        return;
    unsubscribe(slot == &host ? &app : &host);
    if (slot == &host && app.record.state == RB_FOREGROUND)
        transition(&app, RB_RUNNING, 0);
    transition(slot, RB_EXITED, status);
    unsubscribe(slot);
    slot->record = (RBRecord){0};
}

void rb_handle(mach_msg_header_t *header, pid_t caller) {
    RBMessage *request = (RBMessage *)header;
    int op = header->msgh_id;
    bool complex = (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0;
    if (header->msgh_size != sizeof *request || !header->msgh_remote_port ||
        MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE ||
        complex != (op == RB_SUBSCRIBE) ||
        (complex && (request->body.msgh_descriptor_count != 1 ||
                     request->events.type != MACH_MSG_PORT_DESCRIPTOR ||
                     request->events.disposition != MACH_MSG_TYPE_PORT_SEND ||
                     !MACH_PORT_VALID(request->events.name)))) {
        mach_msg_destroy(header);
        return;
    }
    RBRecord key = request->record;
    Slot *slot = key.role == RB_APP ? &app : key.role == RB_HOST ? &host : NULL;
    int error = 0;
    if (caller <= 0 || (caller != app.record.pid && caller != host.record.pid &&
                        !(caller == provider && op == RB_QUERY)))
        error = EPERM;
    else if (!slot || !slot->record.pid)
        error = ESRCH;
    else if (op != RB_QUERY && (key.generation != slot->record.generation || key.pid != slot->record.pid))
        error = ESTALE;
    else if (op == RB_SUBSCRIBE || op == RB_CANCEL) {
        if (caller == slot->record.pid)
            error = EPERM;
        else {
            unsubscribe(slot);
            if (op == RB_SUBSCRIBE) {
                slot->observer = request->events.name;
                request->events.name = MACH_PORT_NULL;
            }
        }
    } else if (op == RB_ACQUIRE || op == RB_RELEASE) {
        if (caller != host.record.pid || slot != &app)
            error = EPERM;
        else if (app.record.state != (op == RB_ACQUIRE ? RB_FOREGROUND : RB_RUNNING))
            transition(&app, op == RB_ACQUIRE ? RB_FOREGROUND : RB_RUNNING, 0);
    }
    mach_port_t port = header->msgh_remote_port;
    header->msgh_remote_port = MACH_PORT_NULL;
    mach_msg_destroy(header);
    if (!deliver(port, slot ? &slot->record : NULL, error, false) && !error && op == RB_SUBSCRIBE)
        unsubscribe(slot);
}
