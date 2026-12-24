# SPDX-License-Identifier: GPL-3.0-or-later
"""运动服务使用生成协议与真实套接字验证面板握手和采样。"""
from pathlib import Path
import importlib.util
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
MOTION = ROOT / 'guest/runtime-services/motion'
PROTOCOL = ROOT / 'app/src/main/cpp/kernel/hostlink'


@unittest.skipUnless(platform.system() == 'Darwin' and shutil.which('clang'), '需要 macOS Clang')
class MotionServiceTest(unittest.TestCase):
    def test_panel_protocol_rates_axes_and_lifecycle(self):
        harness = r'''
#include "service.h"
#include "source.h"
#include "protocol.h"
#include "unix.h"
#include <assert.h>
#include <errno.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t state_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t state_changed = PTHREAD_COND_INITIALIZER;
static int next_connection = -1;
static unsigned source_starts, source_stops, update_count;
static bool demands[32], altimeters[32];
static void (*hardware_sample)(int, const double *);

int runtime_connect_unix(const char *path) {
    assert(!strcmp(path, "/private/var/tmp/hl-panel"));
    pthread_mutex_lock(&state_lock);
    int fd = next_connection;
    next_connection = -1;
    pthread_mutex_unlock(&state_lock);
    if (fd < 0) errno = ENOENT;
    return fd;
}
int runtime_motion_source_start(void (*event)(int, const double *)) {
    pthread_mutex_lock(&state_lock);
    ++source_starts;
    hardware_sample = event;
    pthread_mutex_unlock(&state_lock);
    return 0;
}
void runtime_motion_source_update(bool motion, bool altimeter) {
    pthread_mutex_lock(&state_lock);
    assert(update_count < 32);
    demands[update_count] = motion;
    altimeters[update_count++] = altimeter;
    pthread_cond_broadcast(&state_changed);
    pthread_mutex_unlock(&state_lock);
}
void runtime_motion_source_stop(void) {
    pthread_mutex_lock(&state_lock);
    ++source_stops;
    hardware_sample = NULL;
    pthread_mutex_unlock(&state_lock);
}
static int prepare(void) {
    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    int no_signal = 1;
    setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &no_signal, sizeof no_signal);
    setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &no_signal, sizeof no_signal);
    struct timeval timeout = {.tv_sec = 2};
    setsockopt(pair[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    pthread_mutex_lock(&state_lock);
    assert(next_connection < 0);
    next_connection = pair[0];
    pthread_mutex_unlock(&state_lock);
    return pair[1];
}
static void handshake(int fd) {
    uint8_t bytes[HL_PANEL_CONTROL_MIN_BYTES];
    assert(runtime_read_all(fd, bytes, sizeof bytes));
    HL_PanelControl control;
    assert(hl_read_PanelControl(bytes, sizeof bytes, &control));
    assert(control.magic == HL_NO_PICTURES_MAGIC && control.version == 2 &&
           control.enabled == 0 && control.reserved0 == 2 && control.reserved1 == 0);
}
static void startup_noise(int fd) {
    uint8_t bytes[128];
    HL_PanelPower power = {.magic = HL_POWER_MAGIC, .powered = 1, .frameRate = 60, .brightness = 50};
    size_t count = hl_write_PanelPower(bytes, sizeof bytes, &power);
    assert(count && runtime_write_all(fd, bytes, count));
    // A non-multiple of the 16-byte header catches skipped-header-only reads.
    const uint8_t pixel[] = {0xa5, 0x12, 0x34, 0xff};
    HL_PanelFrame frame = {.magic = HL_FRAME_MAGIC, .width = 1, .height = 1, .sequence = 4, .pixels = pixel};
    count = hl_write_PanelFrame(bytes, sizeof bytes, &frame);
    assert(count == HL_PANEL_FRAME_MIN_BYTES + sizeof pixel && runtime_write_all(fd, bytes, count));
}
static bool authorized;
bool runtime_motion_authorized(void) { return authorized; }
static void rate(int fd, uint32_t sensor, uint32_t interval, unsigned expected, bool enabled) {
    uint8_t bytes[HL_PANEL_SENSOR_RATE_MIN_BYTES];
    HL_PanelSensorRate request = {.magic = HL_SENSOR_RATE_MAGIC, .sensor = sensor, .interval = interval};
    assert(hl_write_PanelSensorRate(bytes, sizeof bytes, &request));
    assert(runtime_write_all(fd, bytes, sizeof bytes));
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += 3;
    pthread_mutex_lock(&state_lock);
    while (update_count < expected) {
        int error = pthread_cond_timedwait(&state_changed, &state_lock, &until);
        assert(error == 0);
    }
    assert(update_count == expected && demands[expected - 1] == enabled && altimeters[expected - 1] == (sensor == 6 && interval != 0));
    pthread_mutex_unlock(&state_lock);
}
static void await_release(unsigned expected) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += 3;
    pthread_mutex_lock(&state_lock);
    while (update_count < expected) assert(pthread_cond_timedwait(&state_changed, &state_lock, &until) == 0);
    assert(update_count == expected && !demands[expected - 1] && !altimeters[expected - 1]);
    pthread_mutex_unlock(&state_lock);
}
static void emit_ready(double timestamp, unsigned ready) {
    double values[32] = {0};
    for (unsigned i = 0; i < 23; ++i) values[i] = i + 1;
    values[15] = 0.125; values[16] = 0.25; values[17] = 0.375; values[18] = 0.5;
    values[22] = timestamp; values[23] = ready;
    pthread_mutex_lock(&state_lock);
    void (*callback)(int, const double *) = hardware_sample;
    pthread_mutex_unlock(&state_lock);
    assert(callback);
    callback(5, values);
}
static void emit(double timestamp) { emit_ready(timestamp, 15); }
static void vector(int fd, unsigned sensor) {
    uint8_t bytes[HL_PANEL_MOTION_VECTOR_MIN_BYTES];
    assert(runtime_read_all(fd, bytes, sizeof bytes));
    HL_PanelMotionVector sample;
    assert(hl_read_PanelMotionVector(bytes, sizeof bytes, &sample));
    assert(sample.magic == HL_SENSOR_MAGIC && sample.sensor == sensor);
    if (sensor == 6) {
        assert(fabsf(sample.x - 101.325f) < 0.001f && sample.y == 0 && sample.z == 0);
        return;
    }
    const float base = 1 + 3 * (sensor - 1), sign = sensor == 1 ? -1 : 1;
    assert(sample.x == sign * base && sample.y == sign * (base + 1) && sample.z == sign * (base + 2));
}
static void device_motion(int fd) {
    uint8_t bytes[HL_PANEL_DEVICE_MOTION_MIN_BYTES];
    assert(runtime_read_all(fd, bytes, sizeof bytes));
    HL_PanelDeviceMotion sample;
    assert(hl_read_PanelDeviceMotion(bytes, sizeof bytes, &sample));
    assert(sample.magic == HL_DEVICE_MOTION_MAGIC);
    assert(sample.x == 0.125f && sample.y == 0.25f && sample.z == 0.375f && sample.w == 0.5f);
    assert(sample.rx == 4 && sample.ry == 5 && sample.rz == 6);
    assert(sample.ax == -13 && sample.ay == -14 && sample.az == -15);
}
static void quiet(int fd) {
    struct pollfd ready = {.fd = fd, .events = POLLIN};
    assert(poll(&ready, 1, 30) == 0);
}
static double seconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1e9;
}
static void stopped(int fd, unsigned expected_stops) {
    double start = seconds();
    runtime_motion_stop(); runtime_motion_stop();
    assert(seconds() - start < 0.5);
    pthread_mutex_lock(&state_lock);
    assert(source_stops == expected_stops && hardware_sample == NULL);
    pthread_mutex_unlock(&state_lock);
    struct pollfd ready = {.fd = fd, .events = POLLIN};
    assert(poll(&ready, 1, 250) > 0);
    uint8_t byte;
    assert(read(fd, &byte, 1) == 0);
    close(fd);
}
int main(void) {
    int host = prepare();
    startup_noise(host);
    assert(runtime_motion_start() == 0 && runtime_motion_start() == 0);
    handshake(host);
    assert(source_starts == 1);
    rate(host, 1, 20000, 1, true);
    rate(host, 2, 10000, 2, true);
    rate(host, 3, 40000, 3, true);
    rate(host, 4, 20000, 4, true);
    emit_ready(99, 1); vector(host, 1); quiet(host);
    emit(100);
    vector(host, 1); vector(host, 2); vector(host, 3); device_motion(host); quiet(host);
    emit(100.010);
    vector(host, 2); quiet(host);
    emit(100.020);
    vector(host, 1); vector(host, 2); device_motion(host); quiet(host);
    emit(100.040);
    vector(host, 1); vector(host, 2); vector(host, 3); device_motion(host); quiet(host);
    rate(host, 1, 0, 5, true);
    rate(host, 2, 0, 6, true);
    rate(host, 3, 0, 7, true);
    rate(host, 4, 0, 8, false);
    emit(101); quiet(host);
    rate(host, 2, 10000, 9, true);
    emit(101); vector(host, 2); quiet(host);
    close(host);
    await_release(10);
    host = prepare();
    handshake(host);
    assert(source_starts == 1);
    emit(101.1); quiet(host);
    rate(host, 4, 20000, 11, true);
    emit(101.2); device_motion(host); quiet(host);
    stopped(host, 1);
    host = prepare();
    assert(runtime_motion_start() == 0);
    handshake(host);
    assert(source_starts == 2);
    emit(102); quiet(host);
    rate(host, 3, 30000, 13, true);
    emit(102); vector(host, 3); quiet(host);
    rate(host, 6, 200000, 14, true);
    double barometer[32] = {1013.25, 1};
    hardware_sample(6, barometer); quiet(host);
    authorized = true;
    hardware_sample(6, barometer); vector(host, 6);
    barometer[1] += .04;
    hardware_sample(6, barometer); quiet(host);
    barometer[1] += .16;
    hardware_sample(6, barometer); vector(host, 6);
    rate(host, 6, 0, 15, true);
    hardware_sample(6, barometer); quiet(host);
    emit(103); vector(host, 3); quiet(host);
    rate(host, 3, 0, 16, false);
    rate(host, 6, 200000, 17, false);
    hardware_sample(6, barometer); vector(host, 6);
    stopped(host, 2);
    assert(runtime_motion_start() == 0);
    double start = seconds();
    runtime_motion_stop();
    assert(seconds() - start < 0.5 && source_starts == 3 && source_stops == 3);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'check.c').write_text(harness)
            subprocess.run(['clang', '-std=c17', '-Wall', '-Wextra', '-Werror',
                            '-Druntime_connect_unix=runtime_test_original_connect', '-c',
                            str(ROOT / 'guest/ipc/unix.c'), '-o', str(work / 'unix.o')], check=True)
            subprocess.run(['ar', 'rcs', str(work / 'libruntime-ipc.a'), str(work / 'unix.o')], check=True)
            subprocess.run(['clang', '-std=c17', '-Wall', '-Wextra', '-Werror', '-pthread',
                            '-I', str(MOTION), '-I', str(PROTOCOL), '-I', str(ROOT / 'guest/ipc'),
                            str(work / 'check.c'), str(MOTION / 'service.c'), str(PROTOCOL / 'protocol.c'),
                            str(work / 'libruntime-ipc.a'), '-o', str(work / 'check')], check=True)
            subprocess.run([str(work / 'check')], check=True, timeout=15)


def load_tests(loader, tests, pattern):
    # A unique module name keeps location/test_source.py independent of this source.
    path = MOTION / 'test_source.py'
    spec = importlib.util.spec_from_file_location('runtime_motion_source_tests', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    tests.addTests(loader.loadTestsFromModule(module))
    return tests


if __name__ == '__main__':
    unittest.main()
