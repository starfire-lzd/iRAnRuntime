// SPDX-License-Identifier: GPL-3.0-or-later
#include <mach/mach.h>
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "../../guest/runtime-manager/running-board.h"

static uint64_t now_ms = 100000;
static RBMessage response;
static RBRecord observed;
static int test_clock(clockid_t clock, struct timespec *value) {
    (void)clock;
    value->tv_sec = (time_t)(now_ms / 1000);
    value->tv_nsec = (long)(now_ms % 1000) * 1000000;
    return 0;
}
static mach_msg_return_t test_msg(mach_msg_header_t *header, mach_msg_option_t option,
        mach_msg_size_t send, mach_msg_size_t receive, mach_port_name_t port,
        mach_msg_timeout_t timeout, mach_port_name_t notify) {
    (void)option; (void)send; (void)receive; (void)port; (void)timeout; (void)notify;
    RBMessage *message = (RBMessage *)header;
    if (header->msgh_id == RB_CHANGE) observed = message->record;
    else response = *message;
    return KERN_SUCCESS;
}
static kern_return_t test_deallocate(ipc_space_t task, mach_port_name_t port) {
    (void)task; (void)port; return KERN_SUCCESS;
}
static void test_destroy(mach_msg_header_t *header) { (void)header; }
#define mach_msg test_msg
#define mach_port_deallocate test_deallocate
#define mach_msg_destroy test_destroy
#define clock_gettime test_clock
#include "../../guest/runtime-manager/running-board.c"
#include "board-resource-fixture.h"
#undef clock_gettime
#undef mach_msg_destroy
#undef mach_port_deallocate
#undef mach_msg

// The host checks board policy with real child stops; kernel safety points are device-tested separately.
int pid_suspend(pid_t pid) { return kill(pid, SIGSTOP); }
static int resume_error;
int pid_resume(pid_t pid) {
    if (resume_error) { errno = resume_error; return -1; }
    return kill(pid, SIGCONT);
}
int runtime_control(int op, int state) { (void)op; (void)state; return 0; }
int runtime_can_launch(const char *bundle) { return *bundle ? 0 : ENOENT; }
static int location_error, audio_error;
int runtime_background_location(pid_t pid) { (void)pid; return location_error; }
int runtime_background_audio(pid_t pid) { (void)pid; return audio_error; }
int runtime_terminate(pid_t pid) { return rb_request_termination(pid); }

static _Atomic unsigned *beats;
static pid_t child(int index, bool ignore_term) {
    int ready[2];
    assert(!pipe(ready));
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) {
        close(ready[0]);
        if (ignore_term) signal(SIGTERM, SIG_IGN);
        char byte = 'r';
        assert(write(ready[1], &byte, 1) == 1);
        close(ready[1]);
        for (;;) {
            if (index == 0 && atomic_load(&beats[3])) _exit(0);
            atomic_fetch_add(&beats[index], 1);
            usleep(1000);
        }
    }
    close(ready[1]);
    char byte;
    assert(read(ready[0], &byte, 1) == 1);
    close(ready[0]);
    return pid;
}
static int call(int op, RBRecord *record, pid_t caller) {
    RBMessage request = {.header = {.msgh_id = op, .msgh_size = sizeof request,
        .msgh_remote_port = 90, .msgh_bits = MACH_MSG_TYPE_PORT_SEND_ONCE}, .record = *record};
    if (op == RB_SUBSCRIBE || op == RB_WATCH_APPS || op == RB_WATCH_DEVICE) {
        request.header.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        request.body.msgh_descriptor_count = 1;
        request.events.name = 91;
        request.events.type = MACH_MSG_PORT_DESCRIPTOR;
        request.events.disposition = MACH_MSG_TYPE_PORT_SEND;
    }
    rb_handle(&request.header, caller, 0);
    if (!response.error) *record = response.record;
    return response.error;
}
static int assertion(int op, RBRecord *target, pid_t holder, int token, pid_t caller) {
    RBRecord request = *target;
    request.state = holder;
    request.wait_status = token;
    int error = call(op, &request, caller);
    if (!error) assert(request.state == holder && request.wait_status == token);
    return error;
}
static RBRecord query(const char *bundle) {
    RBRecord record = {.role = RB_APP};
    snprintf(record.bundle, sizeof record.bundle, "%s", bundle);
    assert(!call(RB_QUERY, &record, 2));
    return record;
}
static void stopped(pid_t pid, int index) {
    int status;
    assert(waitpid(pid, &status, WUNTRACED) == pid && WIFSTOPPED(status));
    unsigned before = atomic_load(&beats[index]);
    usleep(20000);
    assert(atomic_load(&beats[index]) == before);
}
static void resumed(pid_t pid, int index) {
    int status;
    assert(waitpid(pid, &status, WCONTINUED) == pid && WIFCONTINUED(status));
    unsigned before = atomic_load(&beats[index]);
    for (int i = 0; i < 100 && atomic_load(&beats[index]) == before; ++i) usleep(1000);
    assert(atomic_load(&beats[index]) > before);
}
int main(void) {
    beats = mmap(NULL, 4 * sizeof *beats, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
    assert(beats != MAP_FAILED);
    pid_t first = child(0, false), second = child(1, true);
    rb_set_provider(getpid());
    rb_started(RB_HOST, 2);
    RBRecord device = {0};
    assert(call(RB_WATCH_DEVICE, &device, 2) == EPERM);
    assert(!call(RB_WATCH_DEVICE, &device, getpid()) && !device.state);
    device.state = 1;
    assert(!call(RB_DEVICE, &device, 2) && observed.state == 1);
    rb_exited(getpid(), 0);
    assert(!device_observer);
    rb_set_provider(getpid());
    device.state = 0;
    assert(!call(RB_WATCH_DEVICE, &device, getpid()) && device.state == 1);
    device.state = 0;
    assert(!call(RB_DEVICE, &device, 2) && observed.state == 0);
    rb_started_app(first, "app.one");
    rb_started_app(second, "app.two");
    now_ms += 5000; rb_tick();
    assert(query("app.one").state == RB_RUNNING && query("app.two").state == RB_RUNNING);
    RBRecord one = query("app.one"), two = query("app.two");
    RBRecord shell = host.record;
    assert(!assertion(RB_IDLE_GRANT, &shell, 2, 500, getpid()));
    assert(!assertion(RB_IDLE_GRANT, &shell, 2, 501, getpid()));
    assert(!assertion(RB_REVOKE, &shell, 2, 500, getpid()) && has_grants(&host));
    assert(!assertion(RB_REVOKE, &shell, 2, 501, getpid()) && !has_grants(&host));
    RBRecord prefetch = two;
    prefetch.state = second;
    prefetch_error = EIO;
    assert(call(RB_PREFETCH, &prefetch, getpid()) == EIO && prefetches == 1);
    prefetch_error = 0;
    assert(!call(RB_PREFETCH, &prefetch, getpid()) && prefetches == 2);
    prefetch.state = second;
    assert(!call(RB_PREFETCH, &prefetch, getpid()) && prefetches == 2);
    assert(!call(RB_ACQUIRE, &two, 2));
    assert(app_slot_for_pid(second)->policy.memory_priority == 90);
    assert(!call(RB_ACQUIRE, &one, 2));
    now_ms += 999; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    now_ms += 2; rb_tick();
    assert(query("app.two").state == RB_SUSPENDED);
    stopped(second, 1);
    assert(!(app_slot_for_pid(second)->policy.flags & RUNTIME_RESOURCE_GPU_ALLOWED));
    assert(app_slot_for_pid(second)->policy.memory_priority == 10);
    assert(!call(RB_VISIBLE, &two, 2));
    resumed(second, 1);
    assert(query("app.two").visible);
    assert(!call(RB_VISIBLE, &two, 2));
    assert(!call(RB_HIDDEN, &two, 2));
    now_ms += 2000; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    assert(query("app.two").visible);
    assert(!assertion(RB_LOCATION, &two, getpid(), 39, getpid()));
    assert(!call(RB_HIDDEN, &two, 2));
    assert(!query("app.two").visible);
    now_ms += 2000; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    assert(!assertion(RB_REVOKE, &two, getpid(), 39, getpid()));
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(query("app.two").state == RB_SUSPENDED);

    RBRecord limited = two;
    limited.demand = (RBDemand){.cpu_max_percent = 20, .memory_priority = 70,
        .duration_ms = 6000, .warning_ms = 2000, .effects = RB_EFFECT_PROTECT};
    assert(!assertion(RB_RESOURCE, &limited, second, 290, getpid()));
    Slot *limited_slot = app_slot_for_pid(second);
    assert(query("app.two").state == RB_SUSPENDED);
    assert(limited_slot->policy.cpu_max_percent == 20 && limited_slot->policy.memory_priority == 70);
    assert(limited_slot->policy.protect_until_ns == (now_ms + 6000) * 1000000);
    limited.demand.cpu_max_percent = 10;
    assert(assertion(RB_RESOURCE, &limited, second, 290, getpid()) == EINVAL);
    assert(!assertion(RB_RESOURCE, &limited, second, 291, getpid()));
    assert(limited_slot->policy.cpu_max_percent == 10);
    assert(!assertion(RB_REVOKE, &two, second, 291, getpid()));
    assert(limited_slot->policy.cpu_max_percent == 20);
    now_ms += 6001; rb_tick();
    assert(!limited_slot->policy.cpu_max_percent && !limited_slot->policy.protect_until_ns);
    assert(limited_slot->policy.memory_priority == 10);
    assert(assertion(RB_ACCESSORY, &two, second, 300, getpid()) == ENOTCONN);
    assert(assertion(RB_LOCATION_PROCESSING, &two, second, 301, getpid()) == EPERM);
    assert(!assertion(RB_LOCATION, &two, getpid(), 302, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_LOCATION_PROCESSING, &two, second, 303, getpid()));
    device.state = 1;
    assert(!call(RB_DEVICE, &device, 2));
    assert(!assertion(RB_ACCESSORY, &two, second, 304, getpid()));
    assert(holds(limited_slot, RB_ACCESSORY));
    device.state = 0;
    assert(!call(RB_DEVICE, &device, 2));
    assert(!holds(limited_slot, RB_ACCESSORY) && holds(limited_slot, RB_LOCATION));
    assert(!assertion(RB_REVOKE, &two, second, 304, getpid()));
    assert(!assertion(RB_REVOKE, &two, getpid(), 302, getpid()));
    assert(!has_grants(app_slot_for_pid(second)));
    for (int op = RB_BLUETOOTH; op <= RB_WORKOUT; ++op) {
        assert(!assertion(op, &two, second, 400 + op, getpid()));
        assert(holds(app_slot_for_pid(second), op));
        assert(!assertion(RB_REVOKE, &two, second, 400 + op, getpid()));
    }
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(call(5227, &two, second) == EINVAL);
    assert(call(5228, &two, second) == EINVAL);
    assert(assertion(RB_GRANT, &two, 0, 40, getpid()) == EINVAL);
    two.wait_status = 0;
    assert(assertion(RB_GRANT, &two, second, two.wait_status, getpid()) == EINVAL);
    two.wait_status = 41;
    assert(assertion(RB_GRANT, &two, second, two.wait_status, 2) == EPERM);
    assert(assertion(RB_GRANT, &two, second, two.wait_status, first) == EPERM);
    assert(assertion(RB_GRANT, &two, second, two.wait_status, second) == EPERM);
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()));
    resumed(second, 1);
    now_ms += 10000;
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()));
    now_ms += 19999; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    now_ms += 2; rb_tick();
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()) && query("app.two").state == RB_SUSPENDED);
    assert(!assertion(RB_REVOKE, &two, second, two.wait_status, getpid()));
    two.wait_status = 42;
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_REVOKE, &two, second, two.wait_status, getpid()));
    now_ms += 600;
    assert(!assertion(RB_REVOKE, &two, second, two.wait_status, getpid()));
    now_ms += 401; rb_tick();
    stopped(second, 1);
    two.wait_status = 43;
    assert(!assertion(RB_REVOKE, &two, second, two.wait_status, getpid()));
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()) && query("app.two").state == RB_SUSPENDED);

    resume_error = EAGAIN;
    assert(assertion(RB_GRANT, &two, second, 99, getpid()) == EAGAIN);
    assert(assertion(RB_LOCATION, &two, getpid(), 98, getpid()) == EAGAIN);
    resume_error = 0;
    rb_tick();
    assert(!has_grants(app_slot_for_pid(second)) && query("app.two").state == RB_SUSPENDED);
    audio_error = EPERM;
    assert(assertion(RB_AUDIO_GRANT, &two, 2, 100, getpid()) == EPERM);
    assert(query("app.two").state == RB_SUSPENDED);
    audio_error = 0;
    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 100, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 100, getpid()));
    assert(assertion(RB_GRANT, &two, 2, 100, getpid()) == EINVAL);
    assert(assertion(RB_AUDIO_GRANT, &two, first, 100, getpid()) == EINVAL);
    assert(assertion(RB_REVOKE, &two, first, 100, getpid()) == EINVAL);
    assert(!assertion(RB_GRANT, &two, second, 101, getpid()));
    assert(!assertion(RB_LOCATION, &two, getpid(), 200, getpid()));
    assert(assertion(RB_AUDIO_GRANT, &two, getpid(), 200, getpid()) == EINVAL);
    RBRecord watch = {0};
    assert(!call(RB_WATCH_APPS, &watch, getpid()));
    now_ms += 25000; rb_tick();
    assert(observed.state == RB_TASK_EXPIRING && observed.wait_status == 101 &&
           observed.pid == second && observed.generation == two.generation);
    observed = (RBRecord){0};
    rb_tick();
    assert(!observed.state);
    Grant *task = app_slot_for_pid(second)->grants;
    while (task && task->first != 101) task = task->next;
    assert(task && task->warned && task->deadline == now_ms + 5000);
    assert(!assertion(RB_GRANT, &two, second, 101, getpid()));
    now_ms += 5000; rb_tick();
    assert(observed.state == RB_TASK_EXPIRED && observed.wait_status == 101);
    assert(!task->deadline && query("app.two").state == RB_RUNNING);
    assert(!assertion(RB_REVOKE, &two, getpid(), 200, getpid()));
    now_ms += 90000; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    assert(!assertion(RB_REVOKE, &two, 2, 100, getpid()));
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 100, getpid()));
    assert(query("app.two").state == RB_SUSPENDED);

    assert(!assertion(RB_GRANT, &two, first, 102, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_GRANT, &two, second, 103, getpid()));
    assert(!assertion(RB_REVOKE, &two, first, 102, getpid()));
    now_ms += 1001; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    assert(!assertion(RB_REVOKE, &two, second, 103, getpid()));
    now_ms += 1001; rb_tick();
    stopped(second, 1);

    pid_t holder = child(2, false);
    rb_started_app(holder, "holder.app");
    assert(!assertion(RB_AUDIO_GRANT, &two, holder, 104, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_GRANT, &two, holder, 105, getpid()));
    assert(!kill(holder, SIGTERM));
    int holder_status;
    assert(waitpid(holder, &holder_status, 0) == holder);
    rb_exited(holder, holder_status);
    now_ms += 1001; rb_tick();
    stopped(second, 1);

    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 106, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_GRANT, &two, 2, 107, getpid()));
    assert(!assertion(RB_LOCATION, &two, getpid(), 201, getpid()));
    rb_exited(getpid(), 0);
    assert(!app_slot_for_pid(second)->grants);
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    rb_set_provider(getpid() + 1);
    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 106, getpid() + 1));
    resumed(second, 1);
    rb_set_provider(getpid());
    assert(!app_slot_for_pid(second)->grants);
    assert(assertion(RB_GRANT, &two, 2, 108, getpid() + 1) == EPERM);
    now_ms += 1001; rb_tick();
    stopped(second, 1);

    assert(!assertion(RB_AUDIO_GRANT, &two, 2, 109, getpid()));
    resumed(second, 1);
    rb_exited(2, 0);
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    rb_started(RB_HOST, 2);
    assert(query("app.one").state == RB_SUSPENDED);
    assert(!call(RB_ACQUIRE, &one, 2));
    resumed(first, 0);

    two.wait_status = 1;
    assert(call(RB_LOCATION, &two, second) == EPERM);
    assert(call(RB_LOCATION, &two, 2) == EPERM);
    RBRecord stale_location = two;
    stale_location.generation--;
    assert(call(RB_LOCATION, &stale_location, getpid()) == ESTALE);
    assert(assertion(RB_LOCATION, &two, getpid(), 0, getpid()) == EINVAL);
    assert(assertion(RB_LOCATION, &two, second, 201, getpid()) == EPERM);
    two.wait_status = 1;
    location_error = EPERM;
    assert(assertion(RB_LOCATION, &two, getpid(), 201, getpid()) == EPERM && query("app.two").state == RB_SUSPENDED);
    location_error = 0;
    assert(!assertion(RB_LOCATION, &two, getpid(), 201, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_LOCATION, &two, getpid(), 201, getpid()));
    now_ms += 120000; rb_tick();
    assert(query("app.two").state == RB_RUNNING && has_grants(app_slot_for_pid(second)));
    two.wait_status = 45;
    assert(!assertion(RB_GRANT, &two, second, two.wait_status, getpid()));
    assert(!assertion(RB_REVOKE, &two, getpid(), 201, getpid()));
    now_ms += 29000; rb_tick();
    assert(query("app.two").state == RB_RUNNING);
    now_ms += 1001; rb_tick();
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(!assertion(RB_LOCATION, &two, getpid(), 202, getpid()));
    resumed(second, 1);
    rb_exited(getpid(), 0);
    assert(!has_grants(app_slot_for_pid(second)));
    assert(assertion(RB_LOCATION, &two, getpid(), 201, getpid()) == EPERM);
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    rb_set_provider(getpid() + 1);
    two.wait_status = 1;
    assert(!assertion(RB_LOCATION, &two, getpid() + 1, 201, getpid() + 1));
    resumed(second, 1);
    rb_set_provider(getpid());
    assert(!has_grants(app_slot_for_pid(second)));
    now_ms += 1001; rb_tick();
    stopped(second, 1);
    assert(!assertion(RB_LOCATION, &two, getpid(), 201, getpid()));
    resumed(second, 1);
    assert(!assertion(RB_REVOKE, &two, getpid(), 201, getpid()));
    now_ms += 1001; rb_tick();
    stopped(second, 1);

    assert(!call(RB_SUBSCRIBE, &two, 2));
    RBRecord previous = two;
    assert(!call(RB_TERMINATE, &two, 2) && two.state == RB_TERMINATING);
    resumed(second, 1);
    two.wait_status = 44;
    assert(assertion(RB_GRANT, &two, second, two.wait_status, getpid()) == EBUSY);
    uint64_t terminate_deadline = app_slot_for_pid(second)->terminate_deadline;
    assert(!assertion(RB_REVOKE, &two, second, two.wait_status, getpid()));
    assert(app_slot_for_pid(second)->terminate_deadline == terminate_deadline);
    assert(query("app.two").state == RB_TERMINATING);
    assert(call(RB_ACQUIRE, &two, 2) == EBUSY);
    now_ms += 2999; rb_tick();
    assert(!kill(second, 0));
    now_ms += 2; rb_tick();
    int status;
    assert(waitpid(second, &status, 0) == second && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    assert(query("app.two").state == RB_TERMINATING);
    rb_exited(second, status);
    assert(observed.state == RB_EXITED && observed.pid == second && observed.wait_status == status);
    RBRecord missing = {.role = RB_APP, .bundle = "app.two"};
    assert(call(RB_QUERY, &missing, 2) == ESRCH);
    pid_t replacement = child(2, true);
    rb_started_app(replacement, "app.two");
    two = query("app.two");
    assert(two.generation > previous.generation && two.pid == replacement);
    assert(!app_slot_for_pid(replacement)->grants);
    RBRecord stale = two;
    stale.generation = previous.generation;
    stale.state = replacement;
    assert(call(RB_PREFETCH, &stale, getpid()) == ESTALE && prefetches == 2);
    prefetch = two;
    prefetch.state = replacement;
    assert(!call(RB_PREFETCH, &prefetch, getpid()) && prefetches == 3);
    stale.wait_status = 41;
    assert(assertion(RB_GRANT, &stale, replacement, stale.wait_status, getpid()) == ESTALE);
    two.wait_status = 41;
    assert(!assertion(RB_GRANT, &two, replacement, two.wait_status, getpid()));
    RBRecord watcher = {.role = RB_HOST};
    assert(!call(RB_WATCH_APPS, &watcher, 2));
    assert(!call(RB_TERMINATE, &one, 2));
    assert(one.state == RB_TERMINATING);
    assert(observed.pid == first && observed.state == RB_TERMINATING);
    assert(waitpid(first, &status, WNOHANG) == 0);
    assert(!call(RB_TERMINATE, &one, 2));
    // The scene client completes termination independently of PID 1.
    atomic_store(&beats[3], 1);
    assert(waitpid(first, &status, 0) == first && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    rb_exited(first, status);
    kill(replacement, SIGKILL);
    assert(waitpid(replacement, &status, 0) == replacement);
    rb_exited(replacement, status);
    unwatch_apps(&scene_watch);
    free(apps);
    munmap(beats, 4 * sizeof *beats);
    puts("PASS runtime board suspend resume tasks termination and replacement");
    return 0;
}
