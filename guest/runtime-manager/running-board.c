// SPDX-License-Identifier: GPL-3.0-or-later
#include "running-board.h"
#include "resource-policy.h"
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <time.h>

extern int pid_suspend(pid_t);
extern int pid_resume(pid_t);

// Only the manager's spawn/reap loop mutates these records.
typedef struct Grant {
    int first, last;
    int operation;
    RBDemand demand;
    uint64_t started, deadline;
    bool warned;
    pid_t holder;
    struct Grant *next;
} Grant;

typedef struct {
    RBRecord record;
    mach_port_t observer;
    unsigned visible;
    bool foreground, visibility_managed;
    uint64_t idle_deadline, terminate_deadline;
    Grant *grants;
    struct runtime_resource_policy policy;
    bool prefetched;
} Slot;

static Slot *apps, host, *daemons;
static size_t daemon_capacity;
static size_t app_capacity;
static uint32_t generation;
typedef struct ProcessEvent {
    RBRecord record;
    struct ProcessEvent *next;
} ProcessEvent;
typedef struct {
    mach_port_t port;
    ProcessEvent *head, *tail;
} ProcessWatch;
static ProcessWatch scene_watch, board_watch;

static void unsubscribe(Slot *slot) {
    if (slot->observer)
        mach_port_deallocate(mach_task_self(), slot->observer);
    slot->observer = MACH_PORT_NULL;
}

static kern_return_t deliver(mach_port_t port, const RBRecord *record, int error, bool change) {
    RBMessage response = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(change ? MACH_MSG_TYPE_COPY_SEND : MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
            .msgh_size = sizeof response, .msgh_remote_port = port,
            .msgh_id = change ? RB_CHANGE : RB_RESPONSE,
        },
        .error = error,
    };
    if (!error && record)
        response.record = *record;
    kern_return_t result = mach_msg(&response.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
        sizeof response, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
    if (result != KERN_SUCCESS && !change)
        mach_port_deallocate(mach_task_self(), port);
    return result;
}

static void unwatch_apps(ProcessWatch *watch) {
    if (watch->port)
        mach_port_deallocate(mach_task_self(), watch->port);
    watch->port = MACH_PORT_NULL;
    while (watch->head) {
        ProcessEvent *event = watch->head;
        watch->head = event->next;
        free(event);
    }
    watch->tail = NULL;
}

static void flush_events(ProcessWatch *watch) {
    while (watch->port && watch->head) {
        kern_return_t result = deliver(watch->port, &watch->head->record, 0, true);
        if (result == MACH_SEND_TIMED_OUT) return;
        if (result != KERN_SUCCESS) { unwatch_apps(watch); return; }
        ProcessEvent *event = watch->head;
        watch->head = event->next;
        free(event);
        if (!watch->head) watch->tail = NULL;
    }
}

static void notify_watch(ProcessWatch *watch, const RBRecord *record) {
    if (!watch->port) return;
    if (!watch->head) {
        kern_return_t result = deliver(watch->port, record, 0, true);
        if (result == KERN_SUCCESS) return;
        if (result != MACH_SEND_TIMED_OUT) { unwatch_apps(watch); return; }
    }
    ProcessEvent *event = calloc(1, sizeof *event);
    if (!event) {
        fputs("RuntimeBoard could not queue process transition\n", stderr);
        unwatch_apps(watch);
        return;
    }
    event->record = *record;
    if (watch->tail) watch->tail->next = event;
    else watch->head = event;
    watch->tail = event;
    flush_events(watch);
}

static void transition(Slot *slot, int state, int status) {
    slot->record.state = state;
    slot->record.wait_status = status;
    slot->record.visible = (state == RB_FOREGROUND || (state == RB_RUNNING && slot->visible));
    if (slot->record.role == RB_APP) notify_watch(&scene_watch, &slot->record);
    notify_watch(&board_watch, &slot->record);
    if (slot->observer && deliver(slot->observer, &slot->record, 0, true) != KERN_SUCCESS)
        unsubscribe(slot);
    fprintf(stderr, "RuntimeBoard role=%u pid=%d generation=%u state=%d wait=%d\n",
            slot->record.role, slot->record.pid, slot->record.generation, state, status);
}

static pid_t provider;
static mach_port_t device_observer;
static RBRecord device_state;

static void unwatch_device(void) {
    if (device_observer) mach_port_deallocate(mach_task_self(), device_observer);
    device_observer = MACH_PORT_NULL;
}

static Slot *app_slot_for_pid(pid_t pid) {
    for (size_t i = 0; i < app_capacity; ++i)
        if (apps[i].record.pid && apps[i].record.pid == pid) return &apps[i];
    return NULL;
}

static uint64_t rb_now(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (uint64_t)time.tv_sec * 1000 + (uint64_t)time.tv_nsec / 1000000;
}

static void report_grant(const Slot *slot, const Grant *grant, const char *event) {
    static const char *const reasons[] = {
        "accessory", "bluetooth", "background-ui", "view-service", "extension",
        "inter-app-audio", "voip", "recording", "workout", "location-processing", "idle-sleep", "prefetch", "resource"
    };
    const char *reason = grant->operation == RB_GRANT ? "task" :
        grant->operation == RB_AUDIO_GRANT ? "audio" : grant->operation == RB_LOCATION ? "location" :
        reasons[grant->operation - RB_ACCESSORY];
    fprintf(stderr, "RuntimeBoard %s=%s reason=%s pid=%d generation=%u holder=%d token=%d start_ms=%llu deadline_ms=%llu\n",
            slot == &host ? "idle" : "cpu", event, reason, slot->record.pid, slot->record.generation, grant->holder, grant->first,
            (unsigned long long)grant->started,
            (unsigned long long)(grant->deadline == UINT64_MAX ? 0 : grant->deadline));
}

static void task_event(const Slot *slot, const Grant *grant, int state) {
    RBRecord event = slot->record;
    event.state = state;
    event.wait_status = grant->first;
    notify_watch(&board_watch, &event);
}

static void finish_grant(Slot *slot, Grant *grant, const char *reason) {
    report_grant(slot, grant, reason);
    grant->deadline = 0;
    grant->holder = 0;
}

static void clear_grants(Slot *slot, const char *reason) {
    while (slot->grants) {
        Grant *grant = slot->grants;
        if (grant->deadline) report_grant(slot, grant, reason);
        slot->grants = grant->next;
        free(grant);
    }
}

static void merge_completed_grants(Slot *slot) {
    for (Grant *grant = slot->grants; grant && grant->next;) {
        Grant *next = grant->next;
        if (!grant->deadline && !next->deadline && grant->last < INT32_MAX && grant->last + 1 == next->first) {
            grant->last = next->last;
            grant->next = next->next;
            free(next);
        } else grant = next;
    }
}

static bool has_grants(const Slot *slot) {
    for (Grant *grant = slot->grants; grant; grant = grant->next)
        if (grant->deadline && grant->operation != RB_RESOURCE) return true;
    return false;
}

static void publish_idle(void) {
    RBRecord event = host.record;
    event.state = RB_IDLE_SLEEP_CHANGED;
    event.wait_status = has_grants(&host);
    notify_watch(&scene_watch, &event);
}

static bool holds(const Slot *slot, int operation) {
    for (Grant *grant = slot->grants; grant; grant = grant->next)
        if (grant->deadline && grant->operation == operation) return true;
    return false;
}

static void withdraw(Slot *slot, int operation) {
    for (Grant *grant = slot->grants; grant; grant = grant->next) {
        if (!grant->deadline || grant->operation != operation) continue;
        task_event(slot, grant, RB_TASK_EXPIRED);
        finish_grant(slot, grant, "session-end");
    }
    merge_completed_grants(slot);
}

static int apply_resources(Slot *slot, bool visible, bool background) {
    struct runtime_resource_policy next = slot->policy;
    if (!next.start_abstime && runtime_resource_get(slot->record.pid, &next)) return errno;
    next.flags = RUNTIME_RESOURCE_MANAGED;
    if (visible || !slot->visibility_managed || slot->idle_deadline || holds(slot, RB_BACKGROUND_UI) ||
        holds(slot, RB_VIEW_SERVICE))
        next.flags |= RUNTIME_RESOURCE_GPU_ALLOWED;
    next.memory_priority = visible ? 90 : background ? 60 : slot->record.state == RB_SUSPENDED ? 10 : 40;
    next.protect_until_ns = slot->terminate_deadline * 1000000;
    next.cpu_max_percent = 0;
    for (Grant *g = slot->grants; g; g = g->next) {
        if (!g->deadline) continue;
        if (g->demand.effects & RB_EFFECT_GPU) next.flags |= RUNTIME_RESOURCE_GPU_ALLOWED;
        if (g->demand.memory_priority > (uint32_t)next.memory_priority)
            next.memory_priority = (int32_t)g->demand.memory_priority;
        if (g->demand.cpu_max_percent && (!next.cpu_max_percent || g->demand.cpu_max_percent < next.cpu_max_percent))
            next.cpu_max_percent = g->demand.cpu_max_percent;
        if ((g->demand.effects & RB_EFFECT_PROTECT) && !slot->terminate_deadline &&
            g->deadline * 1000000 > next.protect_until_ns)
            next.protect_until_ns = g->deadline * 1000000;
    }
    if (!memcmp(&next, &slot->policy, sizeof next)) return 0;
    if (runtime_resource_set(slot->record.pid, &next)) return errno;
    slot->policy = next;
    fprintf(stderr, "RuntimeBoard resources pid=%d generation=%u priority=%d gpu=%d cpu_max=%u protection_ms=%llu\n",
            slot->record.pid, slot->record.generation, next.memory_priority,
            !!(next.flags & RUNTIME_RESOURCE_GPU_ALLOWED), next.cpu_max_percent,
            (unsigned long long)(next.protect_until_ns / 1000000));
    return 0;
}

static int reconcile(Slot *slot, uint64_t now) {
    if (slot == &host) { publish_idle(); return 0; }
    if (!slot->record.pid || slot->record.state == RB_TERMINATING) return 0;
    bool visible = slot->foreground || slot->visible;
    bool background = has_grants(slot);
    bool runnable = !slot->visibility_managed || visible || background;
    if (runnable) {
        slot->idle_deadline = 0;
        if (slot->record.state == RB_SUSPENDED) {
            int error = apply_resources(slot, visible, background);
            if (error) return error;
            if (pid_resume(slot->record.pid)) return errno;
        }
        int state = slot->foreground ? RB_FOREGROUND : RB_RUNNING;
        if (slot->record.state != state) transition(slot, state, 0);
    } else {
        if (slot->record.state == RB_FOREGROUND) transition(slot, RB_RUNNING, 0);
        if (!slot->idle_deadline && slot->record.state != RB_SUSPENDED) slot->idle_deadline = now + 1000;
        if (slot->idle_deadline && now >= slot->idle_deadline) {
            if (pid_suspend(slot->record.pid)) return errno;
            slot->idle_deadline = 0;
            transition(slot, RB_SUSPENDED, 0);
        }
    }
    if (slot->record.visible != visible) {
        slot->record.visible = visible;
        notify_watch(&board_watch, &slot->record);
    }
    return apply_resources(slot, visible, background);
}

static int update_grant(Slot *slot, RBRecord request, int op, uint64_t now) {
    int token = request.wait_status;
    pid_t holder = request.state;
    RBDemand demand = request.demand;
    if (rb_timed_operation(op)) {
        if (!demand.duration_ms) { demand.duration_ms = 30000; demand.warning_ms = 5000; }
        if (demand.duration_ms > 30000 || demand.warning_ms >= demand.duration_ms ||
            demand.cpu_max_percent > 100 || demand.memory_priority > 100) return EINVAL;
    }
    if (token <= 0 || holder <= 0) return EINVAL;
    Grant **position = &slot->grants;
    while (*position && (*position)->last < token) position = &(*position)->next;
    Grant *grant = *position;
    if (grant && grant->first <= token) {
        if (grant->deadline) {
            if (grant->holder != holder || (op != RB_REVOKE &&
                    (grant->operation != op || memcmp(&grant->demand, &demand, sizeof demand)))) return EINVAL;
            if (op == RB_REVOKE) finish_grant(slot, grant, "revoke");
        }
    } else {
        grant = calloc(1, sizeof *grant);
        if (!grant) return ENOMEM;
        grant->first = grant->last = token;
        if (op != RB_REVOKE) {
            grant->holder = holder;
            grant->operation = op;
            grant->started = now;
            grant->demand = demand;
            grant->deadline = rb_timed_operation(op) ? now + demand.duration_ms : UINT64_MAX;
        }
        grant->next = *position;
        *position = grant;
        if (op != RB_REVOKE) {
            int error = reconcile(slot, now);
            if (error) {
                *position = grant->next;
                free(grant);
                reconcile(slot, now);
                return error;
            }
            report_grant(slot, grant, "acquire");
            return 0;
        }
    }
    merge_completed_grants(slot);
    return reconcile(slot, now);
}

static void release_holder(pid_t holder) {
    uint64_t now = rb_now();
    for (size_t i = 0; i < app_capacity; ++i) {
        Slot *slot = &apps[i];
        if (!slot->record.pid || slot->record.pid == holder) continue;
        bool changed = false;
        for (Grant *grant = slot->grants; grant; grant = grant->next)
            if (grant->deadline && grant->holder == holder) {
                finish_grant(slot, grant, "holder-exit");
                changed = true;
            }
        if (!changed) continue;
        merge_completed_grants(slot);
        reconcile(slot, now);
    }
}

int rb_request_termination(pid_t pid) {
    Slot *slot = app_slot_for_pid(pid);
    if (!slot) return ESRCH;
    if (slot->record.state == RB_TERMINATING) return 0;
    if (slot->record.state == RB_SUSPENDED) {
        if (pid_resume(pid)) return errno;
        transition(slot, RB_RUNNING, 0);
    }
    // SceneHost delivers the FrontBoard request on RB_TERMINATING. PID 1 owns the deadline.
    slot->idle_deadline = 0;
    slot->terminate_deadline = rb_now() + 3000;
    apply_resources(slot, slot->record.visible, true);
    transition(slot, RB_TERMINATING, 0);
    return 0;
}

void rb_tick(void) {
    flush_events(&scene_watch);
    flush_events(&board_watch);
    uint64_t now = rb_now();
    for (size_t i = 0; i < app_capacity; ++i) {
        Slot *slot = &apps[i];
        if (!slot->record.pid) continue;
        if (slot->record.state == RB_TERMINATING) {
            if (slot->terminate_deadline && now >= slot->terminate_deadline && !kill(slot->record.pid, SIGKILL))
                slot->terminate_deadline = 0;
            continue;
        }
        for (Grant *grant = slot->grants; grant; grant = grant->next)
            if (grant->deadline && grant->deadline != UINT64_MAX) {
                if (now >= grant->deadline) {
                    task_event(slot, grant, RB_TASK_EXPIRED);
                    finish_grant(slot, grant, "expired");
                } else if (!grant->warned && grant->deadline - now <= grant->demand.warning_ms) {
                    grant->warned = true;
                    task_event(slot, grant, RB_TASK_EXPIRING);
                    report_grant(slot, grant, "expiring");
                }
            }
        merge_completed_grants(slot);
        int error = reconcile(slot, now);
        if (error && error != ESRCH) fprintf(stderr, "RuntimeBoard lifecycle pid=%d error=%d\n", slot->record.pid, error);
    }
}

static bool is_known_pid(pid_t pid) {
    return pid == provider || (host.record.pid && pid == host.record.pid) || app_slot_for_pid(pid);
}

static Slot *front_app(void) {
    for (size_t i = 0; i < app_capacity; ++i)
        if (apps[i].record.pid && apps[i].record.state == RB_FOREGROUND) return &apps[i];
    for (size_t i = 0; i < app_capacity; ++i)
        if (apps[i].record.pid && apps[i].record.state != RB_TERMINATING) return &apps[i];
    return NULL;
}

void rb_set_provider(pid_t pid) {
    if (provider == pid) return;
    unwatch_device();
    unwatch_apps(&board_watch);
    provider = pid;
    if (host.grants) {
        clear_grants(&host, "provider-exit");
        publish_idle();
    }
    uint64_t now = rb_now();
    for (size_t i = 0; i < app_capacity; ++i) {
        if (!apps[i].grants) continue;
        clear_grants(&apps[i], "provider-exit");
        reconcile(&apps[i], now);
    }
}

static Slot *new_slot(Slot **slots, size_t *count) {
    for (size_t i = 0; i < *count; ++i)
        if (!(*slots)[i].record.pid) return &(*slots)[i];
    size_t old = *count, capacity = old ? old * 2 : 4;
    Slot *grown = realloc(*slots, capacity * sizeof *grown);
    if (!grown) return NULL;
    memset(grown + old, 0, (capacity - old) * sizeof *grown);
    *slots = grown;
    *count = capacity;
    return &grown[old];
}

static Slot *service_slot(pid_t pid) {
    if (pid <= 0) return NULL;
    if (host.record.pid == pid) return &host;
    for (size_t i = 0; i < daemon_capacity; ++i)
        if (daemons[i].record.pid == pid) return &daemons[i];
    return NULL;
}

// The first bootstrap message identifies services that never open an RBS connection.
void rb_identify_service(audit_token_t audit) {
    Slot *slot = service_slot(audit.val[5]);
    if (!slot || slot->record.audit.val[5]) return;
    slot->record.audit = audit;
    notify_watch(&board_watch, &slot->record);
}

void rb_started_app(pid_t pid, const char *bundle) {
    Slot *slot = app_slot_for_pid(pid);
    if (!slot) slot = new_slot(&apps, &app_capacity);
    if (!slot) return;
    unsubscribe(slot);
    clear_grants(slot, "target-exit");
    memset(slot, 0, sizeof *slot);
    slot->record = (RBRecord){.role = RB_APP, .pid = pid, .generation = ++generation};
    if (bundle) snprintf(slot->record.bundle, sizeof slot->record.bundle, "%s", bundle);
    transition(slot, RB_RUNNING, 0);
    reconcile(slot, rb_now());
}

void rb_started(int role, pid_t pid) {
    if (role == RB_APP) {
        rb_started_app(pid, NULL);
        return;
    }
    if (role == RB_DAEMON) {
        if (service_slot(pid)) return;
        Slot *slot = new_slot(&daemons, &daemon_capacity);
        if (!slot) return;
        slot->record = (RBRecord){.role = role, .pid = pid, .generation = ++generation};
        transition(slot, RB_RUNNING, 0);
        return;
    }
    unwatch_apps(&scene_watch);
    clear_grants(&host, "target-exit");
    unsubscribe(&host);
    host.record = (RBRecord){.role = role, .pid = pid, .generation = ++generation};
    transition(&host, RB_RUNNING, 0);
    for (size_t i = 0; i < app_capacity; ++i) reconcile(&apps[i], rb_now());
}

void rb_exited(pid_t pid, int status) {
    if (pid == provider) rb_set_provider(0);
    release_holder(pid);
    Slot *daemon = service_slot(pid);
    if (daemon && daemon != &host) {
        transition(daemon, RB_EXITED, status);
        *daemon = (Slot){0};
        return;
    }
    if (pid == host.record.pid) {
        unwatch_apps(&scene_watch);
        for (size_t i = 0; i < app_capacity; ++i) {
            apps[i].foreground = false;
            apps[i].visible = 0;
            reconcile(&apps[i], rb_now());
        }
        transition(&host, RB_EXITED, status);
        clear_grants(&host, "target-exit");
        unsubscribe(&host);
        host.record = (RBRecord){0};
        return;
    }
    Slot *slot = app_slot_for_pid(pid);
    if (!slot) return;
    bool wasForeground = slot->foreground;
    transition(slot, RB_EXITED, status);
    unsubscribe(slot);
    clear_grants(slot, "target-exit");
    memset(slot, 0, sizeof *slot);
    if (wasForeground) {
        Slot *next = front_app();
        if (next) { next->foreground = true; reconcile(next, rb_now()); }
    }
}

void rb_handle(mach_msg_header_t *header, pid_t caller, pid_t endpoint_pid) {
    RBMessage *request = (RBMessage *)header;
    int op = header->msgh_id;
    bool complex = (header->msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0;
    if (header->msgh_size != sizeof *request || !header->msgh_remote_port ||
        MACH_MSGH_BITS_REMOTE(header->msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE ||
        complex != (op == RB_ENDPOINT_QUERY || op == RB_SUBSCRIBE || op == RB_WATCH_APPS || op == RB_WATCH_DEVICE) ||
        (complex && (request->body.msgh_descriptor_count != 1 ||
                     request->events.type != MACH_MSG_PORT_DESCRIPTOR ||
                     request->events.disposition != MACH_MSG_TYPE_PORT_SEND ||
                     !MACH_PORT_VALID(request->events.name)))) {
        mach_msg_destroy(header);
        return;
    }
    RBRecord key = request->record;
    if (op == RB_ENDPOINT_QUERY) {
        key = (RBRecord){.role = RB_BY_PID, .pid = endpoint_pid};
        op = RB_QUERY;
    }
    Slot *slot = NULL;
    int error = 0;
    if (caller <= 0 || !is_known_pid(caller))
        error = EPERM;
    else if (op == RB_WATCH_APPS || op == RB_NEXT_APP || op == RB_NEXT_SERVICE) {
        if (op == RB_NEXT_SERVICE && caller != provider) error = EPERM;
    } else if (key.role == RB_BY_PID) {
        if (caller != provider || op != RB_QUERY) error = EPERM;
        else if (key.pid > 0) {
            slot = service_slot(key.pid);
            if (!slot) slot = app_slot_for_pid(key.pid);
        }
    } else if (key.role == RB_HOST)
        slot = host.record.pid ? &host : NULL;
    else if (key.role == RB_APP) {
        if (key.bundle[0]) {
            if (!memchr(key.bundle, 0, sizeof key.bundle))
                error = EINVAL;
            else for (size_t i = 0; i < app_capacity; ++i)
                if (apps[i].record.pid && !strcmp(apps[i].record.bundle, key.bundle) &&
                    (!key.pid || key.pid == apps[i].record.pid)) {
                    slot = &apps[i];
                    break;
                }
        } else if (key.pid)
            slot = app_slot_for_pid(key.pid);
        else
            slot = front_app();
    }
    if (op == RB_WATCH_APPS || op == RB_NEXT_APP || op == RB_NEXT_SERVICE) {
        RBRecord result = {0};
        ProcessWatch *watch = caller == provider ? &board_watch : &scene_watch;
        if (!error && op == RB_WATCH_APPS) {
            if (caller != provider && caller != host.record.pid)
                error = EPERM;
            else {
                unwatch_apps(watch);
                watch->port = request->events.name;
                if (watch == &scene_watch && has_grants(&host)) publish_idle();
                request->events.name = MACH_PORT_NULL;
            }
        } else if (!error) {
            Slot *next = NULL;
            bool services = op == RB_NEXT_SERVICE;
            size_t count = services ? daemon_capacity + 1 : app_capacity;
            for (size_t i = 0; i < count; ++i) {
                Slot *candidate = services ? (i == daemon_capacity ? &host : &daemons[i]) : &apps[i];
                RBRecord *record = &candidate->record;
                if (record->pid && record->state != RB_EXITED && record->generation > key.generation
                        && (!next || record->generation < next->record.generation))
                    next = candidate;
            }
            if (next) result = next->record;
            else error = ENOENT;
        }
        mach_port_t port = header->msgh_remote_port;
        header->msgh_remote_port = MACH_PORT_NULL;
        mach_msg_destroy(header);
        if (deliver(port, &result, error, false) != KERN_SUCCESS && !error && op == RB_WATCH_APPS)
            unwatch_apps(watch);
        return;
    }
    if (op == RB_WATCH_DEVICE) {
        if (!error && caller != provider) error = EPERM;
        if (!error) {
            unwatch_device();
            device_observer = request->events.name;
            request->events.name = MACH_PORT_NULL;
        }
        mach_port_t port = header->msgh_remote_port;
        header->msgh_remote_port = MACH_PORT_NULL;
        mach_msg_destroy(header);
        if (deliver(port, &device_state, error, false) != KERN_SUCCESS && !error)
            unwatch_device();
        return;
    }
    if (op == RB_DEVICE || op == RB_SHUTDOWN) {
        error = caller > 0 && caller == host.record.pid ? runtime_control(op, key.state) : EPERM;
        if (!error && op == RB_DEVICE && device_state.state != key.state) {
            device_state.state = key.state;
            if (!key.state) {
                for (size_t i = 0; i < app_capacity; ++i) {
                    if (!holds(&apps[i], RB_ACCESSORY)) continue;
                    withdraw(&apps[i], RB_ACCESSORY);
                    reconcile(&apps[i], rb_now());
                }
            }
            if (device_observer && deliver(device_observer, &device_state, 0, true) != KERN_SUCCESS)
                unwatch_device();
        }
        mach_port_t port = header->msgh_remote_port;
        header->msgh_remote_port = MACH_PORT_NULL;
        mach_msg_destroy(header);
        deliver(port, &key, error, false);
        return;
    }
    if (op == RB_CAN_LAUNCH) {
        if (caller <= 0 || (caller != provider && caller != host.record.pid))
            error = EPERM;
        else if (!key.bundle[0] || !memchr(key.bundle, 0, sizeof key.bundle))
            error = EINVAL;
        else
            error = runtime_can_launch(key.bundle);
        mach_port_t port = header->msgh_remote_port;
        header->msgh_remote_port = MACH_PORT_NULL;
        mach_msg_destroy(header);
        deliver(port, &key, error, false);
        return;
    }
    if (!error && (op < RB_QUERY || (op > RB_RELEASE && op != RB_TERMINATE &&
            op != RB_VISIBLE && op != RB_HIDDEN && !rb_grant_operation(op) && op != RB_PREFETCH)))
        error = EINVAL;
    if (!error && !slot)
        error = ESRCH;
    if (!error && op != RB_QUERY &&
        (key.generation != slot->record.generation || key.pid != slot->record.pid))
        error = ESTALE;
    if (!error && op == RB_TERMINATE) {
        if (caller != host.record.pid || key.role != RB_APP)
            error = EPERM;
        else
            error = runtime_terminate(slot->record.pid);
    } else if (!error && (op == RB_SUBSCRIBE || op == RB_CANCEL)) {
        if (caller == slot->record.pid)
            error = EPERM;
        else {
            unsubscribe(slot);
            if (op == RB_SUBSCRIBE) {
                slot->observer = request->events.name;
                request->events.name = MACH_PORT_NULL;
            }
        }
    } else if (!error && op == RB_PREFETCH) {
        if (caller != provider || key.role != RB_APP || key.state != key.pid) error = EPERM;
        else if (slot->record.state == RB_TERMINATING) error = EBUSY;
        else if (!slot->prefetched) {
            error = runtime_prefetch(key.pid);
            slot->prefetched = !error;
            fprintf(stderr, "RuntimeBoard prefetch pid=%d generation=%u error=%d\n", key.pid, key.generation, error);
        }
    } else if (!error && rb_grant_operation(op)) {
        if (caller != provider) error = EPERM;
        else if (key.role == RB_HOST && (op == RB_IDLE_GRANT || op == RB_REVOKE) && key.state == key.pid)
            error = update_grant(slot, key, op, rb_now());
        else if (key.role != RB_APP || op == RB_IDLE_GRANT) error = EPERM;
        else if (slot->record.state == RB_TERMINATING && op != RB_REVOKE) error = EBUSY;
        else {
            if (op == RB_LOCATION)
                error = key.state == provider ? runtime_background_location(slot->record.pid) : EPERM;
            if (op == RB_AUDIO_GRANT || op == RB_INTERAPP_AUDIO || op == RB_RECORDING)
                error = runtime_background_audio(key.pid);
            if (op == RB_ACCESSORY)
                error = device_state.state ? runtime_background_mode(key.pid, "external-accessory") : ENOTCONN;
            if (op == RB_BLUETOOTH && runtime_background_mode(key.pid, "bluetooth-central"))
                error = runtime_background_mode(key.pid, "bluetooth-peripheral");
            if (op == RB_VOIP) error = runtime_background_mode(key.pid, "voip");
            if (op == RB_WORKOUT) error = runtime_background_mode(key.pid, "workout-processing");
            if (op == RB_LOCATION_PROCESSING && !holds(slot, RB_LOCATION)) error = EPERM;
            if (op == RB_REVOKE && holds(slot, RB_LOCATION) && key.state == provider) {
                for (Grant *g = slot->grants; g; g = g->next)
                    if (g->operation == RB_LOCATION && g->first == key.wait_status && g->deadline) {
                        withdraw(slot, RB_LOCATION_PROCESSING);
                        break;
                    }
            }
            if (!error) error = update_grant(slot, key, op, rb_now());
        }
    } else if (!error && (op == RB_VISIBLE || op == RB_HIDDEN)) {
        if (caller != host.record.pid || key.role != RB_APP) error = EPERM;
        else if (slot->record.state == RB_TERMINATING) error = EBUSY;
        else {
            if (op == RB_VISIBLE) { slot->visibility_managed = true; ++slot->visible; }
            else if (slot->visible) --slot->visible;
            error = reconcile(slot, rb_now());
        }
    } else if (!error && (op == RB_ACQUIRE || op == RB_RELEASE)) {
        if (caller != host.record.pid || key.role != RB_APP)
            error = EPERM;
        else if (key.pid != slot->record.pid || key.generation != slot->record.generation)
            error = ESTALE;
        else if (slot->record.state == RB_TERMINATING) error = EBUSY;
        else if (op == RB_ACQUIRE) {
            uint64_t now = rb_now();
            for (size_t i = 0; i < app_capacity; ++i) {
                if (&apps[i] == slot || !apps[i].foreground) continue;
                apps[i].foreground = false;
                reconcile(&apps[i], now);
            }
            slot->visibility_managed = true;
            slot->foreground = true;
            error = reconcile(slot, now);
        } else {
            slot->foreground = false;
            error = reconcile(slot, rb_now());
        }
    }
    mach_port_t port = header->msgh_remote_port;
    header->msgh_remote_port = MACH_PORT_NULL;
    mach_msg_destroy(header);
    RBRecord response = slot ? slot->record : (RBRecord){0};
    if (rb_grant_operation(op)) {
        response.wait_status = key.wait_status;
        response.state = key.state;
    }
    if (deliver(port, &response, error, false) != KERN_SUCCESS && !error && op == RB_SUBSCRIBE)
        unsubscribe(slot);
}
