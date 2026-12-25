// SPDX-License-Identifier: GPL-3.0-or-later

#include "hostlink.h"
#include "ipc/transport.h"
#include "hostlink/tcp.h"
#include "signals.h"
#include "log.h"
#include "wifi.h"
#include "commpage.h"
#include "shm.h"

#include <atomic>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <pthread.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <vector>

namespace idroid::hostlink {

using idroid::ipc::transport::close_fd;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::peer_is_user;
using idroid::ipc::transport::write_all;

namespace {

// ---- Wi-Fi ----

std::mutex g_wifi_fds_lock;
int g_wifi_listener = -1;
int g_wifi_client = -1;
int g_wifi_wake = -1;
std::atomic<bool> g_wifi_stop{false};
bool g_wifi_tcp_listener = false;

bool valid_wifi_report(const wifi::Report& r) {
  return (r.powered == 0 || r.powered == 1) &&
         (r.associated == 0 || r.associated == 1) &&
         r.ssid_len <= 32 &&
         r.security <= wifi::kSecEap;
}

bool valid_wifi_scan_entry(const wifi::ScanEntry& e) {
  return e.ssid_len <= 32 &&
         e.security <= wifi::kSecEap &&
         e.ie_len <= wifi::kMaxScanIeBytes;
}

bool valid_wifi_p2p(const wifi::P2pInfo& p) {
  // Oracle for whether the host can report P2P state: allow the interface name to stay empty
  // before/while a group is being established. Only bound the variable-length fields.
  return p.ssid_len <= sizeof p.ssid && p.ifname[sizeof p.ifname - 1] == 0;
}

bool valid_discovery_entry(const wifi::DiscoveryEntry& e) {
  return e.host[0] != 0 && e.host[sizeof e.host - 1] == 0 &&
         e.name[0] != 0 && e.name[sizeof e.name - 1] == 0 &&
         e.type[0] != 0 && e.type[sizeof e.type - 1] == 0 &&
         e.port != 0 && e.ipv4 != 0;
}

// The stream reader owns framing only; generated codecs own wire field layout.
class WifiFrameReader {
 public:
  enum Result { kMore, kFrame, kInvalid };
  uint8_t* destination() { return bytes_.data() + have_; }
  size_t remaining() const { return need_ - have_; }
  const std::vector<uint8_t>& frame() const { return bytes_; }
  void reset() { have_ = 0; need_ = 4; header_ = false; bytes_.resize(4); }
  Result advance(size_t count) {
    have_ += count;
    if (have_ != need_) return kMore;
    if (need_ == 4) {
      magic_ = static_cast<uint32_t>(hl_get_uint(bytes_.data(), 4));
      switch (magic_) {
        case wifi::kReportMagic: need_ = HL_WIFI_REPORT_MIN_BYTES; break;
        case wifi::kNetworkMagic: need_ = HL_WIFI_NETWORK_MIN_BYTES; break;
        case wifi::kJoinResultMagic: need_ = HL_WIFI_JOIN_RESULT_MIN_BYTES; break;
        case wifi::kP2pMagic: need_ = HL_WIFI_P2P_MIN_BYTES; break;
        case wifi::kScanMagic: need_ = HL_WIFI_SCAN_HEADER_MIN_BYTES; header_ = true; break;
        case wifi::kTimedScanMagic: need_ = HL_WIFI_TIMED_SCAN_HEADER_MIN_BYTES; header_ = true; break;
        case wifi::kDiscoveryMagic: need_ = HL_WIFI_DISCOVERY_HEADER_MIN_BYTES; header_ = true; break;
        default: return kInvalid;
      }
      bytes_.resize(need_);
      return kMore;
    }
    if (header_) {
      uint32_t entries;
      size_t stride;
      if (magic_ == wifi::kDiscoveryMagic) {
        HL_WifiDiscoveryHeader header{};
        if (!hl_read_WifiDiscoveryHeader(bytes_.data(), have_, &header) ||
            header.count > wifi::kMaxDiscoveryResults) return kInvalid;
        entries = header.count;
        stride = HL_WIFI_DISCOVERY_ENTRY_MIN_BYTES;
      } else if (magic_ == wifi::kTimedScanMagic) {
        HL_WifiTimedScanHeader header{};
        if (!hl_read_WifiTimedScanHeader(bytes_.data(), have_, &header) ||
            header.count > wifi::kMaxScanResults) return kInvalid;
        entries = header.count;
        stride = HL_WIFI_SCAN_ENTRY_MIN_BYTES;
      } else {
        HL_WifiScanHeader header{};
        if (!hl_read_WifiScanHeader(bytes_.data(), have_, &header) ||
            header.count > wifi::kMaxScanResults) return kInvalid;
        entries = header.count;
        stride = HL_WIFI_LEGACY_SCAN_ENTRY_MIN_BYTES;
      }
      header_ = false;
      need_ += entries * stride;
      bytes_.resize(need_);
      if (have_ != need_) return kMore;
    }
    return kFrame;
  }

 private:
  std::vector<uint8_t> bytes_ = std::vector<uint8_t>(4);
  size_t have_ = 0, need_ = 4;
  uint32_t magic_ = 0;
  bool header_ = false;
};

template<class Wire>
wifi::Report wifi_report(const Wire& wire) {
  wifi::Report report{};
  report.powered = wire.powered;
  report.associated = wire.associated;
  report.rssi = wire.rssi;
  report.frequency = wire.frequency;
  report.link_speed = wire.linkSpeed;
  report.ipv4_addr = wire.ipv4;
  report.ipv4_mask = wire.mask;
  report.ipv4_gw = wire.gateway;
  report.ssid_len = wire.ssidLength;
  memcpy(report.ssid, wire.ssid, sizeof report.ssid);
  memcpy(report.bssid, wire.bssid, sizeof report.bssid);
  report.security = wire.security;
  report.reserved0 = wire.reserved;
  report.reserved[0] = wire.interfaceFlags;
  report.reserved[1] = wire.p2pFlags;
  return report;
}

template<class Wire>
wifi::ScanEntry wifi_scan_entry(const Wire& wire) {
  wifi::ScanEntry entry{};
  entry.rssi = wire.rssi;
  entry.frequency = wire.frequency;
  entry.capability = wire.capability;
  entry.security = wire.security;
  entry.ssid_len = wire.ssidLength;
  memcpy(entry.ssid, wire.ssid, sizeof entry.ssid);
  memcpy(entry.bssid, wire.bssid, sizeof entry.bssid);
  entry.ie_len = wire.ieLength;
  memcpy(entry.ies, wire.ies, sizeof entry.ies);
  return entry;
}

bool encode_wifi_command(const wifi::Command& command, uint8_t* bytes, size_t capacity) {
  HL_WifiCommand wire{};
  wire.magic = command.magic;
  wire.sequence = command.seq;
  wire.operation = command.op;
  wire.argument = command.arg;
  wire.ssidLength = command.ssid_len;
  wire.security = command.security;
  wire.bssid = command.bssid;
  wire.passphraseLength = command.passphrase_len;
  wire.reserved = command.reserved0;
  wire.ssid = command.ssid;
  wire.passphrase = command.passphrase;
  return hl_write_WifiCommand(bytes, capacity, &wire) != 0;
}

// Translation to shared Wi-Fi state stays outside both transport and wire codecs.
bool apply_wifi_frame(const std::vector<uint8_t>& bytes, uint64_t boot_ns, uint64_t guest_ns) {
  const auto* data = bytes.data();
  const size_t size = bytes.size();
  const uint32_t magic = static_cast<uint32_t>(hl_get_uint(data, 4));
  if (magic == wifi::kReportMagic) {
    HL_WifiReport wire{};
    if (!hl_read_WifiReport(data, size, &wire)) return false;
    const auto report = wifi_report(wire);
    if (valid_wifi_report(report)) wifi::report(report);
  } else if (magic == wifi::kNetworkMagic) {
    HL_WifiNetwork wire{};
    if (!hl_read_WifiNetwork(data, size, &wire)) return false;
    const auto report = wifi_report(wire);
    if (valid_wifi_report(report)) wifi::report(report,
        {wire.defaultIpv4, wire.defaultMask, wire.defaultGateway, wire.defaultFlags});
  } else if (magic == wifi::kJoinResultMagic) {
    HL_WifiJoinResult wire{};
    if (!hl_read_WifiJoinResult(data, size, &wire)) return false;
    wifi::join_result(wire.sequence, wire.result);
  } else if (magic == wifi::kP2pMagic) {
    HL_WifiP2p wire{};
    if (!hl_read_WifiP2p(data, size, &wire)) return false;
    wifi::P2pInfo info{};
    info.flags = wire.flags;
    info.ssid_len = wire.ssidLength;
    memcpy(info.ssid, wire.ssid, sizeof info.ssid);
    memcpy(info.passphrase, wire.passphrase, sizeof info.passphrase);
    memcpy(info.owner, wire.ownerMac, sizeof info.owner);
    memcpy(info.client, wire.clientMac, sizeof info.client);
    info.frequency = wire.frequency;
    info.peer_count = wire.peerCount;
    memcpy(info.ifname, wire.interfaceName, sizeof info.ifname);
    if (valid_wifi_p2p(info)) wifi::report_p2p(info);
  } else if (magic == wifi::kDiscoveryMagic) {
    HL_WifiDiscoveryHeader header{};
    size_t offset = hl_read_WifiDiscoveryHeader(data, size, &header);
    if (!offset) return false;
    std::vector<wifi::DiscoveryEntry> clean;
    clean.reserve(header.count);
    for (uint32_t i = 0; i < header.count; ++i) {
      HL_WifiDiscoveryEntry wire{};
      size_t consumed = hl_read_WifiDiscoveryEntry(data + offset, size - offset, &wire);
      if (!consumed) return false;
      offset += consumed;
      wifi::DiscoveryEntry entry{};
      memcpy(entry.host, wire.host, sizeof entry.host);
      memcpy(entry.name, wire.name, sizeof entry.name);
      memcpy(entry.type, wire.type, sizeof entry.type);
      entry.ipv4 = wire.ipv4;
      entry.port = wire.port;
      entry.reserved = wire.reserved;
      if (valid_discovery_entry(entry)) clean.push_back(entry);
    }
    wifi::report_discovery(header.sequence, clean.data(), clean.size());
  } else if (magic == wifi::kScanMagic || magic == wifi::kTimedScanMagic) {
    uint32_t sequence, count;
    size_t offset;
    if (magic == wifi::kTimedScanMagic) {
      HL_WifiTimedScanHeader header{};
      offset = hl_read_WifiTimedScanHeader(data, size, &header);
      sequence = header.sequence;
      count = header.count;
    } else {
      HL_WifiScanHeader header{};
      offset = hl_read_WifiScanHeader(data, size, &header);
      sequence = header.sequence;
      count = header.count;
    }
    if (!offset) return false;
    std::vector<wifi::ScanEntry> clean;
    clean.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
      wifi::ScanEntry entry{};
      size_t consumed;
      if (magic == wifi::kTimedScanMagic) {
        HL_WifiScanEntry wire{};
        consumed = hl_read_WifiScanEntry(data + offset, size - offset, &wire);
        if (!consumed) return false;
        entry = wifi_scan_entry(wire);
        wifi::set_scan_time(entry, wire.observedMicros, wire.sampledBootNanos, boot_ns, guest_ns);
      } else {
        HL_WifiLegacyScanEntry wire{};
        consumed = hl_read_WifiLegacyScanEntry(data + offset, size - offset, &wire);
        if (!consumed) return false;
        entry = wifi_scan_entry(wire);
      }
      offset += consumed;
      if (valid_wifi_scan_entry(entry)) clean.push_back(entry);
    }
    wifi::report_scans(sequence, clean.data(), clean.size());
  } else return false;
  return true;
}

struct WifiCmdWatchCtx {
  int wake_fd;
  uint32_t start_seq;
  std::atomic<bool>* stop_flag;
};

void* wifi_cmd_watch(void* arg) {
  auto* ctx = static_cast<WifiCmdWatchCtx*>(arg);
  const int wake = ctx->wake_fd;
  uint32_t seen = ctx->start_seq;
  std::atomic<bool>* stop = ctx->stop_flag;
  delete ctx;

  auto* gen = wifi::cmd_generation();
  if (!gen) return nullptr;
  while (!stop->load(std::memory_order_acquire)) {
    const uint32_t now = gen->load(std::memory_order_acquire);
    if (now != seen) {
      seen = now;
      const uint64_t one = 1;
      ssize_t w = write(wake, &one, sizeof one);
      if (w < 0 && errno == EBADF) break;
      continue;
    }
    shm::wait(gen, seen, -1);
  }
  return nullptr;
}

void run_wifi_client_session(int fd, int wake, uint32_t* cmd_cursor) {
  ILOG(kWifi, "wifi.client connected fd=%d\n", fd);
  wifi::set_client_connected(true);
  timeval tv{2, 0};
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

  auto flush_commands = [&]() -> bool {
    wifi::Command cmd{};
    uint32_t next_seq = *cmd_cursor;
    while (wifi::next_command(*cmd_cursor, &cmd, &next_seq)) {
      *cmd_cursor = next_seq;
      uint8_t bytes[HL_WIFI_COMMAND_MIN_BYTES];
      if (!encode_wifi_command(cmd, bytes, sizeof bytes) || !write_all(fd, bytes, sizeof bytes)) return false;
    }
    return true;
  };

  WifiFrameReader reader;

  if (!flush_commands()) {
    wifi::set_client_connected(false);
    return;
  }

  while (true) {
    pollfd fds[2] = {{fd, POLLIN, 0}, {wake, POLLIN, 0}};
    int nready = poll(fds, wake >= 0 ? 2 : 1, 1000);
    wifi::association_tick();
    if (nready < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (wake >= 0 && (fds[1].revents & POLLIN)) {
      uint64_t val = 0;
      while (read(wake, &val, sizeof val) > 0) {}
      if (!flush_commands()) break;
    }
    if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      bool closed = false;
      while (true) {
        ssize_t r = recv(fd, reader.destination(), reader.remaining(), MSG_DONTWAIT);
        if (r == 0) {
          closed = true;
          break;
        }
        if (r < 0) {
          if (errno == EINTR) continue;
          if (errno == EAGAIN || errno == EWOULDBLOCK) break;
          closed = true;
          break;
        }
        const auto result = reader.advance(static_cast<size_t>(r));
        if (result == WifiFrameReader::kInvalid) { closed = true; break; }
        if (result == WifiFrameReader::kMore) continue;
        uint64_t boot_ns = 0, guest_ns = 0;
        const uint32_t magic = static_cast<uint32_t>(hl_get_uint(reader.frame().data(), 4));
        if (magic == wifi::kTimedScanMagic) {
          timespec boot_now{};
          clock_gettime(CLOCK_BOOTTIME, &boot_now);
          boot_ns = uint64_t(boot_now.tv_sec) * 1000000000 + boot_now.tv_nsec;
          guest_ns = commpage::ticks_to_ns_saturating(commpage::absolute_time());
        }
        if (!apply_wifi_frame(reader.frame(), boot_ns, guest_ns)) { closed = true; break; }
        reader.reset();
      }
      if (closed) break;
    }
  }
  ILOG(kWifi, "wifi.client disconnected fd=%d\n", fd);
  wifi::set_client_connected(false);
}

void* wifi_main(void*) {
  const int ls = g_wifi_listener;
  const int wake = g_wifi_wake;
  const uid_t uid = getuid();
  uint32_t cmd_cursor = wifi::latest_command_seq();
  while (true) {
    pollfd fds[2] = {{ls, POLLIN, 0}, {wake, POLLIN, 0}};
    if (poll(fds, wake >= 0 ? 2 : 1, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (wake >= 0 && (fds[1].revents & POLLIN)) {
      uint64_t val = 0;
      while (read(wake, &val, sizeof val) > 0) {}
    }
    if (!(fds[0].revents & POLLIN)) continue;
    int fd;
    {
      std::lock_guard<std::mutex> hold(g_wifi_fds_lock);
      fd = accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
      if (fd < 0) {
        if (errno == EINTR || errno == EAGAIN) continue;
        break;
      }
      g_wifi_client = fd;
    }
    if (g_wifi_tcp_listener || peer_is_user(fd, uid))
      run_wifi_client_session(fd, wake, &cmd_cursor);
    std::lock_guard<std::mutex> hold(g_wifi_fds_lock);
    close(fd);
    g_wifi_client = -1;
  }
  g_wifi_stop.store(true, std::memory_order_release);
  wifi::wake_cmd_watchers();
  std::lock_guard<std::mutex> hold(g_wifi_fds_lock);
  if (ls >= 0) close(ls);
  if (wake >= 0) close(wake);
  g_wifi_listener = g_wifi_wake = -1;
  return nullptr;
}

}  // namespace

void serve_wifi_client(int fd) {
  int wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  std::atomic<bool> local_stop{false};
  uint32_t cursor = wifi::latest_command_seq();
  uint32_t start_gen = wifi::cmd_generation()
                           ? wifi::cmd_generation()->load(std::memory_order_acquire)
                           : 0;
  pthread_t wt{};
  bool have_wt = false;
  if (wake >= 0 && wifi::cmd_generation()) {
    auto* ctx = new WifiCmdWatchCtx{wake, start_gen, &local_stop};
    if (create_host_thread(&wt, nullptr, wifi_cmd_watch, ctx) == 0) have_wt = true;
    else delete ctx;
  }
  run_wifi_client_session(fd, wake, &cursor);
  local_stop.store(true, std::memory_order_release);
  wifi::wake_cmd_watchers();
  if (have_wt) pthread_join(wt, nullptr);
  if (wake >= 0) close(wake);
}

bool serve_wifi(const char* path) {
  wifi::set_socket_binding_path(path);
  const bool tcp = path && !strncmp(path, "tcp:", 4);
  int fd = tcp ? listen_tcp(atoi(path + 4), 1, "wifi") : listen_unix(path);
  if (fd < 0) {
    if (!tcp) logf("ikernel: wifi link: cannot listen on %s: errno %d", path, errno);
    return false;
  }
  g_wifi_tcp_listener = tcp;
  int wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (wake < 0) {
    logf("ikernel: wifi link: cannot create eventfd: errno %d", errno);
    close(fd);
    if (!tcp) unlink(path);
    return false;
  }
  g_wifi_stop.store(false, std::memory_order_release);
  uint32_t start_seq = wifi::cmd_generation()
                           ? wifi::cmd_generation()->load(std::memory_order_acquire)
                           : 0;
  g_wifi_listener = fd;
  g_wifi_wake = wake;

  pthread_t wt{};
  auto* ctx = new WifiCmdWatchCtx{wake, start_seq, &g_wifi_stop};
  int err = create_host_thread(&wt, nullptr, wifi_cmd_watch, ctx);
  if (err != 0) {
    delete ctx;
    logf("ikernel: wifi link: cannot start command watcher: errno %d", err);
    close(wake);
    close(fd);
    g_wifi_listener = g_wifi_wake = -1;
    if (!tcp) unlink(path);
    return false;
  }

  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  err = create_host_thread(&t, &attr, wifi_main, nullptr);
  pthread_attr_destroy(&attr);
  if (err != 0) {
    logf("ikernel: wifi link: cannot start listener: errno %d", err);
    g_wifi_stop.store(true, std::memory_order_release);
    wifi::wake_cmd_watchers();
    pthread_join(wt, nullptr);
    close(wake);
    close(fd);
    g_wifi_listener = g_wifi_wake = -1;
    if (!tcp) unlink(path);
    return false;
  }
  pthread_detach(wt);
  return true;
}

void wifi_before_fork() { g_wifi_fds_lock.lock(); }

void wifi_after_fork(bool child) {
  if (child) {
    close_fd(g_wifi_client);
    close_fd(g_wifi_listener);
    close_fd(g_wifi_wake);
  }
  g_wifi_fds_lock.unlock();
}

}  // namespace idroid::hostlink
