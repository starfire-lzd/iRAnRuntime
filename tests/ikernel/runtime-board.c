// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../guest/runtime-manager/running-board.h"
#include <dlfcn.h>
#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <string.h>

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "runtime-board:%d pid=%d failed %s\n", __LINE__, getpid(), #condition); return 1; \
} } while (0)

typedef kern_return_t (*Bootstrap)(mach_port_t, const char *, mach_port_t *);
static int provider(void) {
    Bootstrap checkin = (Bootstrap)dlsym(RTLD_DEFAULT, "bootstrap_check_in");
    mach_port_t port;
    CHECK(checkin && !checkin(bootstrap_port, RB_SCENE_SERVICE, &port));
    RBRecord self = {.role = RB_HOST}, app = {.role = RB_APP};
    CHECK(!rb_call(RB_QUERY, &self, 0) && self.pid == getpid());
    CHECK(!rb_call(RB_QUERY, &app, 0) && app.state == RB_RUNNING);
    CHECK(!rb_call(RB_ACQUIRE, &app, 0) && app.state == RB_FOREGROUND);
    RBEnvelope envelope = {0};
    CHECK(!mach_msg(&envelope.message.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                    sizeof envelope, port, 5000, MACH_PORT_NULL));
    CHECK(!rb_call(RB_RELEASE, &app, 0) && app.state == RB_RUNNING);
    CHECK(!rb_call(RB_ACQUIRE, &app, 0) && app.state == RB_FOREGROUND);
    if (envelope.message.header.msgh_id == 1)
        kill(getpid(), SIGKILL);
    return 42;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], RB_SCENE_SERVICE))
        return provider();
    Bootstrap lookup = (Bootstrap)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    RBRecord app = {.role = RB_APP}, host = {.role = RB_HOST}, old = {0};
    CHECK(!rb_call(RB_QUERY, &app, 0) && app.pid == getpid());
    CHECK(rb_call(RB_ACQUIRE, &app, 0) == EPERM);
    CHECK(rb_call(RB_QUERY, &host, 0) == ESRCH);
    mach_port_t events;
    CHECK(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &events));
    for (int attempt = 0; attempt < 3; ++attempt) {
        mach_port_t port;
        CHECK(lookup && !lookup(bootstrap_port, RB_SCENE_SERVICE, &port));
        CHECK(!rb_call(RB_QUERY, &host, 0) && host.pid != old.pid && host.generation > old.generation);
        if (attempt)
            CHECK(rb_call(RB_SUBSCRIBE, &old, events) == ESTALE);
        CHECK(!rb_call(RB_SUBSCRIBE, &host, events));
        if (attempt == 2)
            CHECK(!rb_call(RB_CANCEL, &host, 0));
        for (int n = 0; n < 100; ++n) {
            CHECK(!rb_call(RB_QUERY, &app, 0));
            if (app.state == RB_FOREGROUND)
                break;
            usleep(10000);
        }
        CHECK(app.state == RB_FOREGROUND);
        mach_msg_header_t signal = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0),
            .msgh_size = sizeof signal, .msgh_remote_port = port, .msgh_id = attempt,
        };
        CHECK(!mach_msg(&signal, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof signal, 0, 0, 2000, 0));
        mach_port_deallocate(mach_task_self(), port);
        RBRecord event = {0};
        if (attempt == 2) {
            CHECK(rb_receive(events, RB_CHANGE, &event, 500) == ETIMEDOUT);
        } else {
            CHECK(!rb_receive(events, RB_CHANGE, &event, 3000));
            CHECK(event.state == RB_EXITED && event.pid == host.pid && event.generation == host.generation);
            if (attempt == 0)
                CHECK(WIFEXITED(event.wait_status) && WEXITSTATUS(event.wait_status) == 42);
            else
                CHECK(WIFSIGNALED(event.wait_status) && WTERMSIG(event.wait_status) == SIGKILL);
        }
        CHECK(!rb_call(RB_QUERY, &app, 0) && app.state == RB_RUNNING);
        dprintf(1, "RuntimeBoard test host=%d generation=%u wait=%d cancelled=%d\n",
                host.pid, host.generation, event.wait_status, attempt == 2);
        old = host;
        CHECK(rb_call(RB_QUERY, &host, 0) == ESRCH);
    }
    dprintf(1, "PASS runtime board lifecycle\n");
    return 0;
}
