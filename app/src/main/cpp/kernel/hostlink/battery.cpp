// SPDX-License-Identifier: GPL-3.0-or-later

#include "hostlink.h"
#include "ipc/transport.h"
#include "signals.h"
#include "log.h"
#include "battery.h"
#include "sensors.h"

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

namespace idroid::hostlink {

using idroid::ipc::transport::close_fd;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::peer_is_user;

namespace {

// ---- the battery (and location reports on the same link) ----

constexpr uint32_t kBatteryMagic = HL_BATTERY_MAGIC;   // 'IDBT'
constexpr uint32_t kLocationMagic = HL_LOCATION_MAGIC;  // 'IDLC' (kernel/sensors.h)
std::mutex g_battery_fds_lock;
int g_battery_listener = -1;
int g_battery_client = -1;

bool valid_battery_report(const battery::Report& r) {
  return r.percent >= 0 && r.percent <= 100 &&
         r.status >= 1 && r.status <= battery::kStatusFull &&
         r.plugged >= 0 && (r.present == 0 || r.present == 1) &&
         r.temperature >= -2731 && r.temperature <= 2000 &&
         r.voltage >= 0 && r.voltage <= 100000 &&
         r.current >= -100000 && r.current <= 100000 &&
         r.charge >= -1 && r.cycles >= -1;
}

bool apply_battery_record(const uint8_t* record, size_t size) {
  const uint32_t magic = static_cast<uint32_t>(hl_get_uint(record, 4));
  if (magic == kBatteryMagic) {
    HL_BatteryReport wire{};
    if (!hl_read_BatteryReport(record, size, &wire)) return false;
    battery::Report reading{wire.percent, wire.status, wire.plugged, wire.present,
        wire.temperature, wire.voltage, wire.current, wire.charge, wire.cycles};
    if (valid_battery_report(reading)) battery::report(reading);
  } else {
    HL_LocationReport wire{};
    if (!hl_read_LocationReport(record, size, &wire)) return false;
    sensors::Report reading{{wire.latitude, wire.longitude, wire.altitude,
        wire.horizontalAccuracy, wire.verticalAccuracy, wire.speed, wire.course},
        static_cast<int64_t>(wire.bootTimeNanos)};
    sensors::report_location(reading);
  }
  return true;
}

// The fuel gauge's readings, from one client at a time, for as long as the system runs.
void* battery_main(void*) {
  const int ls = g_battery_listener;
  const uid_t uid = getuid();
  while (true) {
    pollfd ready{ls, POLLIN, 0};
    if (poll(&ready, 1, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    int fd;
    {
      // The listener is nonblocking so fork only waits for the descriptor
      // to be recorded, never for a client to connect.
      std::lock_guard<std::mutex> hold(g_battery_fds_lock);
      fd = accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
      if (fd < 0) {
        if (errno == EINTR || errno == EAGAIN) continue;
        break;
      }
      g_battery_client = fd;
    }
    if (peer_is_user(fd, uid)) {
      // Each record is its magic, then a body whose size the magic gives.
      static_assert(HL_LOCATION_REPORT_MIN_BYTES >= HL_BATTERY_REPORT_MIN_BYTES);
      uint8_t record[HL_LOCATION_REPORT_MIN_BYTES];
      size_t have = 0, need = 4;
      while (true) {
        ssize_t r = recv(fd, record + have, need - have, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) break;
        have += static_cast<size_t>(r);
        if (have < need) continue;
        const uint32_t magic = static_cast<uint32_t>(hl_get_uint(record, 4));
        if (need == 4) {
          if (magic == kBatteryMagic) need = HL_BATTERY_REPORT_MIN_BYTES;
          else if (magic == kLocationMagic) need = HL_LOCATION_REPORT_MIN_BYTES;
          else break;
          continue;
        }
        if (!apply_battery_record(record, need)) break;
        have = 0;
        need = 4;
      }
    }
    std::lock_guard<std::mutex> hold(g_battery_fds_lock);
    close(fd);
    g_battery_client = -1;
  }
  std::lock_guard<std::mutex> hold(g_battery_fds_lock);
  close(ls);
  g_battery_listener = -1;
  return nullptr;
}

}  // namespace

bool serve_battery(const char* path) {
  int fd = listen_unix(path);
  if (fd < 0) {
    logf("ikernel: battery link: cannot listen on %s: errno %d", path, errno);
    return false;
  }
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  g_battery_listener = fd;
  int err = create_host_thread(&t, &attr, battery_main, nullptr);
  pthread_attr_destroy(&attr);
  if (err != 0) {
    logf("ikernel: battery link: cannot start listener: errno %d", err);
    close(fd);
    g_battery_listener = -1;
    unlink(path);
    return false;
  }
  return true;
}

void battery_before_fork() { g_battery_fds_lock.lock(); }

void battery_after_fork(bool child) {
  if (child) {
    close_fd(g_battery_client);
    close_fd(g_battery_listener);
  }
  g_battery_fds_lock.unlock();
}

}  // namespace idroid::hostlink
