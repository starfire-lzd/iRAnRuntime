// SPDX-License-Identifier: GPL-3.0-or-later
#include "running-board.h"
#include <stdbool.h>
#include <stdio.h>

// At most four managed apps plus the scene host. Only the manager's
// spawn/reap loop mutates these records.
#define MAX_APPS 4
typedef struct {
    RBRecord record;
    mach_port_t observer;
} Slot;

static Slot apps[MAX_APPS], host;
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

static Slot *app_slot_for_pid(pid_t pid) {
    for (size_t i = 0; i < MAX_APPS; ++i)
        if (apps[i].record.pid && apps[i].record.pid == pid) return &apps[i];
    return NULL;
}

static bool is_known_pid(pid_t pid) {
    return pid == provider || (host.record.pid && pid == host.record.pid) || app_slot_for_pid(pid);
}

static Slot *front_app(void) {
    for (size_t i = 0; i < MAX_APPS; ++i)
        if (apps[i].record.pid && apps[i].record.state == RB_FOREGROUND) return &apps[i];
    for (size_t i = 0; i < MAX_APPS; ++i)
        if (apps[i].record.pid) return &apps[i];
    return NULL;
}

void rb_set_provider(pid_t pid) { provider = pid; }

void rb_started(int role, pid_t pid) {
    if (role == RB_APP) {
        Slot *slot = app_slot_for_pid(pid);
        if (!slot) {
            for (size_t i = 0; i < MAX_APPS && !slot; ++i)
                if (!apps[i].record.pid) slot = &apps[i];
            for (size_t i = 0; i < MAX_APPS && !slot; ++i)
                if (apps[i].record.state != RB_FOREGROUND) slot = &apps[i];
            if (!slot) slot = &apps[0];
        }
        slot->record = (RBRecord){.role = role, .pid = pid, .generation = ++generation};
        transition(slot, RB_RUNNING, 0);
        return;
    }
    host.record = (RBRecord){.role = role, .pid = pid, .generation = ++generation};
    transition(&host, RB_RUNNING, 0);
}

void rb_exited(pid_t pid, int status) {
    if (pid == provider)
        provider = 0;
    if (pid == host.record.pid) {
        for (size_t i = 0; i < MAX_APPS; ++i) {
            unsubscribe(&apps[i]);
            if (apps[i].record.pid && apps[i].record.state == RB_FOREGROUND)
                transition(&apps[i], RB_RUNNING, 0);
        }
        transition(&host, RB_EXITED, status);
        unsubscribe(&host);
        host.record = (RBRecord){0};
        return;
    }
    Slot *slot = app_slot_for_pid(pid);
    if (!slot) return;
    bool wasForeground = slot->record.state == RB_FOREGROUND;
    transition(slot, RB_EXITED, status);
    unsubscribe(slot);
    slot->record = (RBRecord){0};
    if (wasForeground) {
        Slot *next = front_app();
        if (next) transition(next, RB_FOREGROUND, 0);
    }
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
    Slot *slot = NULL;
    int error = 0;
    if (caller <= 0 || !is_known_pid(caller))
        error = EPERM;
    else if (key.role == RB_HOST)
        slot = host.record.pid ? &host : NULL;
    else if (key.role == RB_APP) {
        if (key.pid)
            slot = app_slot_for_pid(key.pid);
        else
            slot = front_app();
    }
    if (!error && op == RB_QUERY_ALT) {
        slot = NULL;
        if (key.role != RB_APP)
            error = EINVAL;
        else {
            for (size_t i = 0; i < MAX_APPS; ++i)
                if (apps[i].record.pid && apps[i].record.pid != provider &&
                    apps[i].record.pid != host.record.pid &&
                    apps[i].record.state != RB_FOREGROUND) {
                    slot = &apps[i];
                    break;
                }
            if (!slot)
                error = ESRCH;
        }
    }
    if (!error && !slot)
        error = ESRCH;
    if (!error && op != RB_QUERY && op != RB_QUERY_ALT && op != RB_SUBSCRIBE && op != RB_CANCEL &&
        (key.generation != slot->record.generation || key.pid != slot->record.pid))
        error = ESTALE;
    if (!error && (op == RB_SUBSCRIBE || op == RB_CANCEL)) {
        if (caller == slot->record.pid)
            error = EPERM;
        else {
            unsubscribe(slot);
            if (op == RB_SUBSCRIBE) {
                slot->observer = request->events.name;
                request->events.name = MACH_PORT_NULL;
            }
        }
    } else if (!error && (op == RB_ACQUIRE || op == RB_RELEASE)) {
        if (caller != host.record.pid || key.role != RB_APP)
            error = EPERM;
        else if (key.pid != slot->record.pid || key.generation != slot->record.generation)
            error = ESTALE;
        else if (op == RB_ACQUIRE) {
            for (size_t i = 0; i < MAX_APPS; ++i)
                if (&apps[i] != slot && apps[i].record.pid && apps[i].record.state == RB_FOREGROUND)
                    transition(&apps[i], RB_RUNNING, 0);
            if (slot->record.state != RB_FOREGROUND)
                transition(slot, RB_FOREGROUND, 0);
        } else if (slot->record.state == RB_FOREGROUND) {
            transition(slot, RB_RUNNING, 0);
        }
    }
    if (op == RB_QUERY_ALT)
        fprintf(stderr, "RuntimeBoard alt query caller=%d error=%d pid=%d\n", caller, error,
                slot ? slot->record.pid : 0);
    mach_port_t port = header->msgh_remote_port;
    header->msgh_remote_port = MACH_PORT_NULL;
    mach_msg_destroy(header);
    if (!deliver(port, slot ? &slot->record : NULL, error, false) && !error && op == RB_SUBSCRIBE)
        unsubscribe(slot);
}
