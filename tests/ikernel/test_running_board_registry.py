# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import platform
import plistlib
import runpy
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class GrantReportTest(unittest.TestCase):
    def test_independent_releases_and_reused_pid(self):
        report = runpy.run_path(str(ROOT / 'scripts/runtime-board-grants.py'))['active_grants']
        def event(action, generation, token):
            return (f'RuntimeBoard cpu={action} pid=12 generation={generation} token={token} '
                    'reason=task holder=12 start_ms=123 deadline_ms=30123')
        limit = event('acquire', 2, 3).replace('reason=task', 'reason=resource')
        active = report([limit, event('acquire', 2, 1), event('acquire', 2, 2),
                         event('expired', 2, 1), event('acquire', 3, 1),
                         event('target-exit', 2, 2), event('revoke', 2, 1), event('expiring', 3, 1)])
        self.assertEqual(list(active), [(12, 3, 1)])
        self.assertTrue(active[12, 3, 1]['expiring'])


@unittest.skipUnless(platform.system() == 'Darwin', '需要 macOS Mach 头文件')
class RunningBoardRegistryTest(unittest.TestCase):
    def test_hardware_revocation_preserves_unrelated_grants(self):
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / 'hardware'
            subprocess.run(['xcrun', 'clang', '-I', ROOT, '-fobjc-arc', '-DRUNTIME_BUILTIN_SERVICE',
                            '-Dnotify_post=test_permission_post', '-fblocks', '-O1', '-Wl,-dead_strip',
                            '-framework', 'Foundation',
                            ROOT / 'tests/ikernel/board-hardware.m',
                            ROOT / 'guest/runtime-services/permissions/service.m',
                            '-o', binary], check=True)
            subprocess.run([binary], check=True, timeout=10)

    def test_dynamic_records_generations_observers_and_bundle_queries(self):
        source = r'''
#include <mach/mach.h>
#include <signal.h>
static int test_kill(pid_t pid, int signal) { (void)pid; (void)signal; return 0; }
static mach_msg_return_t test_msg(mach_msg_header_t *, mach_msg_option_t,
    mach_msg_size_t, mach_msg_size_t, mach_port_name_t, mach_msg_timeout_t, mach_port_name_t);
#define mach_msg test_msg
#include "HEADER"
#include <assert.h>
#include <string.h>
static RBMessage response;
static RBRecord event, watched, delivered_records[128];
static int board_deliveries, changes, releases, terminated, watch_deliveries;
static mach_msg_return_t watch_result;
static mach_msg_option_t receive_options;
static mach_msg_return_t test_msg(mach_msg_header_t *message, mach_msg_option_t option,
    mach_msg_size_t send, mach_msg_size_t receive, mach_port_name_t port,
    mach_msg_timeout_t timeout, mach_port_name_t notify) {
    (void)option; (void)send; (void)receive; (void)port; (void)timeout; (void)notify;
    if (option & MACH_RCV_MSG) {
        receive_options = option;
        return MACH_RCV_TIMED_OUT;
    }
    RBMessage *value = (RBMessage *)message;
    if (message->msgh_id == RB_CHANGE && message->msgh_remote_port == 93) {
        ++board_deliveries;
        return KERN_SUCCESS;
    }
    if (message->msgh_id == RB_CHANGE && message->msgh_remote_port == 92) {
        watched = value->record;
        assert(watched.role == RB_APP && watched.pid > 0 && watched.generation > 0);
        if (watch_result == KERN_SUCCESS) delivered_records[watch_deliveries++] = watched;
        return watch_result;
    }
    if (message->msgh_id == RB_CHANGE) { event = value->record; ++changes; }
    else response = *value;
    return KERN_SUCCESS;
}
static kern_return_t test_deallocate(ipc_space_t task, mach_port_name_t port) {
    (void)task; (void)port; ++releases; return KERN_SUCCESS;
}
static void test_destroy(mach_msg_header_t *message) { (void)message; }
#define mach_port_deallocate test_deallocate
#define mach_msg_destroy test_destroy
#define kill test_kill
#include "SOURCE"
#include "FIXTURE"
#undef kill
int pid_suspend(pid_t pid) { (void)pid; return 0; }
int pid_resume(pid_t pid) { (void)pid; return 0; }
static int control_op, control_state;
int runtime_control(int op, int state) { control_op = op; control_state = state; return 0; }
int runtime_can_launch(const char *bundle) { return !strcmp(bundle, "installed") ? 0 : ENOENT; }
int runtime_background_location(pid_t pid) { return pid == 600 ? 0 : EPERM; }
int runtime_background_audio(pid_t pid) { return pid == 600 ? 0 : EPERM; }
int runtime_terminate(pid_t pid) { terminated = pid; return 0; }
static pid_t endpoint_pid;
static int call(int op, RBRecord *record, pid_t caller) {
    RBMessage request = {.header = {.msgh_id = op, .msgh_size = sizeof request,
        .msgh_remote_port = 90, .msgh_bits = MACH_MSG_TYPE_PORT_SEND_ONCE}, .record = *record};
    if (op == RB_ENDPOINT_QUERY || op == RB_SUBSCRIBE || op == RB_WATCH_APPS) {
        request.header.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        request.body.msgh_descriptor_count = 1;
        request.events.name = op == RB_WATCH_APPS ? (caller == 1 ? 93 : 92) : 91;
        request.events.type = MACH_MSG_PORT_DESCRIPTOR;
        request.events.disposition = MACH_MSG_TYPE_PORT_SEND;
    }
    rb_handle(&request.header, caller, endpoint_pid);
    if (!response.error) *record = response.record;
    return response.error;
}
int main(void) {
    RBRecord receive = {0};
    assert(rb_receive(42, RB_CHANGE, &receive, 0) == ETIMEDOUT);
    assert(receive_options == MACH_RCV_MSG);
    assert(rb_receive(42, RB_CHANGE, &receive, 100) == ETIMEDOUT);
    assert(receive_options == (MACH_RCV_MSG | MACH_RCV_TIMEOUT));
    rb_set_provider(1);
    rb_started(RB_HOST, 2);
    rb_started_app(100, "app.0");
    RBRecord endpoint = {.role = RB_APP, .pid = 100};
    assert(call(RB_ENDPOINT_QUERY, &endpoint, 1) == ESRCH);
    endpoint_pid = 2;
    assert(call(RB_ENDPOINT_QUERY, &endpoint, 100) == EPERM);
    assert(!call(RB_ENDPOINT_QUERY, &endpoint, 1) && endpoint.pid == 2 && endpoint.role == RB_HOST);
    endpoint_pid = 0;
    RBRecord early = {.role = RB_APP, .bundle = "app.0"};
    assert(!call(RB_QUERY, &early, 1));
    assert(!call(RB_SUBSCRIBE, &early, 1));
    for (int i = 1; i < 25; ++i) {
        char bundle[40]; snprintf(bundle, sizeof bundle, "app.%d", i);
        rb_started_app(100 + i, bundle);
    }
    for (int i = 0; i < 25; ++i) {
        RBRecord record = {.role = RB_APP};
        snprintf(record.bundle, sizeof record.bundle, "app.%d", i);
        assert(!call(RB_QUERY, &record, 2) && record.pid == 100 + i);
    }
    RBRecord app = {.role = RB_APP, .bundle = "app.0"};
    assert(!call(RB_QUERY, &app, 2));
    assert(!call(RB_ACQUIRE, &app, 2));
    assert(changes == 1 && event.pid == 100 && event.state == RB_FOREGROUND);
    RBRecord old = app;
    rb_exited(100, 7);
    assert(changes == 2 && event.state == RB_EXITED && event.wait_status == 7);
    assert(releases == 1);
    rb_started_app(100, "app.0");
    assert(call(RB_SUBSCRIBE, &old, 2) == ESTALE);
    assert(call(RB_CANCEL, &old, 2) == ESTALE);
    assert(call(RB_ACQUIRE, &old, 2) == ESTALE);
    assert(call(RB_TERMINATE, &old, 2) == ESTALE && !terminated);
    app = (RBRecord){.role = RB_APP, .bundle = "app.0"};
    assert(!call(RB_QUERY, &app, 2) && app.generation != old.generation);
    RBRecord mismatch = {.role = RB_APP, .pid = 100, .bundle = "app.1"};
    assert(call(RB_QUERY, &mismatch, 2) == ESRCH);
    RBRecord absent = {.role = RB_APP, .bundle = "missing"};
    assert(call(RB_QUERY, &absent, 2) == ESRCH);
    assert(call(RB_TERMINATE, &app, 101) == EPERM && !terminated);
    assert(!call(RB_TERMINATE, &app, 2) && terminated == 100);
    RBRecord launch = {.role = RB_APP, .bundle = "installed"};
    RBRecord device = {.role = RB_HOST, .state = 1};
    assert(call(RB_DEVICE, &device, 101) == EPERM && !control_op);
    assert(!call(RB_DEVICE, &device, 2) && control_op == RB_DEVICE && control_state == 1);
    assert(call(RB_SHUTDOWN, &device, 1) == EPERM && control_op == RB_DEVICE);
    assert(!call(RB_SHUTDOWN, &device, 2) && control_op == RB_SHUTDOWN);
    assert(!call(RB_CAN_LAUNCH, &launch, 2) && !strcmp(launch.bundle, "installed"));
    assert(!call(RB_CAN_LAUNCH, &launch, 1));
    assert(call(RB_CAN_LAUNCH, &launch, 101) == EPERM);
    strcpy(launch.bundle, "missing");
    assert(call(RB_CAN_LAUNCH, &launch, 2) == ENOENT);
    assert(!call(RB_SUBSCRIBE, &app, 1));
    assert(!call(RB_ACQUIRE, &app, 2));
    int observed = changes;
    rb_exited(2, 0);
    assert(changes == observed + 1 && event.pid == 100 && event.state == RB_RUNNING);
    rb_exited(100, 0);
    assert(changes == observed + 2 && event.state == RB_EXITED);
    rb_started(RB_HOST, 3);
    RBRecord key = {0};
    assert(!call(RB_WATCH_APPS, &key, 1) && board_watch.port == 93);
    assert(call(RB_WATCH_APPS, &key, 101) == EPERM);
    assert(!call(RB_WATCH_APPS, &key, 3));
    assert(scene_watch.port == 92);
    rb_started_app(500, "new.app");
    assert(watch_deliveries == 1 && watched.pid == 500 && watched.state == RB_RUNNING);
    int before = releases;
    watch_result = MACH_SEND_TIMED_OUT;
    rb_started_app(501, "queued.app");
    assert(watch_deliveries == 1 && scene_watch.port == 92 && releases == before && scene_watch.head);
    assert(board_deliveries == 2 && !board_watch.head);
    watch_result = KERN_SUCCESS;
    rb_tick();
    assert(watch_deliveries == 2 && watched.pid == 501 && watched.state == RB_RUNNING && !scene_watch.head);
    key = (RBRecord){0};
    int count = 0;
    uint32_t previous = 0;
    bool saw_new = false, saw_queued = false;
    while (!call(RB_NEXT_APP, &key, 3)) {
        assert(key.role == RB_APP && key.pid && key.state != RB_EXITED);
        assert(key.generation > previous);
        previous = key.generation;
        saw_new |= key.pid == 500;
        saw_queued |= key.pid == 501;
        ++count;
    }
    assert(response.error == ENOENT && count == 26 && saw_new && saw_queued);
    assert(call(RB_NEXT_APP, &key, 9999) == EPERM);
    before = watch_deliveries;
    watch_result = MACH_SEND_TIMED_OUT;
    rb_exited(500, 7 << 8);
    assert(watch_deliveries == before && scene_watch.head && watched.pid == 500);
    RBRecord queued = {.role = RB_APP, .bundle = "queued.app"};
    assert(!call(RB_QUERY, &queued, 3));
    assert(!call(RB_ACQUIRE, &queued, 3));
    assert(watch_deliveries == before);
    watch_result = KERN_SUCCESS;
    rb_tick();
    assert(watch_deliveries == before + 2 && !scene_watch.head);
    assert(delivered_records[before].pid == 500 && delivered_records[before].state == RB_EXITED);
    assert(delivered_records[before].wait_status == (7 << 8));
    assert(delivered_records[before + 1].pid == 501 && delivered_records[before + 1].state == RB_FOREGROUND);
    key = (RBRecord){0};
    count = 0;
    while (!call(RB_NEXT_APP, &key, 3)) { assert(key.pid != 500); ++count; }
    assert(response.error == ENOENT && count == 25);
    before = releases;
    assert(!call(RB_WATCH_APPS, &(RBRecord){0}, 3));
    assert(releases == before + 1);
    watch_result = MACH_SEND_INVALID_DEST;
    rb_started_app(502, "dead.observer");
    assert(!scene_watch.port && releases == before + 2);
    watch_result = KERN_SUCCESS;
    assert(!call(RB_WATCH_APPS, &(RBRecord){0}, 3));
    before = releases;
    rb_exited(3, 0);
    assert(!scene_watch.port && releases == before + 1);
    assert(board_watch.port == 93);
    rb_started(RB_HOST, 4);
    int delivered = board_deliveries;
    rb_started(RB_DAEMON, 55);
    rb_started(RB_DAEMON, 55);
    RBRecord service = {.role = RB_BY_PID, .pid = 55};
    assert(call(RB_QUERY, &service, 4) == EPERM);
    assert(!call(RB_QUERY, &service, 1) && service.state == RB_RUNNING);
    assert(service.role == RB_DAEMON);
    uint32_t first_service = service.generation;
    service.role = RB_BY_PID;
    audit_token_t audit = {.val = {501, 501, 501, 501, 501, 55, 0, 2}};
    rb_identify_service(audit);
    rb_identify_service(audit);
    assert(board_deliveries == delivered + 2);
    assert(!call(RB_QUERY, &service, 1) && service.audit.val[7] == 2);
    RBRecord snapshot = {0};
    assert(call(RB_NEXT_SERVICE, &snapshot, 4) == EPERM);
    assert(!call(RB_NEXT_SERVICE, &snapshot, 1) && snapshot.pid == 4);
    assert(!call(RB_NEXT_SERVICE, &snapshot, 1) && snapshot.pid == 55);
    assert(call(RB_NEXT_SERVICE, &snapshot, 1) == ENOENT);
    rb_exited(55, 9);
    assert(board_deliveries == delivered + 3);
    service.role = RB_BY_PID;
    assert(call(RB_QUERY, &service, 1) == ESRCH);
    rb_started(RB_DAEMON, 55);
    assert(!call(RB_QUERY, &service, 1) && service.generation != first_service && !service.audit.val[5]);
    rb_started_app(600, "location.app");
    RBRecord location = {.role = RB_APP, .pid = 600};
    assert(!call(RB_QUERY, &location, 1));
    assert(!call(RB_ACQUIRE, &location, 4));
    assert(!call(RB_RELEASE, &location, 4));
    location.state = 1;
    location.wait_status = 1;
    assert(!call(RB_LOCATION, &location, 1));
    assert(has_grants(app_slot_for_pid(600)));
    rb_exited(600, 0);
    rb_started_app(600, "location.app");
    assert(!has_grants(app_slot_for_pid(600)));
    assert(call(RB_LOCATION, &location, 1) == ESTALE);
    free(apps);
    return 0;
}
'''.replace('HEADER', str(ROOT / 'guest/runtime-manager/running-board.h')).replace(
            'SOURCE', str(ROOT / 'guest/runtime-manager/running-board.c')).replace(
            'FIXTURE', str(ROOT / 'tests/ikernel/board-resource-fixture.h'))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'registry.c').write_text(source)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Wextra', '-Werror',
                            str(work / 'registry.c'), '-o', str(work / 'registry')],
                           check=True, capture_output=True)
            result = subprocess.run([str(work / 'registry')], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_real_process_suspend_resume_assertions_and_termination(self):
        import os
        import signal

        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            binary = work / 'lifecycle'
            subprocess.run(['xcrun', 'clang', '-std=c11', '-Wall', '-Wextra', '-Werror',
                            str(ROOT / 'tests/ikernel/runtime-board-lifecycle.c'), '-o', str(binary)],
                           check=True, capture_output=True, text=True)
            process = subprocess.Popen([str(binary)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                       text=True, start_new_session=True)
            try:
                code = process.wait(timeout=15)
                if code:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                output, errors = process.communicate(timeout=2)
                self.assertEqual(code, 0, errors)
                self.assertIn('PASS runtime board suspend resume tasks termination and replacement', output)
            finally:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.communicate()

    def test_background_location_requires_catalog_manifest_declaration(self):
        manager = (ROOT / 'guest/runtime-manager/main.c').read_text()
        helper = manager[manager.index('int runtime_background_mode('):manager.index('int runtime_can_launch(')]
        source = r'''
#include <xpc/xpc.h>
#include <assert.h>
#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "CATALOG"
extern xpc_object_t xpc_create_from_plist(const void *, size_t);
static Application *applications, desktop;
static size_t application_count;
'''.replace('CATALOG', str(ROOT / 'guest/runtime-manager/catalog.h')) + helper + r'''
int main(int argc, char **argv) {
    assert(argc == 6);
    Application entries[4] = {0};
    applications = entries; application_count = 4;
    for (int i = 0; i < 4; ++i) { entries[i].pid = 101 + i; entries[i].app = argv[1 + i]; }
    desktop.pid = 105; desktop.app = argv[5];
    assert(!runtime_background_location(101));
    assert(runtime_background_location(102) == EPERM);
    assert(runtime_background_location(103) == EPERM);
    assert(runtime_background_location(104) == EPERM);
    assert(runtime_background_location(105) == EPERM);
    assert(runtime_background_location(0) == ESRCH);
    assert(runtime_background_location(999) == ESRCH);
    assert(!runtime_background_audio(101));
    assert(runtime_background_audio(102) == EPERM);
    assert(!runtime_background_audio(103));
    assert(runtime_background_audio(104) == EPERM);
    assert(!runtime_background_audio(105));
    assert(runtime_background_audio(999) == ESRCH);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'declaration.c').write_text(source)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Wextra', '-Werror', str(work / 'declaration.c'),
                            '-o', str(work / 'declaration')], check=True, capture_output=True, text=True)
            for fmt in (plistlib.FMT_XML, plistlib.FMT_BINARY):
                with self.subTest(format=fmt):
                    arguments = []
                    for name, modes in [('Location', ['audio', 'location']), ('Plain', None),
                                        ('Audio', ['audio']), ('Malformed', {'location': True}), ('Desktop', ['audio'])]:
                        bundle = work / (name + '.app')
                        bundle.mkdir(exist_ok=True)
                        declaration = {'CFBundleIdentifier': name, 'CFBundleExecutable': name}
                        if modes is not None: declaration['UIBackgroundModes'] = modes
                        (bundle / 'Info.plist').write_bytes(plistlib.dumps(declaration, fmt=fmt))
                        arguments.append(str(bundle / name))
                    subprocess.run([str(work / 'declaration'), *arguments], check=True, capture_output=True, text=True)

    def test_location_subscription_authorization_and_independent_task(self):
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / 'location'
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-Wall', '-Wextra', '-Werror',
                            '-framework', 'Foundation', '-framework', 'CoreLocation',
                            str(ROOT / 'tests/ikernel/runtime-board-location.m'),
                            str(ROOT / 'guest/xpc/listener.c'), '-o', str(binary)], check=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_location_assertion_uses_current_generation_and_idempotent_release(self):
        source = r'''
#include <assert.h>
#include "HEADER"
static int query_error, update_error, queries, updates;
static unsigned current_generation = 7;
static RBRecord request;
static int test_call(int op, RBRecord *record, mach_port_t events) {
    assert(record->role == RB_APP && record->pid == 42 && events == MACH_PORT_NULL);
    if (op == RB_QUERY) { ++queries; record->generation = current_generation; return query_error; }
    assert(op == RB_LOCATION || op == RB_REVOKE || op == RB_GRANT);
    ++updates; request = *record; return update_error;
}
#define rb_call test_call
#include "SOURCE"
#undef rb_call
int main(void) {
    RBRecord app = {.role = RB_APP, .pid = 42, .generation = 7};
    ExecutionGrant grant, task;
    assert(!runtime_execution_acquire(app, getpid(), RB_LOCATION, &grant));
    assert(grant.token > 0 && request.wait_status == grant.token && request.state == getpid());
    assert(!runtime_execution_acquire(app, 42, RB_GRANT, &task) && grant.token != task.token);
    current_generation = 8;
    update_error = ESTALE;
    assert(!runtime_execution_release(grant));
    assert(request.generation == 7 && request.wait_status == grant.token && !queries);
    update_error = EPERM;
    assert(runtime_execution_release(task) == EPERM);
    update_error = ETIMEDOUT;
    int before = updates;
    assert(runtime_execution_acquire(app, getpid(), RB_LOCATION, &grant) == ETIMEDOUT);
    assert(updates == before + 2);
    return 0;
}
'''.replace('HEADER', str(ROOT / 'guest/runtime-manager/running-board.h')).replace(
            'SOURCE', str(ROOT / 'guest/runtime-services/board/execution.c'))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'assertion.m').write_text(source)
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-Wall', '-Wextra', '-Werror',
                            str(work / 'assertion.m'), '-o', str(work / 'assertion')],
                           check=True, capture_output=True, text=True)
            subprocess.run([str(work / 'assertion')], check=True, capture_output=True, text=True)


if __name__ == '__main__':
    unittest.main()
