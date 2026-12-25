# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ManagerProbeStartTest(unittest.TestCase):
    def test_catalog_completion_controls_probe_and_keeps_bootstrap_responsive(self):
        source = (ROOT / 'guest/runtime-manager/main.c').read_text()
        start = source.index('static int run_manager(')
        end = source.index('\nstatic int initialize_user(', start)
        harness = r'''
#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
typedef unsigned mach_port_t;
typedef unsigned mach_msg_size_t;
typedef int kern_return_t;
typedef struct { unsigned msgh_size; } Header;
typedef struct { Header header; } NativeMessage;
typedef struct { int unused; } mach_msg_max_trailer_t;
typedef struct { int id, uid, gid; } Persona;
typedef struct { int role; } RBRecord;
typedef struct { bool autostart, supervised; const char *program, *label; } FirmwareJob;
typedef struct { int pid, provider; FirmwareJob job; } Service;
typedef struct { int pid; const char *bundle; } Application;
enum { MACH_PORT_NULL=0, MACH_MSG_TYPE_MAKE_SEND=1, RB_HOST, RB_APP,
    MACH_RCV_MSG=16, MACH_RCV_TIMEOUT=32, MACH_RCV_LARGE=64,
    MACH_RCV_TRAILER_AUDIT=128, MACH_RCV_TIMED_OUT=256, MACH_RCV_TOO_LARGE=512,
    KERN_SUCCESS=0 };
#define MACH_RCV_TRAILER_ELEMENTS(value) (value)
static bool stopping;
static mach_port_t g_manager_port;
static const Persona *app_persona;
static Application desktop, application = {.bundle="dev.test"};
static Application *applications = &application;
static size_t application_count = 1;
static struct { int pid; time_t deadline; } catalog_sync;
static int scenario, receives, handled, launches, finished, waits, resets, stopped_services;
extern char **environ;
static mach_port_t new_port(void) { return 1; }
static mach_port_t mach_task_self(void) { return 1; }
static int mach_port_insert_right(int a, int b, int c, int d) { return 0; }
static const FirmwareJob *service_job(Service *service) { return &service->job; }
static int start_catalog_sync(const RBRecord *record, int reply) {
    if (scenario == 3) return ENOENT;
    catalog_sync.pid = 77; catalog_sync.deadline = time(NULL) + 10; return 0;
}
static int activate_service(Service *service, Service *all, size_t count, int port) {
    service->pid = 88; return 0;
}
static int spawn_managed(pid_t *pid, char **args, char **env, int port, const Persona *persona) {
    assert(0); return EIO;
}
static void rb_started(int role, int pid) { }
static int launch_registered(const char *bundle, const char *library) {
    assert(!catalog_sync.pid && finished == 1 && handled >= 1);
    ++launches;
    if (scenario == 2) return ENOEXEC;
    application.pid = 99; return 0;
}
static Application *find_application(const char *bundle) { return &application; }
static int wait_child(int pid, int *status, int flags) {
    assert(flags == WNOHANG);
    if (pid == 77) {
        ++waits;
        if (!handled) return 0;
        *status = scenario == 1 ? 1 << 8 : 0; return pid;
    }
    assert(pid == 99); *status = 7 << 8; return pid;
}
static void finish_catalog_sync(int error) {
    assert(catalog_sync.pid == 77); ++finished; catalog_sync.pid = 0;
}
static void reap_extensions(int pid) { }
static void runtime_terminate(int pid) { }
static void rb_exited(int pid, int status) { }
static void bootstrap_reset(Service *service) { ++resets; }
static void rb_tick(void) { }
static void reap_services(Service *services, size_t count) {
    if (stopping && services[0].pid) {
        services[0].pid = 0; ++stopped_services;
    }
}
static void bootstrap_retry(Service *services, size_t count, int manager,
        int (*activate)(Service *, Service *, size_t, int)) { }
static int mach_msg(Header *header, int flags, int send, unsigned capacity,
        int manager, int timeout, int notify) {
    assert(++receives < 12);
    return handled || stopping ? MACH_RCV_TIMED_OUT : KERN_SUCCESS;
}
static void handle_native(NativeMessage *message, unsigned capacity,
        Service *services, size_t count, int manager) {
    assert(catalog_sync.pid == 77 && !launches); ++handled;
}
static int stop_child(int pid) { return 0; }
'''
        runner = r'''
int main(int argc, char **argv) {
    scenario = atoi(argv[1]);
    Service service = {.provider=1, .job={.autostart=true, .supervised=true,
        .program="/service", .label="service"}};
    int result = run_manager(&service, 1, NULL, "dev.test", NULL);
    assert(result == (scenario == 0 ? 7 : 126));
    assert(resets == 1 && !application.pid && !g_manager_port);
    if (scenario == 3) {
        assert(!launches && !finished && !handled && !stopped_services);
    } else {
        assert(handled == 1 && finished == 1 && waits >= 2 && stopped_services == 1);
        assert(launches == (scenario == 1 ? 0 : 1));
    }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            code, binary = work / 'probe.c', work / 'probe'
            code.write_text(harness + source[start:end] + runner)
            subprocess.run(['cc', '-std=gnu11', str(code), '-o', str(binary)], check=True)
            for scenario in range(4):
                with self.subTest(scenario=scenario):
                    subprocess.run([str(binary), str(scenario)], check=True, timeout=5)


if __name__ == '__main__':
    unittest.main()
