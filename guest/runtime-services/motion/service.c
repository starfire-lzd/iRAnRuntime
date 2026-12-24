// SPDX-License-Identifier: GPL-3.0-or-later
#include "service.h"
#include "source.h"
#include "../../ipc/unix.h"
#include "../../../app/src/main/cpp/kernel/hostlink/protocol.h"
#include <pthread.h>
#include <stdio.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_t reader;
static bool running;
static int panel = -1;
enum { Pressure = 6 };
static uint32_t intervals[Pressure + 1];
static double last[Pressure + 1];

static void sample(int kind, const double *v) {
    if (kind != 5 && kind != 6) return;
    uint8_t bytes[3 * HL_PANEL_MOTION_VECTOR_MIN_BYTES + HL_PANEL_DEVICE_MOTION_MIN_BYTES];
    size_t count = 0;
    pthread_mutex_lock(&lock);
    int fd = running && panel >= 0 ? dup(panel) : -1;
    if (fd < 0) { pthread_mutex_unlock(&lock); return; }
    if (kind == 6 && intervals[Pressure] && runtime_motion_authorized()) {
        double elapsed = v[1] - last[Pressure];
        if (elapsed < 0 || elapsed * 1e6 + 1000 >= intervals[Pressure]) {
            // Android reports hPa. IOHIDEventTypeAtmosphericPressure carries kPa.
            HL_PanelMotionVector pressure = {.magic = HL_SENSOR_MAGIC, .sensor = Pressure, .x = v[0] / 10.0};
            count = hl_write_PanelMotionVector(bytes, sizeof bytes, &pressure);
            last[Pressure] = v[1];
        }
    }
    for (unsigned i = 1; kind == 5 && i <= 4; ++i) {
        if (!intervals[i] || !((unsigned)v[23] & (1u << (i - 1)))) continue;
        double elapsed = v[22] - last[i];
        if (elapsed >= 0 && elapsed * 1e6 + 1000 < intervals[i]) continue;
        last[i] = v[22];
        if (i == 4) {
            HL_PanelDeviceMotion motion = {
                .magic = HL_DEVICE_MOTION_MAGIC,
                .x = v[15], .y = v[16], .z = v[17], .w = v[18],
                .rx = v[3], .ry = v[4], .rz = v[5],
                .ax = -v[12], .ay = -v[13], .az = -v[14]
            };
            count += hl_write_PanelDeviceMotion(bytes + count, sizeof bytes - count, &motion);
        } else {
            const double *axis = v + 3 * (i - 1);
            // Android reports specific force; CoreMotion reports gravity at rest.
            float sign = i == 1 ? -1 : 1;
            HL_PanelMotionVector vector = {.magic = HL_SENSOR_MAGIC, .sensor = i,
                .x = sign * axis[0], .y = sign * axis[1], .z = sign * axis[2]};
            count += hl_write_PanelMotionVector(bytes + count, sizeof bytes - count, &vector);
        }
    }
    pthread_mutex_unlock(&lock);
    if (count && !runtime_write_all(fd, bytes, count)) shutdown(fd, SHUT_RDWR);
    close(fd);
}

static void serve(int fd) {
    HL_PanelControl control = {.magic = HL_NO_PICTURES_MAGIC, .version = 2, .reserved0 = 2};
    uint8_t bytes[HL_PANEL_CONTROL_MIN_BYTES];
    if (!hl_write_PanelControl(bytes, sizeof bytes, &control) || !runtime_write_all(fd, bytes, sizeof bytes)) return;
    while (runtime_read_all(fd, bytes, HL_PANEL_SENSOR_RATE_MIN_BYTES)) {
        // A frame may already be in flight when the panel receives our subscription.
        HL_PanelOutput frame;
        if (hl_read_PanelOutput(bytes, HL_PANEL_OUTPUT_MIN_BYTES, &frame) && frame.magic == HL_FRAME_MAGIC) {
            uint8_t skip[8192];
            size_t pending = (size_t)frame.width * frame.height * 4;
            while (pending) {
                size_t chunk = pending > sizeof skip ? sizeof skip : pending;
                if (!runtime_read_all(fd, skip, chunk)) return;
                pending -= chunk;
            }
            continue;
        }
        HL_PanelSensorRate rate;
        if (!hl_read_PanelSensorRate(bytes, HL_PANEL_SENSOR_RATE_MIN_BYTES, &rate) ||
            !rate.sensor || (rate.sensor > 4 && rate.sensor != Pressure)) continue;
        pthread_mutex_lock(&lock);
        intervals[rate.sensor] = rate.interval;
        last[rate.sensor] = 0;
        bool active = intervals[1] || intervals[2] || intervals[3] || intervals[4];
        bool pressure = intervals[Pressure] != 0;
        pthread_mutex_unlock(&lock);
        fprintf(stderr, "MotionService sensor=%u interval_us=%u\n", rate.sensor, rate.interval);
        runtime_motion_source_update(active, pressure);
    }
}

static void *read_panel(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    while (running) {
        pthread_mutex_unlock(&lock);
        int fd = runtime_connect_unix("/private/var/tmp/hl-panel");
        pthread_mutex_lock(&lock);
        if (fd >= 0) {
            if (!running) { close(fd); break; }
            panel = fd;
            pthread_mutex_unlock(&lock);
            serve(fd);
            runtime_motion_source_update(false, false);
            pthread_mutex_lock(&lock);
            panel = -1;
            for (unsigned i = 1; i <= Pressure; ++i) intervals[i] = 0;
            close(fd);
        }
        if (running) {
            struct timespec deadline;
            clock_gettime(CLOCK_REALTIME, &deadline);
            deadline.tv_sec++;
            pthread_cond_timedwait(&changed, &lock, &deadline);
        }
    }
    pthread_mutex_unlock(&lock);
    return NULL;
}

// The builtin lifecycle queue serializes start and stop.
int runtime_motion_start(void) {
    if (running) return 0;
    int error = runtime_motion_source_start(sample);
    if (error) return error;
    pthread_mutex_lock(&lock);
    running = true;
    error = pthread_create(&reader, NULL, read_panel, NULL);
    if (error) running = false;
    pthread_mutex_unlock(&lock);
    if (error) runtime_motion_source_stop();
    return error;
}

void runtime_motion_stop(void) {
    pthread_mutex_lock(&lock);
    if (!running) { pthread_mutex_unlock(&lock); return; }
    running = false;
    if (panel >= 0) shutdown(panel, SHUT_RDWR);
    pthread_cond_signal(&changed);
    pthread_mutex_unlock(&lock);
    pthread_join(reader, NULL);
    runtime_motion_source_stop();
}
