// SPDX-License-Identifier: GPL-3.0-or-later

// Clean-room host Wi-Fi bridge for en0:
// - Stores Android's live Wi-Fi snapshot in the shared memory arena.
// - Answers Apple80211 (SIOCGA80211 / SIOCSA80211) ioctls.
// - Delivers Darwin PF_SYSTEM (KEV_IEEE80211_CLASS / KEV_NETWORK_CLASS) events.
//
// Darwin ABI struct layouts and ioctl numbers follow XNU headers (sys/sockio.h,
// net/if.h, sys/kern_event.h) and observed iOS 27.2.1 (24B156) wifid/configd calls.
#include "wifi.h"
#include "network_route.h"
#include "path.h"
#include "ipc/descriptor.h"
#include "ipc/unix.h"
#include "ipc/transport.h"
#include <sys/stat.h>
#include <ctime>
#include <cstdio>

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <net/if.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <mutex>
#include <new>
#include <vector>

#include "darwin.h"
#include "log.h"
#include "shm.h"
#include "signals.h"
#include "threads.h"
#include "vm.h"

namespace idroid { extern char g_exe_path[1024]; }

namespace idroid::wifi {
namespace {

namespace d = idroid::darwin;
using trap::Sys;

template <typename T>
T* gp(uint64_t addr) { return reinterpret_cast<T*>(addr); }

// ---- Darwin kernel event constants (sys/kern_event.h, net/if_var.h, netinet/in_var.h) ----

constexpr uint32_t kKevVendorApple = 1;
constexpr uint32_t kKevClassNetwork = 1;
constexpr uint32_t kKevClassIeee80211 = 6;
constexpr uint32_t kKevSubclassInet = 1;
constexpr uint32_t kKevSubclassDl = 2;
constexpr uint32_t kKevSubclass80211 = 1;

constexpr uint32_t kKevInetNewAddr = 1;
constexpr uint32_t kKevInetAddrDeleted = 3;

constexpr uint32_t kKevDlLinkOff = 12;
constexpr uint32_t kKevDlLinkOn = 13;

// Apple80211 event codes (KEV_IEEE80211_CLASS, subclass 1).
constexpr uint32_t kEvtPowerChanged = 1;
constexpr uint32_t kEvtSsidChanged = 2;
constexpr uint32_t kEvtLinkChanged = 4;
constexpr uint32_t kEvtAssocDone = 9;
constexpr uint32_t kEvtScanDone = 10;

// Apple80211 channel flags.
constexpr uint32_t kChanFlag20MHz = 0x0002;
constexpr uint32_t kChanFlag2GHz = 0x0008;
constexpr uint32_t kChanFlag5GHz = 0x0010;
constexpr uint32_t kChanFlagActive = 0x0080;

struct KevHeader {
  uint32_t total_size;
  uint32_t vendor_code;
  uint32_t kev_class;
  uint32_t kev_subclass;
  uint32_t id;
  uint32_t event_code;
};
static_assert(sizeof(KevHeader) == 24);

// KEV_NETWORK_CLASS carries interface name ("en") and unit (0) separately; configd joins them.
struct NetEventData {
  uint32_t if_family;
  uint32_t if_unit;
  char if_name[16];
};
static_assert(sizeof(NetEventData) == 24);

// KEV_INET_SUBCLASS (struct kev_in_data): net..subnetmask in host order, addr/broadcast in network order.
struct InetEventData {
  uint32_t if_family;
  uint32_t if_unit;
  char if_name[16];
  uint32_t addr;
  uint32_t net;
  uint32_t netmask;
  uint32_t subnet;
  uint32_t subnetmask;
  uint32_t broadcast;
  uint32_t dst;
};
static_assert(sizeof(InetEventData) == 52);

struct LinkChangedData {
  uint8_t down;
  uint8_t pad0[3];
  int32_t rssi;
  uint16_t snr;
  uint16_t noise;
  uint8_t pad1[4];
  uint8_t involuntary;
  uint8_t pad2[3];
  uint32_t reason;
  uint32_t subreason;
  uint8_t pad3[4];
};
static_assert(sizeof(LinkChangedData) == 32);

struct A80211Req {
  char if_name[16];
  int32_t req_type;
  int32_t req_val;
  uint32_t req_len;
  uint64_t req_data;
};
static_assert(sizeof(A80211Req) == 40);

struct A80211Channel {
  uint32_t version;
  uint32_t channel;
  uint32_t flags;
};
static_assert(sizeof(A80211Channel) == 12);

// Shared arena state across all guest processes.
// Sized to hold 16-byte interface name + 0x21c-byte ASSOC_DONE payload (556 bytes).
constexpr size_t kMaxEventData = 600;
constexpr size_t kEventRingSize = 32;
constexpr size_t kCmdRingSize = 16;
constexpr size_t kMaxScanChannels = 64;

struct SharedEvent {
  uint32_t seq;
  uint32_t kev_class;
  uint32_t kev_subclass;
  uint32_t event_code;
  uint32_t data_len;
  uint8_t data[kMaxEventData];
};

// WlanLink publishes up to 32 WIF1 records followed by their 64-byte RSN slots.
struct Scan {
  uint8_t data[4096]{};
  unsigned count = 0;
  unsigned index = 0;
  time_t published = 0;

  void load(bool request) {
    count = index = 0;
    char file[path::kMax + 32];
    snprintf(file, sizeof file, "%s/../wlan-scan", path::root());
    int fd = open(file, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
      struct stat st{};
      if (!fstat(fd, &st) && st.st_size > 0 && st.st_size <= sizeof data && !(st.st_size % 128) &&
          time(nullptr) - st.st_mtime <= 18 && read(fd, data, st.st_size) == st.st_size) {
        count = st.st_size / 128;
        published = st.st_mtime;
      }
      close(fd);
    }
    if (request || count <= 1) {
      snprintf(file, sizeof file, "%s/../wlan-refresh", path::root());
      fd = open(file, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
      if (fd >= 0) close(fd);
    }
  }

  bool next(Report& row, uint8_t* rsn) {
    while (index < count && time(nullptr) - published <= 18) {
      const uint8_t* p = data + 64 * index++;
      if (memcmp(p, "WIF1", 4) || !p[5] || p[5] > 32) continue;
      auto word = [&](int offset) {
        uint32_t v;
        memcpy(&v, p + offset, sizeof v);
        return ntohl(v);
      };
      row.frequency = word(44);
      row.rssi = static_cast<int32_t>(word(48));
      if (row.frequency < 2412 || row.frequency > 5885 || row.rssi <= -127 || row.rssi >= 0) continue;
      row.ssid_len = p[5];
      memcpy(row.ssid, p + 6, row.ssid_len);
      memcpy(row.bssid, p + 38, 6);
      const auto security = word(60);
      row.security = security == 0 ? kSecOpen : security == 1 ? kSecWpa2Psk :
                     security == 2 ? kSecWpa3Sae : kSecUnknown;
      memcpy(rsn, p + 64 * count, 64);
      return true;
    }
    return false;
  }
};

bool is_wifid() {
  return !strcmp(g_exe_path, "/usr/sbin/wifid") || !strcmp(g_exe_path, "/usr/libexec/wifid");
}

// Only the host command sender supplies the Android passphrase for a binary PSK request.
char host_passphrase[64]{};
struct Shared {
  uint8_t profile_ssid[32]{};
  uint8_t profile_len = 0;
  shm::Lock lock;
  std::atomic<uint32_t> generation{0};
  std::atomic<uint32_t> event_seq{0};
  std::atomic<uint32_t> cmd_seq{0};
  std::atomic<uint32_t> cmd_wake_gen{0};
  bool enabled = false;
  bool client_connected = false;
  bool has_report = false;
  bool ap_active = false;
  Report report{};
  DefaultRoute primary{};
  char socket_binding_path[108]{};
  uint32_t mdns_seq = 0;
  struct Browse { char type[33]; unsigned users; } browsers[kCmdRingSize]{};
  uint32_t mdns_count = 0;
  DiscoveryEntry mdns[kMaxDiscoveryResults]{};
  bool has_p2p = false;
  P2pInfo p2p{};
  uint32_t effective_ipv4_addr = 0;
  uint32_t effective_ipv4_mask = 0;
  uint64_t last_scan_cmd_ms = 0;
  AssociationWait association_wait;
  ScanFlight scan_flight;
  BackgroundScanConfig background_scan;
  uint32_t other_scan_count = 0;
  uint32_t pno_bssid_scan_count = 0;
  uint32_t pno_ssid_scan_count = 0;
  uint32_t cached_scan_seconds = 0;
  uint32_t cached_scan_microseconds = 0;
  uint8_t pending_ssid[32]{};
  uint8_t pending_ssid_len = 0;
  uint8_t pending_security = 0;
  uint8_t pending_bssid[6]{};
  uint8_t pending_passphrase[64]{};
  uint8_t pending_passphrase_len = 0;
  bool has_latest_scans = false;
  uint32_t latest_scan_seq = 0;
  uint32_t latest_scan_count = 0;
  ScanEntry latest_scans[kMaxScanResults]{};
  bool has_active_scans = false;
  bool scan_enumerating = false;
  bool scan_results_pending = false;
  bool scan_waiting_host = false;
  uint32_t active_scan_count = 0;
  uint32_t scan_index = 0;
  Scan scan;
  bool current_pending = true;
  uint32_t scan_channel_count = 0;
  uint32_t scan_channels[kMaxScanChannels]{};
  ScanEntry active_scans[kMaxScanResults]{};
  Command cmds[kCmdRingSize]{};
  SharedEvent events[kEventRingSize]{};
};

Shared* g_shared = nullptr;

// Per-process PF_SYSTEM SYSPROTO_EVENT sockets.
struct KevSocket {
  int guest_fd;
  int write_fd;
  uint32_t vendor;
  uint32_t kev_class;
  uint32_t kev_subclass;
  bool filtered;
};

std::mutex g_kev_lock;
std::vector<KevSocket> g_kev_sockets;
struct RouteListener {
  std::vector<int> descriptors;
  int protocol;
  uint32_t start;
};
std::vector<RouteListener> g_route_listeners;
bool g_kev_watching = false;
uint32_t g_kev_id_counter = 1;

uint32_t freq_to_channel(uint32_t freq) {
  if (freq == 2484) return 14;
  if (freq >= 2412 && freq <= 2472) return (freq - 2407) / 5;
  if (freq >= 5180 && freq <= 5885) return (freq - 5000) / 5;
  if (freq >= 5955 && freq <= 7115) return (freq - 5950) / 5;
  return 36;
}

A80211Channel make_channel(uint32_t freq) {
  A80211Channel ch{};
  ch.version = 1;
  ch.channel = freq_to_channel(freq);
  if (freq >= 2400 && freq < 3000)
    ch.flags = kChanFlag2GHz | kChanFlag20MHz | kChanFlagActive;
  else
    ch.flags = kChanFlag5GHz | kChanFlag20MHz | kChanFlagActive;
  return ch;
}

bool give_guest(const A80211Req& req, const void* src, size_t n) {
  if (!req.req_data || req.req_len == 0) return true;
  size_t copy = std::min<size_t>(req.req_len, n);
  if (!vm::range_in_guest(req.req_data, req.req_len)) return false;
  memset(gp<void>(req.req_data), 0, req.req_len);
  memcpy(gp<void>(req.req_data), src, copy);
  return true;
}

Report default_fallback_report() {
  Report r{};
  r.powered = 1;
  r.associated = 0;
  r.rssi = -55;
  r.frequency = 5180;
  r.link_speed = 866;
  static constexpr char kDefaultSsid[] = "Android Wi-Fi";
  r.ssid_len = sizeof(kDefaultSsid) - 1;
  memcpy(r.ssid, kDefaultSsid, r.ssid_len);
  static constexpr uint8_t kDefaultBssid[6] = {0x02, 0xd2, 0x7a, 0x00, 0x00, 0x02};
  memcpy(r.bssid, kDefaultBssid, 6);
  return r;
}

Report effective_report_locked() {
  if (!g_shared->has_report) return default_fallback_report();
  return g_shared->report;
}

uint32_t enqueue_command_locked(CommandOp op, uint32_t arg = 0) {
  uint32_t seq = g_shared->cmd_seq.load(std::memory_order_relaxed) + 1;
  if (seq == 0) seq = 1;
  Command& slot = g_shared->cmds[seq % kCmdRingSize];
  memset(&slot, 0, sizeof slot);
  slot.magic = kCommandMagic;
  slot.seq = seq;
  slot.op = op;
  slot.arg = arg;
  g_shared->cmd_seq.store(seq, std::memory_order_release);
  g_shared->cmd_wake_gen.fetch_add(1, std::memory_order_release);
  return seq;
}

uint32_t enqueue_join_locked() {
  uint32_t seq = g_shared->cmd_seq.load(std::memory_order_relaxed) + 1;
  if (seq == 0) seq = 1;
  Command& slot = g_shared->cmds[seq % kCmdRingSize];
  memset(&slot, 0, sizeof slot);
  slot.magic = kCommandMagic;
  slot.seq = seq;
  slot.op = kCmdJoin;
  // Prefer the observed channel of this AP; ambiguous SSIDs need a BSSID.
  uint32_t frequency = 0;
  bool ambiguous = false;
  const uint8_t zero_bssid[6]{};
  const bool locked = memcmp(g_shared->pending_bssid, zero_bssid, 6) != 0;
  for (uint32_t i = 0; i < g_shared->latest_scan_count; ++i) {
    const auto& scan = g_shared->latest_scans[i];
    if (scan.ssid_len != g_shared->pending_ssid_len ||
        memcmp(scan.ssid, g_shared->pending_ssid, scan.ssid_len) ||
        (locked && memcmp(scan.bssid, g_shared->pending_bssid, 6))) continue;
    if (frequency && frequency != scan.frequency) ambiguous = true;
    frequency = scan.frequency;
  }
  slot.arg = ambiguous ? 0 : frequency;
  slot.ssid_len = g_shared->pending_ssid_len;
  slot.security = g_shared->pending_security;
  memcpy(slot.bssid, g_shared->pending_bssid, 6);
  slot.passphrase_len = g_shared->pending_passphrase_len;
  memcpy(slot.ssid, g_shared->pending_ssid, g_shared->pending_ssid_len);
  memcpy(slot.passphrase, g_shared->pending_passphrase, g_shared->pending_passphrase_len);
  g_shared->cmd_seq.store(seq, std::memory_order_release);
  g_shared->cmd_wake_gen.fetch_add(1, std::memory_order_release);
  return seq;
}

void complete_association_locked();

bool copy_guest_string(const A80211Req& req, uint8_t* dst, uint8_t* len, uint8_t cap) {
  if (!req.req_data || !req.req_len || req.req_len > cap) return false;
  if (!vm::range_in_guest(req.req_data, req.req_len)) return false;
  uint8_t tmp[64]{};
  memcpy(tmp, gp<void>(req.req_data), req.req_len);
  uint32_t n = req.req_len;
  while (n > 0 && tmp[n - 1] == 0) --n;
  if (n == 0 || n > cap) return false;
  memset(dst, 0, cap);
  memcpy(dst, tmp, n);
  *len = static_cast<uint8_t>(n);
  return true;
}


void push_shared_event_locked(uint32_t kev_class, uint32_t kev_subclass, uint32_t code,
                              const void* payload, uint32_t payload_len) {
  uint32_t seq = g_shared->event_seq.load(std::memory_order_relaxed) + 1;
  SharedEvent& slot = g_shared->events[seq % kEventRingSize];
  slot.seq = seq;
  slot.kev_class = kev_class;
  slot.kev_subclass = kev_subclass;
  slot.event_code = code;
  slot.data_len = std::min<uint32_t>(payload_len, sizeof slot.data);
  if (slot.data_len && payload) memcpy(slot.data, payload, slot.data_len);
  g_shared->event_seq.store(seq, std::memory_order_release);
}

void push_80211_event_locked(uint32_t code, const void* extra = nullptr, uint32_t extra_len = 0) {
  uint8_t buf[kMaxEventData] = {};
  memcpy(buf, "en0", 4);
  uint32_t n = 16;
  if (extra && extra_len) {
    uint32_t copy = std::min<uint32_t>(extra_len, sizeof(buf) - n);
    memcpy(buf + n, extra, copy);
    n += copy;
  }
  push_shared_event_locked(kKevClassIeee80211, kKevSubclass80211, code, buf, n);
}

// ASSOC_DONE (event 9): 0x21c-byte payload after 16-byte "en0" name; result at 0x214, given flag at 0x218.
void push_assoc_done_locked(int32_t result) {
  uint8_t b[0x21c] = {};
  const uint32_t given = 1;
  memcpy(b + 0x214, &result, 4);
  memcpy(b + 0x218, &given, 4);
  push_80211_event_locked(kEvtAssocDone, b, sizeof b);
}

void push_dl_event_locked(uint32_t code) {
  NetEventData d{};
  d.if_family = 2;  // IFNET_FAMILY_ETHERNET
  d.if_unit = 0;
  memcpy(d.if_name, "en", 3);
  push_shared_event_locked(kKevClassNetwork, kKevSubclassDl, code, &d, sizeof d);
}

void push_inet_event_locked(uint32_t code, uint32_t addr, uint32_t mask) {
  if (!addr) return;
  const uint32_t m = mask ? mask : htonl(0xffffff00u);
  const uint32_t a_h = ntohl(addr);
  const uint32_t m_h = ntohl(m);
  InetEventData d{};
  d.if_family = 2;
  d.if_unit = 0;
  memcpy(d.if_name, "en", 3);
  d.addr = addr;
  d.net = a_h & m_h;
  d.netmask = m_h;
  d.subnet = a_h & m_h;
  d.subnetmask = m_h;
  d.broadcast = addr | ~m;
  d.dst = 0;
  push_shared_event_locked(kKevClassNetwork, kKevSubclassInet, code, &d, sizeof d);
}

// Route messages use their Darwin header directly. Both socket families
// consume the same ordered stream of changes from the shared arena.
void emit_route_locked(const void* data, uint32_t size) {
  push_shared_event_locked(0, 0, 0, data, size);
}

void deliver_event_to_local_sockets(const SharedEvent& ev) {
  if (ev.kev_class == 0) {
    std::lock_guard<std::mutex> hold(g_kev_lock);
    for (const auto& listener : g_route_listeners) {
      if (ev.seq <= listener.start) continue;
      if (ev.data[3] != 0x0e && listener.protocol && listener.protocol != 2) continue;
      send(listener.descriptors.front(), ev.data, ev.data_len, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
    return;
  }
  uint8_t pkt[sizeof(KevHeader) + sizeof(ev.data)] = {};
  KevHeader hdr{};
  hdr.total_size = sizeof(KevHeader) + ev.data_len;
  hdr.vendor_code = kKevVendorApple;
  hdr.kev_class = ev.kev_class;
  hdr.kev_subclass = ev.kev_subclass;
  hdr.id = g_kev_id_counter++;
  hdr.event_code = ev.event_code;
  memcpy(pkt, &hdr, sizeof hdr);
  if (ev.data_len) memcpy(pkt + sizeof hdr, ev.data, ev.data_len);

  std::lock_guard<std::mutex> hold(g_kev_lock);
  for (const auto& s : g_kev_sockets) {
    if (!s.filtered) continue;
    if (s.vendor != 0 && s.vendor != hdr.vendor_code) continue;
    if (s.kev_class != 0 && s.kev_class != hdr.kev_class) continue;
    if (s.kev_subclass != 0 && s.kev_subclass != hdr.kev_subclass) continue;
    send(s.write_fd, pkt, hdr.total_size, MSG_DONTWAIT | MSG_NOSIGNAL);
  }
}

void* kev_watch_main(void* arg) {
  uint32_t seen = static_cast<uint32_t>(reinterpret_cast<uintptr_t>(arg));
  while (true) {
    shm::wait(&g_shared->event_seq, seen, -1);
    uint32_t now = g_shared->event_seq.load(std::memory_order_acquire);
    if (now == seen) continue;
    if (now - seen > kEventRingSize) seen = now - kEventRingSize;
    while (seen < now) {
      ++seen;
      SharedEvent copy{};
      {
        shm::Hold hold(g_shared->lock);
        copy = g_shared->events[seen % kEventRingSize];
      }
      if (copy.seq == seen) deliver_event_to_local_sockets(copy);
    }
  }
}

void ensure_kev_watcher_locked() {
  if (g_kev_watching || !g_shared) return;
  pthread_t t;
  uint32_t start = g_shared->event_seq.load(std::memory_order_acquire);
  if (create_host_thread(&t, nullptr, kev_watch_main,
                         reinterpret_cast<void*>(static_cast<uintptr_t>(start))) == 0) {
    pthread_detach(t);
    g_kev_watching = true;
  }
}

// Builds minimal IEEE 802.11 Information Elements (SSID + Supported Rates + optional RSN)
// when real ScanResult InformationElements are unavailable.
size_t build_ies(const uint8_t* ssid, uint8_t ssid_len, uint8_t security, uint8_t* dst, size_t cap) {
  size_t pos = 0;
  auto push_ie = [&](uint8_t id, const void* data, uint8_t len) {
    if (pos + 2 + len > cap) return;
    dst[pos++] = id;
    dst[pos++] = len;
    if (len) memcpy(dst + pos, data, len);
    pos += len;
  };
  uint8_t slen = std::min<uint8_t>(ssid_len, 32);
  push_ie(0, ssid, slen);
  static constexpr uint8_t kRates[] = {0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24};
  push_ie(1, kRates, sizeof kRates);
  static constexpr uint8_t kExtRates[] = {0x30, 0x48, 0x60, 0x6c};
  push_ie(50, kExtRates, sizeof kExtRates);
  if (security == kSecWpa2Psk || security == kSecWpa3Sae || security == kSecEap) {
    const uint8_t akm = (security == kSecWpa3Sae) ? 0x08 : (security == kSecEap ? 0x01 : 0x02);
    const uint8_t rsn_cap_lo = (security == kSecWpa3Sae) ? 0xc0 : 0x00;  // MFPC | MFPR for SAE
    const uint8_t rsn[] = {
        0x01, 0x00,              // version 1
        0x00, 0x0f, 0xac, 0x04,  // group cipher: CCMP
        0x01, 0x00,              // pairwise count: 1
        0x00, 0x0f, 0xac, 0x04,  // pairwise cipher: CCMP
        0x01, 0x00,              // AKM count: 1
        0x00, 0x0f, 0xac, akm,   // AKM: 802.1X (1), PSK (2), or SAE (8)
        rsn_cap_lo, 0x00,        // RSN capabilities
    };
    push_ie(48, rsn, sizeof rsn);
  }
  return pos;
}

// Builds the minimal IEs used by the WlanLink file scan, preserving its RSN IE.
size_t build_wlan_ies(const Report& r, uint8_t* dst, size_t cap, const uint8_t* beacon) {
  size_t pos = 0;
  auto push_ie = [&](uint8_t id, const void* data, uint8_t len) {
    if (pos + 2 + len > cap) return;
    dst[pos++] = id;
    dst[pos++] = len;
    if (len) memcpy(dst + pos, data, len);
    pos += len;
  };
  uint8_t slen = static_cast<uint8_t>(std::min<uint32_t>(r.ssid_len, 32));
  push_ie(0, r.ssid, slen);
  static constexpr uint8_t kRates[] = {0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24};
  push_ie(1, kRates, sizeof kRates);
  static constexpr uint8_t kExtRates[] = {0x30, 0x48, 0x60, 0x6c};
  push_ie(50, kExtRates, sizeof kExtRates);
  if (beacon && beacon[0] == 48 && beacon[1] >= 2 && beacon[1] <= 62) {
    push_ie(48, beacon + 2, beacon[1]);
  } else if (r.security == kSecWpa2Psk || r.security == kSecWpa3Sae || r.security == kSecEap) {
    const uint8_t akm = (r.security == kSecWpa3Sae) ? 0x08 : (r.security == kSecEap ? 0x01 : 0x02);
    const uint8_t rsn_cap_lo = (r.security == kSecWpa3Sae) ? 0xc0 : 0x00;  // MFPC | MFPR for SAE
    const uint8_t rsn[] = {
        0x01, 0x00,              // version 1
        0x00, 0x0f, 0xac, 0x04,  // group cipher: CCMP
        0x01, 0x00,              // one pairwise cipher suite
        0x00, 0x0f, 0xac, 0x04,  // pairwise cipher: CCMP
        0x01, 0x00,              // one AKM suite
        0x00, 0x0f, 0xac, akm,   // AKM
        rsn_cap_lo, 0x00,        // RSN capabilities
    };
    push_ie(48, rsn, sizeof rsn);
  }
  return pos;
}

bool raw_ies_contain_id(const uint8_t* ies, size_t len, uint8_t want_id) {
  size_t pos = 0;
  while (pos + 2 <= len) {
    uint8_t id = ies[pos];
    uint8_t elen = ies[pos + 1];
    if (pos + 2 + elen > len) break;
    if (id == want_id) return true;
    pos += 2 + elen;
  }
  return false;
}

// Copies validated raw 802.11 Information Elements into dst (prepending IE 0 SSID if absent).
size_t copy_raw_ies(const ScanEntry& e, uint8_t* dst, size_t cap) {
  const size_t src_len = std::min<size_t>(e.ie_len, sizeof e.ies);
  if (src_len == 0) return build_ies(e.ssid, e.ssid_len, e.security, dst, cap);

  size_t pos = 0;
  uint8_t slen = std::min<uint8_t>(e.ssid_len, 32);
  if (!raw_ies_contain_id(e.ies, src_len, 0) && pos + 2 + slen <= cap) {
    dst[pos++] = 0;
    dst[pos++] = slen;
    if (slen) memcpy(dst + pos, e.ssid, slen);
    pos += slen;
  }

  size_t in = 0;
  while (in + 2 <= src_len) {
    uint8_t elen = e.ies[in + 1];
    if (in + 2 + elen > src_len) break;
    if (pos + 2 + elen <= cap) {
      memcpy(dst + pos, e.ies + in, 2 + elen);
      pos += 2 + elen;
    }
    in += 2 + elen;
  }
  if (pos == 0) return build_ies(e.ssid, e.ssid_len, e.security, dst, cap);
  return pos;
}

// Fills apple80211_scan_result (iOS 27.2.1 2280-byte layout: elements_length at +0x8a,
// elements data starting at +0x8c).
Sys fill_scan_entry(const A80211Req& req, const ScanEntry& e) {
  if (!req.req_data || req.req_len < 0x90) return Sys::fail(d::EINVAL_);
  if (!vm::range_in_guest(req.req_data, req.req_len)) return Sys::fail(d::EFAULT_);

  std::vector<uint8_t> buf(req.req_len, 0);
  uint16_t caller_ie_room = 0;
  memcpy(&caller_ie_room, gp<uint8_t>(req.req_data) + 0x8a, 2);
  size_t max_ie = req.req_len > 0x8c ? std::min<size_t>(req.req_len - 0x8c, 1024) : 0;
  if (caller_ie_room > 0 && caller_ie_room < max_ie) max_ie = caller_ie_room;

  uint32_t ver = 1;
  A80211Channel ch = make_channel(e.frequency);
  uint16_t noise_known = 1;
  int16_t noise = -95;
  int16_t rssi = static_cast<int16_t>(std::clamp(e.rssi, -100, -20));
  int16_t snr = static_cast<int16_t>(std::max(0, rssi - noise));
  uint16_t beacon_iv = 100;
  // ESS | ShortPreamble | ShortSlot, plus Privacy (0x0010) only when protected.
  const bool protected_net = e.security >= kSecWep;
  uint16_t cap = e.capability ? e.capability : static_cast<uint16_t>(protected_net ? 0x0431 : 0x0421);
  if (protected_net) cap |= 0x0010;
  else cap &= static_cast<uint16_t>(~0x0010u);
  uint8_t rate_count = 12;
  static constexpr uint32_t kRates[12] = {1, 2, 5, 11, 6, 9, 12, 18, 24, 36, 48, 54};
  uint8_t slen = std::min<uint8_t>(e.ssid_len, 32);

  memcpy(buf.data() + 0x00, &ver, 4);
  memcpy(buf.data() + 0x04, &ch, sizeof ch);
  memcpy(buf.data() + 0x10, &noise_known, 2);
  memcpy(buf.data() + 0x12, &noise, 2);
  memcpy(buf.data() + 0x14, &snr, 2);
  memcpy(buf.data() + 0x16, &rssi, 2);
  memcpy(buf.data() + 0x18, &beacon_iv, 2);
  memcpy(buf.data() + 0x1a, &cap, 2);
  memcpy(buf.data() + 0x1c, e.bssid, 6);
  buf[0x22] = rate_count;
  memcpy(buf.data() + 0x24, kRates, sizeof kRates);
  buf[0x60] = slen;
  if (slen) memcpy(buf.data() + 0x61, e.ssid, slen);
  timespec boot_now{};
  clock_gettime(CLOCK_BOOTTIME, &boot_now);
  const uint32_t age_ms = scan_age_ms(e, uint64_t(boot_now.tv_sec) * 1000000000 + boot_now.tv_nsec);
  memcpy(buf.data() + 0x84, &age_ms, sizeof age_ms);
  if (buf.size() >= 0x8d8)
    memcpy(buf.data() + 0x8d0, &e.guest_timestamp_ns, sizeof e.guest_timestamp_ns);
  size_t ie_len = max_ie ? copy_raw_ies(e, buf.data() + 0x8c, max_ie) : 0;
  uint16_t ie_len16 = static_cast<uint16_t>(ie_len);
  memcpy(buf.data() + 0x8a, &ie_len16, 2);

  memcpy(gp<void>(req.req_data), buf.data(), buf.size());
  return Sys::ok();
}

Sys fill_scan_result_from_report(const A80211Req& req, const Report& r) {
  ScanEntry e{};
  e.rssi = r.rssi;
  e.frequency = r.frequency;
  e.security = r.security;
  e.ssid_len = static_cast<uint8_t>(std::min<uint32_t>(r.ssid_len, 32));
  if (e.ssid_len) memcpy(e.ssid, r.ssid, e.ssid_len);
  memcpy(e.bssid, r.bssid, 6);
  // Look up matching AP in latest scan table to preserve real beacon IEs on CURRENT_NETWORK (103).
  // Prefer an exact BSSID match across the whole table; only fall back to an unambiguous SSID
  // match when the associated BSSID is all-zero (unknown).
  if (g_shared) {
    shm::Hold hold(g_shared->lock);
    if (g_shared->has_latest_scans) {
      static constexpr uint8_t kZeroBssid[6] = {};
      const bool have_bssid = memcmp(r.bssid, kZeroBssid, 6) != 0;
      const ScanEntry* matched = nullptr;
      if (have_bssid) {
        for (uint32_t i = 0; i < g_shared->latest_scan_count; ++i) {
          const ScanEntry& cand = g_shared->latest_scans[i];
          if (memcmp(cand.bssid, r.bssid, 6) == 0) {
            matched = &cand;
            break;
          }
        }
      } else if (e.ssid_len > 0) {
        int ssid_matches = 0;
        for (uint32_t i = 0; i < g_shared->latest_scan_count; ++i) {
          const ScanEntry& cand = g_shared->latest_scans[i];
          if (cand.ssid_len == e.ssid_len && memcmp(cand.ssid, e.ssid, e.ssid_len) == 0) {
            matched = &cand;
            if (++ssid_matches > 1) {
              matched = nullptr;
              break;
            }
          }
        }
      }
      if (matched) {
        static bool logged = false;
        if (!logged) {
          ILOG(kWifi, "wifi.current real_ies request_type=%u bytes=%u\n", req.req_type, matched->ie_len);
          logged = true;
        }
        e.observed_boot_ns = matched->observed_boot_ns;
        e.guest_timestamp_ns = matched->guest_timestamp_ns;
        e.capability = matched->capability;
        e.ie_len = matched->ie_len;
        memcpy(e.ies, matched->ies, std::min<size_t>(matched->ie_len, sizeof e.ies));
      }
    }
  }
  return fill_scan_entry(req, e);
}

Sys fill_wlan_scan(const A80211Req& req, const Report& r, const uint8_t* rsn) {
  ScanEntry e{};
  e.rssi = r.rssi;
  e.frequency = r.frequency;
  e.security = r.security;
  e.ssid_len = static_cast<uint8_t>(std::min<uint32_t>(r.ssid_len, 32));
  memcpy(e.ssid, r.ssid, e.ssid_len);
  memcpy(e.bssid, r.bssid, 6);
  const bool protected_net = r.security >= kSecWep || (rsn && rsn[0] == 48);
  e.capability = protected_net ? 0x0431 : 0x0421;
  e.ie_len = static_cast<uint16_t>(build_wlan_ies(r, e.ies, sizeof e.ies, rsn));
  return fill_scan_entry(req, e);
}

static constexpr uint16_t kSupportedFreqs[] = {
    2412, 2417, 2422, 2427, 2432, 2437, 2442, 2447, 2452, 2457, 2462, 2467, 2472,
    5180, 5200, 5220, 5240, 5260, 5280, 5300, 5320,
    5500, 5520, 5540, 5560, 5580, 5600, 5620, 5640, 5660, 5680, 5700,
    5745, 5765, 5785, 5805, 5825,
};
constexpr size_t kNumSupportedFreqs = sizeof(kSupportedFreqs) / sizeof(kSupportedFreqs[0]);

bool channel_matches_scan_locked(uint32_t ch) {
  if (g_shared->scan_channel_count == 0) return true;
  for (uint32_t i = 0; i < g_shared->scan_channel_count; ++i)
    if (g_shared->scan_channels[i] == ch) return true;
  return false;
}

uint64_t scan_clock_ms() {
  return static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::steady_clock::now().time_since_epoch()).count());
}

void start_host_scan_locked(bool foreground) {
  g_shared->scan_flight.start(foreground);
  g_shared->last_scan_cmd_ms = scan_clock_ms();
  g_shared->scan_flight.sequence = enqueue_command_locked(kCmdScan);
}

Sys handle_get_a80211(uint64_t arg, A80211Req& req) {
  Report r{};
  current(&r);
  bool assoc = (r.powered != 0 && r.associated != 0);

  switch (req.req_type) {
    case 115: {  // RADIO_STATS: instant and cached 32-bit counters, not a channel table.
      if (req.req_len != 2568) return Sys::fail(d::EINVAL_);
      uint8_t stats[2568]{};
      auto stamp = std::chrono::duration_cast<std::chrono::microseconds>(
          std::chrono::system_clock::now().time_since_epoch()).count();
      uint32_t seconds = static_cast<uint32_t>(stamp / 1000000);
      uint32_t micros = static_cast<uint32_t>(stamp % 1000000);
      memcpy(stats, &seconds, 4);
      memcpy(stats + 0x1f8, &micros, 4);
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        for (size_t base : {size_t{0}, size_t{0x360}}) {
          memcpy(stats + base + 0x74, &g_shared->other_scan_count, 4);
          memcpy(stats + base + 0x64, &g_shared->pno_bssid_scan_count, 4);
          memcpy(stats + base + 0x6c, &g_shared->pno_ssid_scan_count, 4);
        }
        memcpy(stats + 0x360, &g_shared->cached_scan_seconds, 4);
        memcpy(stats + 0x360 + 0x1f8, &g_shared->cached_scan_microseconds, 4);
      }
      // Neither scan request ABI identifies a user-initiated scan. User count/time stay zero.
      ILOG(kWifi, "wifi.radio_stats len=%u", req.req_len);
      return give_guest(req, stats, sizeof stats) ? Sys::ok() : Sys::fail(d::EFAULT_);
    }
    case 12: {  // CARD_CAPABILITIES: raw bitmask bytes (no version prefix)
      uint8_t bits[32] = {};
      // AES(2), AES_CCM(3), PMGT(6), SHPREAMBLE(9), SHSLOT(10), WPA2(14), WME(17), SGI20(19), SGI40(20).
      static constexpr uint8_t kCaps[] = {2, 3, 6, 9, 10, 14, 17, 19, 20};
      for (uint8_t bit : kCaps) bits[bit / 8] |= static_cast<uint8_t>(1u << (bit % 8));
      if (!give_guest(req, bits, sizeof bits)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 19: {  // POWER
      struct { uint32_t version, num_radios, state[4]; } ans = {1, 1, {r.powered ? 1u : 0u, 0, 0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 15: {  // OP_MODE: station (APPLE80211_M_STA = 1) or AP (hostap/IBSS)
      bool is_ap = false;
      {
        shm::Hold hold(g_shared->lock);
        is_ap = g_shared && g_shared->ap_active;
      }
      req.req_val = is_ap ? 3 : 1;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    }
    case 5:   // POWERSAVE
    case 18:  // INT_MIT
    case 96:  // VIRTUAL_IF_ROLE (0 = primary infrastructure interface)
      req.req_val = 0;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 97: {  // VIRTUAL_IF_PARENT
      char parent[16] = "en0";
      if (!give_guest(req, parent, sizeof parent)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 7:  // TXPOWER (dBm)
      req.req_val = 20;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 8:  // RATE (Mbps)
      req.req_val = assoc ? static_cast<int32_t>(r.link_speed ? r.link_speed : 866) : 0;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 13: {  // STATE: 4=RUN, 0=INIT; also fill {version=1, state} when req_data is given
      int32_t st = assoc ? 4 : 0;
      req.req_val = st;
      memcpy(gp<void>(arg), &req, sizeof req);
      if (req.req_data && req.req_len >= 8) {
        int32_t ans[2] = {1, st};
        if (!give_guest(req, ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      }
      return Sys::ok();
    }
    case 14: {  // PHY_MODE
      uint32_t active = r.frequency < 4000 ? 0x10u : 0x80u;  // 11n / 11ac
      struct { uint32_t version, supported, active; } ans = {1, 0x1ffu, assoc ? active : 0u};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 21:  // ASSOCIATE_RESULT: 1=success, 2=failure
      req.req_val = assoc ? 1 : 2;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        const auto& wait = g_shared->association_wait;
        if (wait.active || wait.result) req.req_val = wait.result;
      }
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 28:  // LOCALE (1 = FCC/US)
      req.req_val = 1;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 39:  // TX_NSS
      req.req_val = 2;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 43:  // DRIVER_VERSION
    case 44: {  // HARDWARE_VERSION
      char ver[256] = "iDroid Android Wi-Fi Bridge";
      if (!give_guest(req, ver, sizeof ver)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 50:   // COUNTRY_CODE
    case 51: { // COUNTRY_CODE (short form, 3 bytes)
      char cc[4] = "US";
      if (!give_guest(req, cc, 3)) return Sys::fail(d::EFAULT_);
      req.req_len = 2;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    }
    case 57:  // WOW_PARAMETERS / WoW state
      req.req_val = 0;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    case 106: {  // RSSI_BOUNDS: {version=1, min, max, threshold}
      int32_t ans[4] = {1, -100, -20, -80};
      if (!give_guest(req, ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 207: {  // CHANNELS_INFO (10016 bytes)
      constexpr size_t kInfoSize = 10016;
      if (req.req_len < kInfoSize) return Sys::fail(d::EINVAL_);
      std::vector<uint8_t> buf(kInfoSize, 0);
      uint16_t count = static_cast<uint16_t>(kNumSupportedFreqs);
      memcpy(buf.data() + 12, &count, 2);
      for (size_t i = 0; i < kNumSupportedFreqs; ++i) {
        A80211Channel ch = make_channel(kSupportedFreqs[i]);
        buf[0x32e + i] = static_cast<uint8_t>(ch.channel);
        memcpy(buf.data() + 0x12d0 + i * 4, &ch.flags, 4);
      }
      if (!give_guest(req, buf.data(), buf.size())) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 27:    // SUPPORTED_CHANNELS
    case 254: { // SUPPORTED_CHANNELS_EXT
      std::vector<uint8_t> buf(std::max<size_t>(req.req_len, 8 + kNumSupportedFreqs * sizeof(A80211Channel)), 0);
      uint32_t ver = 1;
      uint32_t count = static_cast<uint32_t>(kNumSupportedFreqs);
      memcpy(buf.data() + 0, &ver, 4);
      memcpy(buf.data() + 4, &count, 4);
      for (size_t i = 0; i < kNumSupportedFreqs; ++i) {
        A80211Channel ch = make_channel(kSupportedFreqs[i]);
        memcpy(buf.data() + 8 + i * sizeof(A80211Channel), &ch, sizeof ch);
      }
      if (!give_guest(req, buf.data(), buf.size())) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 1: {  // SSID
      if (!assoc || r.ssid_len == 0) return Sys::fail(d::ENXIO_);
      uint32_t slen = std::min<uint32_t>(r.ssid_len, 32);
      if (!give_guest(req, r.ssid, slen)) return Sys::fail(d::EFAULT_);
      req.req_len = slen;
      memcpy(gp<void>(arg), &req, sizeof req);
      return Sys::ok();
    }
    case 2: {  // AUTH_TYPE: lower OPEN (1), upper matched to host-reported security
      if (!assoc) return Sys::fail(d::ENXIO_);
      uint32_t upper = 0;  // APPLE80211_AUTHTYPE_UPPER_NONE
      if (r.security == kSecWpa2Psk) upper = 8;        // WPA2-PSK
      else if (r.security == kSecWpa3Sae) upper = 64;  // WPA3-SAE
      else if (r.security == kSecEap) upper = 4;       // WPA2-Enterprise
      struct { uint32_t version, lower, upper, extended; } ans = {1, 1, upper, 0};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 4: {  // CHANNEL
      if (!assoc) return Sys::fail(d::ENXIO_);
      struct { uint32_t version; A80211Channel ch; } ans = {1, make_channel(r.frequency)};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 9: {  // BSSID
      if (!assoc) return Sys::fail(d::ENXIO_);
      if (!give_guest(req, r.bssid, 6)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 16: {  // RSSI (52 bytes on iOS 27; first 44 bytes match classic layout)
      if (!assoc) return Sys::fail(d::ENXIO_);
      int32_t v = std::clamp(r.rssi, -100, -20);
      struct {
        uint32_t version, num_radios, unit;
        int32_t rssi[4], aggregate, rssi_ext[4], aggregate_ext;
        int32_t extra[2];
      } ans = {1, 1, 0 /* APPLE80211_UNIT_DBM */, {v, 0, 0, 0}, v, {v, 0, 0, 0}, v, {0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 17: {  // NOISE (52 bytes on iOS 27; first 44 bytes match classic layout)
      if (!assoc) return Sys::fail(d::ENXIO_);
      int32_t v = -95;
      struct {
        uint32_t version, num_radios, unit;
        int32_t noise[4], aggregate, noise_ext[4], aggregate_ext;
        int32_t extra[2];
      } ans = {1, 1, 0 /* APPLE80211_UNIT_DBM */, {v, 0, 0, 0}, v, {v, 0, 0, 0}, v, {0, 0}};
      if (!give_guest(req, &ans, sizeof ans)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    case 390:  // 24B156 CoreWiFi UI scan cache, independent of SCAN_REQ.
    case 11: {  // SCAN_RESULT: iterate real scan table if populated, else current network / WlanLink file scan
      const bool cache = req.req_type == 390;
      const bool daemon = is_wifid();
      if (cache && !daemon) {
        if (g_shared) {
          shm::Hold hold(g_shared->lock);
          g_shared->scan_enumerating = false;
        }
        return Sys::fail(d::EACCES_);
      }
      if (!g_shared || !r.powered) {
        if (g_shared) {
          shm::Hold hold(g_shared->lock);
          g_shared->scan_enumerating = false;
        }
        return Sys::fail(cache ? d::ENOENT_ : d::EIO_);
      }
      static thread_local Scan ui;
      static thread_local bool begin = true;
      if (cache && begin) ui.load(false);
      ScanEntry found{};
      Report row{};
      uint8_t rsn[64]{};
      bool use_scan_table = false;
      bool use_wlan = false;
      bool have_entry = false;
      {
        shm::Hold hold(g_shared->lock);
        if (cache) {
          if (begin) {
            begin = false;
            if (assoc && channel_matches_scan_locked(freq_to_channel(r.frequency))) {
              row = r;
              have_entry = true;
            }
          }
          while (!have_entry && daemon && ui.next(row, rsn)) {
            if (assoc && !memcmp(row.bssid, r.bssid, 6)) continue;
            if (channel_matches_scan_locked(freq_to_channel(row.frequency))) have_entry = true;
          }
          if (!have_entry) begin = true;
          use_wlan = have_entry;
        } else if (g_shared->has_active_scans) {
          use_scan_table = true;
          while (g_shared->scan_index < g_shared->active_scan_count) {
            const ScanEntry& cand = g_shared->active_scans[g_shared->scan_index++];
            if (channel_matches_scan_locked(freq_to_channel(cand.frequency))) {
              found = cand;
              have_entry = true;
              break;
            }
          }
        } else if (daemon) {
          bool& first = g_shared->current_pending;
          if (first) {
            first = false;
            if (assoc && channel_matches_scan_locked(freq_to_channel(r.frequency))) {
              row = r;
              have_entry = true;
            }
          }
          while (!have_entry && g_shared->scan.next(row, rsn)) {
            if (assoc && !memcmp(row.bssid, r.bssid, 6)) continue;
            if (channel_matches_scan_locked(freq_to_channel(row.frequency))) have_entry = true;
          }
          use_wlan = have_entry;
        } else {
          uint32_t cur_ch = freq_to_channel(r.frequency);
          bool matches = channel_matches_scan_locked(cur_ch);
          uint32_t idx = g_shared->scan_index++;
          have_entry = assoc && matches && idx == 0;
        }
        g_shared->scan_enumerating = have_entry;
        if (!cache && !have_entry) g_shared->scan_results_pending = false;
      }
      if (!have_entry) return Sys::fail(cache ? d::ENOENT_ : d::EIO_);
      if (use_scan_table) return fill_scan_entry(req, found);
      if (use_wlan) {
        if (assoc && memcmp(row.bssid, r.bssid, 6) == 0) {
          bool real = false;
          {
            shm::Hold hold(g_shared->lock);
            for (uint32_t i = 0; i < g_shared->latest_scan_count; ++i) {
              const auto& cand = g_shared->latest_scans[i];
              if (g_shared->has_latest_scans && cand.ie_len &&
                  memcmp(cand.bssid, r.bssid, 6) == 0) {
                real = true;
                break;
              }
            }
          }
          if (real) return fill_scan_result_from_report(req, r);
        }
        return fill_wlan_scan(req, row, rsn);
      }
      return fill_scan_result_from_report(req, r);
    }
    case 103: {  // CURRENT_NETWORK
      if (!assoc) return Sys::fail(d::ENXIO_);
      return fill_scan_result_from_report(req, r);
    }
    case 80: {  // LINK_CHANGED_EVENT_DATA
      LinkChangedData lc{};
      lc.down = assoc ? 0 : 1;
      lc.rssi = std::clamp(r.rssi, -100, -20);
      lc.noise = static_cast<uint16_t>(static_cast<int16_t>(-95));
      lc.snr = static_cast<uint16_t>(std::max(0, lc.rssi + 95));
      if (!give_guest(req, &lc, sizeof lc)) return Sys::fail(d::EFAULT_);
      return Sys::ok();
    }
    default:
      ILOG(kMissing, "SIOCGA80211 type=%d val=%d len=%u", req.req_type, req.req_val, req.req_len);
      return Sys::fail(d::EOPNOTSUPP_);
  }
}

Sys handle_set_a80211(const A80211Req& req) {
  switch (req.req_type) {
    case 115:  // GET-only radio statistics must not stage a passphrase.
      return Sys::fail(d::EOPNOTSUPP_);
    case 47: {  // BGSCAN configuration, version 1.
      if (req.req_len != sizeof(BackgroundScanConfig)) return Sys::fail(d::EINVAL_);
      if (!req.req_data || !vm::range_in_guest(req.req_data, req.req_len))
        return Sys::fail(d::EFAULT_);
      BackgroundScanConfig config;
      memcpy(&config, gp<void>(req.req_data), sizeof config);
      if (!config.valid()) return Sys::fail(d::EINVAL_);
      bool wake = false;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        g_shared->background_scan = config;
        if (g_shared->scan_flight.in_flight && !g_shared->scan_flight.foreground)
          g_shared->scan_flight.cancelled = true;
        if (config.enabled() && g_shared->client_connected &&
            !g_shared->scan_flight.in_flight && !g_shared->scan_results_pending &&
            !g_shared->scan_enumerating &&
            !g_shared->scan_waiting_host && effective_report_locked().powered) {
          start_host_scan_locked(false);
          wake = true;
        }
      }
      ILOG(kWifi, "wifi.bgscan enabled=%d ssids=%u bssids=%u channels=%u dispatched=%d",
           config.enabled(), config.word(4), config.word(0x388), config.word(0xd64), wake);
      if (wake) shm::futex_wake_all(&g_shared->cmd_wake_gen);
      return Sys::ok();
    }
    case 382: {  // WiFiDeviceAbortScan, u32 version 1.
      if (req.req_len != 4) return Sys::fail(d::EINVAL_);
      if (!req.req_data || !vm::range_in_guest(req.req_data, 4)) return Sys::fail(d::EFAULT_);
      uint32_t version;
      memcpy(&version, gp<void>(req.req_data), 4);
      if (version != 1) return Sys::fail(d::EINVAL_);
      bool in_flight = false;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        in_flight = g_shared->scan_flight.in_flight;
        g_shared->scan_flight.abort();
        g_shared->scan_results_pending = false;
        g_shared->scan_waiting_host = false;
        g_shared->scan_enumerating = false;
        g_shared->has_active_scans = true;
        g_shared->active_scan_count = 0;
        g_shared->scan_index = 0;
        g_shared->current_pending = false;
        g_shared->scan = Scan{};
        g_shared->scan_channel_count = 0;
      }
      ILOG(kWifi, "wifi.abort_scan in_flight=%d", in_flight);
      return Sys::ok();
    }
    case 1: {  // SSID: stage the requested network for the following ASSOCIATE
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        if (copy_guest_string(req, g_shared->pending_ssid, &g_shared->pending_ssid_len, 32)) {
          g_shared->pending_passphrase_len = 0;
          memset(g_shared->pending_passphrase, 0, sizeof g_shared->pending_passphrase);
          memset(g_shared->pending_bssid, 0, 6);
          g_shared->pending_security = 0;
          return Sys::ok();
        }
      }
      return Sys::fail(d::EINVAL_);
    }
    case 2:    // AUTH_TYPE: accepted; Android host classifies the security from the AP
      return Sys::ok();
    case 10:   // SCAN_REQ
    case 86: { // SCAN_REQ_MULTIPLE
      if (!powered()) return Sys::fail(d::ENXIO_);
      uint32_t ch_count = 0;
      uint32_t ch_list[kMaxScanChannels]{};
      // SCAN_REQ (10) carries the channel count at +0x44 and 12-byte A80211Channel entries from +0x48.
      if (req.req_type == 10 && req.req_data && req.req_len >= 0x48 &&
          vm::range_in_guest(req.req_data, req.req_len)) {
        uint32_t n = 0;
        memcpy(&n, gp<uint8_t>(req.req_data) + 0x44, 4);
        uint32_t avail = (req.req_len - 0x48) / sizeof(A80211Channel);
        ch_count = std::min<uint32_t>({n, avail, static_cast<uint32_t>(kMaxScanChannels)});
        for (uint32_t i = 0; i < ch_count; ++i) {
          A80211Channel ch{};
          memcpy(&ch, gp<uint8_t>(req.req_data) + 0x48 + i * sizeof(A80211Channel), sizeof ch);
          ch_list[i] = ch.channel;
        }
      }
      if (g_shared) {
        Scan scan;
        if (is_wifid()) scan.load(true);
        bool wake_cmd = false;
        bool wake_evt = false;
        {
          shm::Hold hold(g_shared->lock);
          g_shared->scan = scan;
          g_shared->current_pending = true;
          // Snapshot latest Android scan cache at scan-request boundary and keep it pinned until
          // the guest drains SCAN_RESULT through the terminating EIO.
          g_shared->has_active_scans = g_shared->has_latest_scans;
          g_shared->active_scan_count = g_shared->has_latest_scans ? g_shared->latest_scan_count : 0;
          for (uint32_t i = 0; i < g_shared->active_scan_count; ++i) {
            g_shared->active_scans[i] = g_shared->latest_scans[i];
          }
          g_shared->scan_index = 0;
          g_shared->scan_results_pending = true;
          ILOG(kWifi, "wifi.scan channels=%u first=%u last=%u", ch_count, ch_list[0],
               ch_count ? ch_list[ch_count - 1] : 0);
          g_shared->scan_channel_count = ch_count;
          if (ch_count) memcpy(g_shared->scan_channels, ch_list, ch_count * sizeof(uint32_t));
          const uint64_t now_ms = static_cast<uint64_t>(
              std::chrono::duration_cast<std::chrono::milliseconds>(
                  std::chrono::steady_clock::now().time_since_epoch()).count());
          bool request_host_scan = g_shared->client_connected &&
              (g_shared->scan_flight.in_flight || g_shared->last_scan_cmd_ms == 0 ||
               (now_ms >= g_shared->last_scan_cmd_ms &&
                now_ms - g_shared->last_scan_cmd_ms >= 4000));
          if (request_host_scan) {
            // Wait for the Android bridge scan answer before posting SCAN_DONE so wifid sees
            // the fresh scan cache rather than an empty/previous snapshot.
            g_shared->last_scan_cmd_ms = now_ms;
            g_shared->scan_waiting_host = true;
            g_shared->scan_enumerating = false;
            g_shared->has_active_scans = false;
            g_shared->active_scan_count = 0;
            if (g_shared->scan_flight.in_flight) {
              g_shared->scan_flight.request_foreground();
            } else {
              start_host_scan_locked(true);
              wake_cmd = true;
            }
          } else {
            // No Android scan client yet (or debounced): complete immediately with cached data.
            g_shared->scan_waiting_host = false;
            g_shared->has_active_scans = g_shared->has_latest_scans;
            g_shared->active_scan_count = g_shared->has_latest_scans ? g_shared->latest_scan_count : 0;
            for (uint32_t i = 0; i < g_shared->active_scan_count; ++i) {
              g_shared->active_scans[i] = g_shared->latest_scans[i];
            }
            g_shared->scan_enumerating = true;
            push_80211_event_locked(kEvtScanDone);
            wake_evt = true;
          }
        }
        if (wake_cmd) shm::futex_wake_all(&g_shared->cmd_wake_gen);
        if (wake_evt) shm::futex_wake_all(&g_shared->event_seq);
      }
      return Sys::ok();
    }
    case 19:  // POWER
      // Android owns the radio. Only report() can observe a power change.
      // Echoing the request as POWER_CHANGED makes wifid reassert power in a loop.
      return Sys::ok();
    case 20: {  // ASSOCIATE: inline SSID or the network staged by SET1
      bool requested_join = false;
      bool staged = false;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        if (req.req_data || req.req_len) {
          // IO80211 24B156 ASSOCIATE carries its own versioned SSID, independently of SET1.
          if (!req.req_data || req.req_len < 0x14) return Sys::fail(d::EINVAL_);
          if (!vm::range_in_guest(req.req_data, req.req_len)) return Sys::fail(d::EFAULT_);
          const uint8_t* data = gp<uint8_t>(req.req_data);
          uint32_t version = 0, ssid_len = 0;
          memcpy(&version, data, 4);
          memcpy(&ssid_len, data + 0x10, 4);
          if (version != 1 || ssid_len == 0 || ssid_len > 32 ||
              req.req_len < 0x14 + ssid_len) return Sys::fail(d::EINVAL_);
          // IO80211's explicit authentication and key descriptor belong to this SSID.
          // upper@+0xc; key length@+0x40, format@+0x44, bytes@+0x4c.
          if (req.req_len < 0x4c) return Sys::fail(d::EINVAL_);
          uint32_t lower = 0, upper = 0, key_len = 0, key_format = 0;
          memcpy(&lower, data + 8, 4);
          memcpy(&upper, data + 0xc, 4);
          memcpy(&key_len, data + 0x40, 4);
          memcpy(&key_format, data + 0x44, 4);
          ILOG(kWifi, "wifi.auth lower=%u upper=%u format=%u has_key=%d",
               lower, upper, key_format, key_len != 0);
          uint8_t security = kSecUnknown;
          if (lower != 1) return Sys::fail(d::EOPNOTSUPP_);
          if (upper == 0) security = kSecOpen;
          else if (upper == 4 && !key_len) security = kSecEap;
          else if (upper == 8) security = kSecWpa2Psk;
          else if (upper == 64) security = kSecWpa3Sae;
          else return Sys::fail(d::EOPNOTSUPP_);
          const Report& host = g_shared->report;
          static constexpr uint8_t zero_bssid[6]{};
          const bool specified_bssid = memcmp(data + 0x34, zero_bssid, 6) != 0;
          const char* reuse_reason = "matched";
          if (!g_shared->client_connected || !g_shared->has_report || !host.powered ||
              !host.associated || !host.frequency || !host.ipv4_addr ||
              memcmp(host.bssid, zero_bssid, 6) == 0) reuse_reason = "link_unavailable";
          else if (host.ssid_len != ssid_len || memcmp(host.ssid, data + 0x14, ssid_len))
            reuse_reason = "ssid_mismatch";
          else if (specified_bssid && memcmp(host.bssid, data + 0x34, 6))
            reuse_reason = "bssid_mismatch";
          else if (host.security != security) reuse_reason = "auth_mismatch";
          ILOG(kWifi, "wifi.reuse reason=%s", reuse_reason);
          if (strcmp(reuse_reason, "matched") == 0) {
            g_shared->association_wait = {};
            complete_association_locked();
            return Sys::ok();
          }
          if (security == kSecEap) {
            // Android owns enterprise profiles. Wait for its authenticated network.
            if (!g_shared->client_connected) return Sys::fail(d::ENXIO_);
            g_shared->association_wait.start(data + 0x14, ssid_len, data + 0x34,
                                             security, scan_clock_ms());
            return Sys::ok();
          }
          if (security == kSecOpen) {
            if (key_len != 0) return Sys::fail(d::EINVAL_);
          } else {
            // Format 6 is a binary PSK. Specifier/Suggestion only accept passphrases;
            // addNetwork(WifiConfiguration) is unavailable to this target-35 ordinary app.
            if (key_format == 6) {
              if (security != kSecWpa2Psk) return Sys::fail(d::EOPNOTSUPP_);
              if (key_len != 32 || req.req_len < 0x4c + 32) return Sys::fail(d::EINVAL_);
              if (!g_shared->client_connected) return Sys::fail(d::ENXIO_);
              if (g_shared->profile_len != ssid_len ||
                  memcmp(g_shared->profile_ssid, data + 0x14, ssid_len)) {
                g_shared->association_wait.start(data + 0x14, ssid_len, data + 0x34,
                                                 security, scan_clock_ms());
                ILOG(kWifi, "wifi.reuse reason=waiting");
                return Sys::ok();
              }
              key_len = 0;
            } else {
              if (key_format != 10) return Sys::fail(d::EOPNOTSUPP_);
              const uint32_t min_len = security == kSecWpa2Psk ? 8 : 1;
              if (key_len < min_len || key_len > 63 || req.req_len < 0x4c + key_len)
                return Sys::fail(d::EINVAL_);
              for (uint32_t i = 0; i < key_len; ++i)
                if (data[0x4c + i] < 0x20 || data[0x4c + i] > 0x7e)
                  return Sys::fail(d::EINVAL_);
            }
          }
          memset(g_shared->pending_ssid, 0, sizeof g_shared->pending_ssid);
          memcpy(g_shared->pending_ssid, data + 0x14, ssid_len);
          g_shared->pending_ssid_len = static_cast<uint8_t>(ssid_len);
          memset(g_shared->pending_passphrase, 0, sizeof g_shared->pending_passphrase);
          if (key_len) memcpy(g_shared->pending_passphrase, data + 0x4c, key_len);
          g_shared->pending_passphrase_len = static_cast<uint8_t>(key_len);
          memcpy(g_shared->pending_bssid, data + 0x34, 6);
          g_shared->pending_security = security;
        }
        staged = g_shared->pending_ssid_len != 0;
        if (staged && !g_shared->client_connected) return Sys::fail(d::ENXIO_);
        if (staged) {
          auto& wait = g_shared->association_wait;
          wait.start(g_shared->pending_ssid, g_shared->pending_ssid_len, g_shared->pending_bssid,
                     g_shared->pending_security, scan_clock_ms());
          wait.request = enqueue_join_locked();
          requested_join = true;
        }
      }
      ILOG(kWifi, "wifi.associate staged=%d dispatched=%d", staged, requested_join);
      if (requested_join) {
        shm::futex_wake_all(&g_shared->cmd_wake_gen);
        return Sys::ok();
      }

      return Sys::ok();
    }
    case 22: {  // DISASSOCIATE: clear staged join and ask Android host to leave the AP
      bool wake = false;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        g_shared->association_wait = {};
        g_shared->pending_ssid_len = 0;
        g_shared->pending_passphrase_len = 0;
        memset(g_shared->pending_passphrase, 0, sizeof g_shared->pending_passphrase);
        memset(g_shared->pending_bssid, 0, 6);
        g_shared->pending_security = 0;
        if (g_shared->client_connected) {
          uint32_t reason = 0;
          if (req.req_len >= 8 && vm::range_in_guest(req.req_data, 8))
            memcpy(&reason, gp<uint8_t>(req.req_data) + 4, sizeof reason);
          ILOG(kWifi, "wifi.disassociate reason=%u", reason);
          enqueue_command_locked(kCmdDisconnect);
          wake = true;
        }
      }
      if (wake) shm::futex_wake_all(&g_shared->cmd_wake_gen);
      return Sys::ok();
    }
    case 15: {  // OP_MODE: 1=STA, other Apple80211 modes request host AP/hotspot
      uint32_t mode = req.req_val ? static_cast<uint32_t>(req.req_val) : 1;
      bool wake = false;
      if (g_shared) {
        shm::Hold hold(g_shared->lock);
        bool want_ap = mode != 1;
        bool active = g_shared->ap_active;
        if (want_ap && !active && g_shared->client_connected) {
          enqueue_command_locked(kCmdStartAp, mode);
          wake = true;
        } else if (!want_ap && active) {
          enqueue_command_locked(kCmdStopAp);
          wake = true;
        }
      }
      if (wake) shm::futex_wake_all(&g_shared->cmd_wake_gen);
      return Sys::ok();
    }
    case 5:   // POWERSAVE
    case 28:  // LOCALE
    case 50:  // COUNTRY_CODE
      return Sys::ok();
    default:
      ILOG(kMissing, "SIOCSA80211 type=%d val=%d len=%u", req.req_type, req.req_val, req.req_len);
      return Sys::ok();
  }
}

// IDWN owns link, address and route events. Association completion only
// acknowledges the command, including a request that reuses an existing AP.
void complete_association_locked() {
  push_assoc_done_locked(1);
  shm::futex_wake_all(&g_shared->event_seq);
}


}  // namespace

bool enqueue_p2p_command(uint32_t op, uint32_t arg, const uint8_t* bssid,
                         const char* ssid, const char* passphrase) {
  if (!g_shared) return false;
  if (op < kCmdP2pDiscover || op > kCmdP2pQuery) return false;
  size_t ssid_len = ssid ? strnlen(ssid, sizeof(Command::ssid)) : 0;
  size_t pass_len = passphrase ? strnlen(passphrase, sizeof(Command::passphrase)) : 0;
  if (ssid_len > sizeof(Command::ssid) || pass_len > sizeof(Command::passphrase)) return false;
  uint32_t seq;
  bool wake = false;
  {
    shm::Hold hold(g_shared->lock);
    if (!g_shared->client_connected) {
      ILOG(kWifi, "wifi.p2p.command rejected: no host client\n");
      return false;
    }
    seq = g_shared->cmd_seq.load(std::memory_order_relaxed) + 1;
    if (seq == 0) seq = 1;
    Command& slot = g_shared->cmds[seq % kCmdRingSize];
    memset(&slot, 0, sizeof slot);
    slot.magic = kCommandMagic;
    slot.seq = seq;
    slot.op = op;
    slot.arg = arg;
    if (bssid) memcpy(slot.bssid, bssid, 6);
    slot.ssid_len = static_cast<uint8_t>(ssid_len);
    slot.passphrase_len = static_cast<uint8_t>(pass_len);
    if (ssid_len) memcpy(slot.ssid, ssid, ssid_len);
    if (pass_len) memcpy(slot.passphrase, passphrase, pass_len);
    g_shared->cmd_seq.store(seq, std::memory_order_release);
    g_shared->cmd_wake_gen.fetch_add(1, std::memory_order_release);
    wake = true;
  }
  if (wake) shm::futex_wake_all(&g_shared->cmd_wake_gen);
  ILOG(kWifi, "wifi.p2p.command seq=%u op=%u arg=%u\n", seq, op, arg);
  return true;
}

void init() {
  g_shared = new (shm::alloc(sizeof(Shared))) Shared();
}

bool load_profile(int fd) {
  FILE* input = fdopen(fd, "r");
  if (!input) return false;
  char ssid[34]{}, pass[65]{};
  bool read = fgets(ssid, sizeof ssid, input) && fgets(pass, sizeof pass, input);
  fclose(input);
  size_t n = strcspn(ssid, "\r\n"), m = strcspn(pass, "\r\n");
  if (!read || !n || n > 32 || m < 8 || m > 63) return false;
  memcpy(g_shared->profile_ssid, ssid, n);
  g_shared->profile_len = n;
  memcpy(host_passphrase, pass, m);
  return true;
}

void enable() {
  if (g_shared) g_shared->enabled = true;
}

bool enabled() {
  return g_shared && g_shared->enabled;
}

static void browse_command_locked(const char* type, bool enable) {
  auto seq = enqueue_command_locked(kCmdBrowse, enable);
  auto& cmd = g_shared->cmds[seq % kCmdRingSize];
  cmd.ssid_len = strlen(type);
  memcpy(cmd.ssid, type, cmd.ssid_len);
  shm::futex_wake_all(&g_shared->cmd_wake_gen);
}

bool browse_service(const char* type, bool enable) {
  if (!g_shared || !*type || strlen(type) > 32) return false;
  shm::Hold hold(g_shared->lock);
  auto& browsers = g_shared->browsers;
  auto* free_slot = &browsers[kCmdRingSize];
  for (auto& b : browsers) {
    if (!b.users) { free_slot = &b; continue; }
    if (strcasecmp(b.type, type)) continue;
    if (enable) ++b.users;
    else if (!--b.users && g_shared->client_connected) browse_command_locked(b.type, false);
    return true;
  }
  if (!enable || free_slot == &browsers[kCmdRingSize]) return false;
  strcpy(free_slot->type, type);
  free_slot->users = 1;
  if (g_shared->client_connected) browse_command_locked(type, true);
  return true;
}

void set_client_connected(bool connected) {
  if (!g_shared) return;
  shm::Hold hold(g_shared->lock);
  g_shared->client_connected = connected;
  if (connected) {
    for (const auto& b : g_shared->browsers)
      if (b.users) browse_command_locked(b.type, true);
  } else {
    g_shared->mdns_count = 0;
    if (g_shared->has_report && g_shared->report.has_interface()) {
      trap::interface_transition(trap::reported_paths({g_shared->report, g_shared->primary}), {},
                                 emit_route_locked);
      if (g_shared->effective_ipv4_addr)
        push_inet_event_locked(kKevInetAddrDeleted, g_shared->effective_ipv4_addr, g_shared->effective_ipv4_mask);
      if (g_shared->report.linked()) {
        LinkChangedData down{};
        down.down = 1;
        push_80211_event_locked(kEvtLinkChanged, &down, sizeof down);
        push_dl_event_locked(kKevDlLinkOff);
      }
      g_shared->report = {};
      g_shared->primary = {};
      g_shared->report.reserved[0] = 2;
      g_shared->ap_active = false;
      g_shared->effective_ipv4_addr = g_shared->effective_ipv4_mask = 0;
      g_shared->generation.fetch_add(1, std::memory_order_release);
      shm::futex_wake_all(&g_shared->generation);
      shm::futex_wake_all(&g_shared->event_seq);
    }
    if (g_shared->association_wait.active) {
      push_assoc_done_locked(2);
      shm::futex_wake_all(&g_shared->event_seq);
    }
    g_shared->association_wait = {};
    if (g_shared->scan_waiting_host) {
      g_shared->has_active_scans = true;
      g_shared->active_scan_count = 0;
      g_shared->scan_index = 0;
      g_shared->scan_results_pending = true;
      g_shared->scan_enumerating = true;
      push_80211_event_locked(kEvtScanDone);
      shm::futex_wake_all(&g_shared->event_seq);
    }
    g_shared->scan_flight = ScanFlight{};
    g_shared->scan_waiting_host = false;
  }
}

std::atomic<uint32_t>* cmd_generation() {
  return g_shared ? &g_shared->cmd_wake_gen : nullptr;
}

uint32_t latest_command_seq() {
  return g_shared ? g_shared->cmd_seq.load(std::memory_order_acquire) : 0;
}

void wake_cmd_watchers() {
  if (!g_shared) return;
  g_shared->cmd_wake_gen.fetch_add(1, std::memory_order_release);
  shm::futex_wake_all(&g_shared->cmd_wake_gen);
}

bool next_command(uint32_t after_seq, Command* out, uint32_t* new_cursor) {
  if (!g_shared) return false;
  shm::Hold hold(g_shared->lock);
  uint32_t head = g_shared->cmd_seq.load(std::memory_order_acquire);
  if (head == after_seq) return false;
  uint32_t next = after_seq + 1;
  if (head - after_seq > kCmdRingSize) next = head - kCmdRingSize + 1;
  const Command& slot = g_shared->cmds[next % kCmdRingSize];
  if (slot.seq != next || slot.op == kCmdNone) {
    *new_cursor = head;
    return false;
  }
  *out = slot;
  if (out->op == kCmdJoin && !out->passphrase_len && out->security == kSecWpa2Psk &&
      out->ssid_len == g_shared->profile_len && !memcmp(out->ssid, g_shared->profile_ssid, out->ssid_len)) {
    out->passphrase_len = strlen(host_passphrase);
    memcpy(out->passphrase, host_passphrase, out->passphrase_len);
  }
  *new_cursor = next;
  return true;
}

bool wait_for_report_until(std::chrono::steady_clock::time_point deadline) {
  using Clock = std::chrono::steady_clock;
  while (g_shared->generation.load(std::memory_order_acquire) == 0) {
    const auto left = std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - Clock::now()).count();
    if (left <= 0) return false;
    shm::wait(&g_shared->generation, 0, left);
  }
  return true;
}

bool wait_for_report() {
  return wait_for_report_until(std::chrono::steady_clock::now() + std::chrono::seconds(2));
}

void report_scans(uint32_t scan_seq, const ScanEntry* entries, size_t count) {
  if (!g_shared) return;
  const size_t n = std::min<size_t>(count, kMaxScanResults);
  bool wake_evt = false;
  bool wake_cmd = false;
  ScanFlight::Reply reply;
  size_t matched = 0;
  {
    shm::Hold hold(g_shared->lock);
    if (g_shared->scan_flight.sequence && scan_seq != g_shared->scan_flight.sequence) return;
    reply = g_shared->scan_flight.complete();
    // Retain real host data for CURRENT_NETWORK, even if its request was cancelled.
    g_shared->latest_scan_seq = scan_seq;
    g_shared->latest_scan_count = static_cast<uint32_t>(n);
    g_shared->has_latest_scans = true;
    for (size_t i = 0; i < n; ++i) g_shared->latest_scans[i] = entries[i];
    auto stamp = std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    g_shared->cached_scan_seconds = static_cast<uint32_t>(stamp / 1000000);
    g_shared->cached_scan_microseconds = static_cast<uint32_t>(stamp % 1000000);
    if (reply == ScanFlight::Foreground ||
        (reply == ScanFlight::Background && g_shared->background_scan.enabled())) {
      // Background matching never changes a foreground request's result table.
      g_shared->active_scan_count = 0;
      for (size_t i = 0; i < n; ++i) {
        if (reply == ScanFlight::Foreground ||
            g_shared->background_scan.matches(entries[i], freq_to_channel(entries[i].frequency)))
          g_shared->active_scans[g_shared->active_scan_count++] = entries[i];
      }
      if (reply == ScanFlight::Background) g_shared->scan_channel_count = 0;
      matched = g_shared->active_scan_count;
      g_shared->has_active_scans = true;
      g_shared->scan_index = 0;
      g_shared->scan_enumerating = true;
      g_shared->scan_results_pending = true;
      g_shared->scan_waiting_host = false;
      if (reply == ScanFlight::Foreground) ++g_shared->other_scan_count;
      else {
        if (g_shared->background_scan.word(4)) ++g_shared->pno_ssid_scan_count;
        if (g_shared->background_scan.word(0x388)) ++g_shared->pno_bssid_scan_count;
      }
      if (reply == ScanFlight::Foreground || matched) {
        push_80211_event_locked(kEvtScanDone);
        wake_evt = true;
      } else {
        g_shared->scan_enumerating = false;
        g_shared->scan_results_pending = false;
      }
    }
    if (g_shared->scan_flight.pending_foreground && g_shared->client_connected) {
      g_shared->scan_flight.pending_foreground = false;
      start_host_scan_locked(true);
      wake_cmd = true;
    }
  }
  ILOG(kWifi, "wifi.scan_reply kind=%u count=%zu matched=%zu next=%d",
       static_cast<unsigned>(reply), n, matched, wake_cmd);
  if (wake_evt) shm::futex_wake_all(&g_shared->event_seq);
  if (wake_cmd) shm::futex_wake_all(&g_shared->cmd_wake_gen);
}

void report_discovery(uint32_t seq, const DiscoveryEntry* entries, size_t count) {
  if (!g_shared) return;
  const size_t n = std::min<size_t>(count, kMaxDiscoveryResults);
  shm::Hold hold(g_shared->lock);
  g_shared->mdns_seq = seq;
  g_shared->mdns_count = static_cast<uint32_t>(n);
  for (size_t i = 0; i < n; ++i) {
    g_shared->mdns[i] = entries[i];
    g_shared->mdns[i].host[sizeof(g_shared->mdns[i].host) - 1] = 0;
    g_shared->mdns[i].name[sizeof(g_shared->mdns[i].name) - 1] = 0;
    g_shared->mdns[i].type[sizeof(g_shared->mdns[i].type) - 1] = 0;
  }
  for (size_t i = n; i < kMaxDiscoveryResults; ++i) {
    memset(&g_shared->mdns[i], 0, sizeof g_shared->mdns[i]);
  }
  if (n)
    ILOG(kWifi, "wifi.discovery count=%zu first=%s ip=%08x\n", n, g_shared->mdns[0].host,
         g_shared->mdns[0].ipv4);
}

void report_p2p(const P2pInfo& info) {
  if (!g_shared) return;
  P2pInfo clean = info;
  clean.ssid_len = std::min<uint32_t>(clean.ssid_len, sizeof clean.ssid);
  clean.ssid[sizeof clean.ssid - 1] = 0;
  clean.passphrase[sizeof clean.passphrase - 1] = 0;
  clean.ifname[sizeof clean.ifname - 1] = 0;
  shm::Hold hold(g_shared->lock);
  g_shared->p2p = clean;
  g_shared->has_p2p = true;
  g_shared->report.reserved[1] = clean.flags & (kReportFlagP2pGroup | kReportFlagP2pGroupOwner |
                                                kReportFlagP2pDiscovering);
  ILOG(kWifi, "wifi.p2p flags=%x ssid=%s iface=%s freq=%u peers=%u\n", clean.flags,
       clean.ssid, clean.ifname, clean.frequency, clean.peer_count);
}

void p2p_info(P2pInfo* out) {
  if (!out) return;
  memset(out, 0, sizeof *out);
  if (!g_shared) return;
  shm::Hold hold(g_shared->lock);
  if (g_shared->has_p2p) *out = g_shared->p2p;
}

bool p2p_active() {
  if (!g_shared) return false;
  shm::Hold hold(g_shared->lock);
  return g_shared->has_p2p && (g_shared->p2p.flags & kReportFlagP2pGroup);
}

namespace {
bool same_host(const char* a, size_t alen, const char* b) {
  while (alen && a[alen - 1] == '.') --alen;
  size_t blen = strlen(b);
  while (blen && b[blen - 1] == '.') --blen;
  if (alen != blen) return false;
  for (size_t i = 0; i < alen; ++i) {
    unsigned char ca = static_cast<unsigned char>(a[i]);
    unsigned char cb = static_cast<unsigned char>(b[i]);
    if (ca >= 'A' && ca <= 'Z') ca = static_cast<unsigned char>(ca - 'A' + 'a');
    if (cb >= 'A' && cb <= 'Z') cb = static_cast<unsigned char>(cb - 'A' + 'a');
    if (ca != cb) return false;
  }
  return true;
}
}  // namespace

size_t list_discovery(DiscoveryEntry* out, size_t max) {
  if (!g_shared || !out || !max) return 0;
  shm::Hold hold(g_shared->lock);
  const size_t n = std::min<size_t>(std::min<size_t>(g_shared->mdns_count, max), kMaxDiscoveryResults);
  for (size_t i = 0; i < n; ++i) out[i] = g_shared->mdns[i];
  return n;
}

bool resolve_mdns(const char* name, size_t len, uint32_t* ipv4) {
  if (!g_shared || !name || !len || len > 254 || !ipv4) return false;
  char norm[256];
  size_t n = 0;
  for (size_t i = 0; i < len && n + 1 < sizeof norm; ++i) {
    char c = name[i];
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    norm[n++] = c;
  }
  norm[n] = 0;
  while (n && norm[n - 1] == '.') norm[--n] = 0;
  shm::Hold hold(g_shared->lock);
  for (uint32_t i = 0; i < g_shared->mdns_count; ++i) {
    const auto& e = g_shared->mdns[i];
    if (!e.ipv4 || !e.host[0]) continue;
    if (same_host(norm, n, e.host) ||
        (n > 6 && !strcmp(norm + n - 6, ".local") && same_host(norm, n - 6, e.host))) {
      *ipv4 = e.ipv4;
      ILOG(kWifi, "wifi.mdns name=%s host=%s ip=%08x match=1\n", norm, e.host, e.ipv4);
      return true;
    }
  }
  ILOG(kWifi, "wifi.mdns name=%s entries=%u match=0\n", norm, g_shared->mdns_count);
  return false;
}

void join_result(uint32_t seq, uint32_t status) {
  if (!g_shared) return;
  shm::Hold hold(g_shared->lock);
  auto& wait = g_shared->association_wait;
  if (!wait.acknowledge(seq, status)) return;
  if (!wait.available) {
    push_assoc_done_locked(2);
    shm::futex_wake_all(&g_shared->event_seq);
  }
}

void association_tick() {
  if (!g_shared) return;
  shm::Hold hold(g_shared->lock);
  const int result = g_shared->association_wait.update(g_shared->report,
      g_shared->client_connected && g_shared->has_report, scan_clock_ms());
  if (result == 1) {
    ILOG(kWifi, "wifi.association matched request=%u", g_shared->association_wait.request);
    complete_association_locked();
  } else if (result == 2) {
    if (g_shared->association_wait.request) {
      enqueue_command_locked(kCmdDisconnect);
      shm::futex_wake_all(&g_shared->cmd_wake_gen);
    }
    ILOG(kWifi, "wifi.association reason=timeout");
    push_assoc_done_locked(2);
    shm::futex_wake_all(&g_shared->event_seq);
  }
}

void report(const Report& r, DefaultRoute primary) {
  uint32_t eff_addr = 0, eff_mask = 0;
  if (r.has_interface()) {
    if (r.linked()) {
      eff_addr = r.ipv4_addr;
      eff_mask = r.ipv4_mask;
    }
  } else {
    trap::net_en0_ipv4(&eff_addr, &eff_mask);
  }
  bool first = false;
  bool notify_events = false;
  {
    shm::Hold hold(g_shared->lock);
    first = !g_shared->has_report;
    Report prev = effective_report_locked();
    uint32_t prev_eff_addr = g_shared->effective_ipv4_addr;
    uint32_t prev_eff_mask = g_shared->effective_ipv4_mask;

    if (r.has_interface() || prev.has_interface()) {
      const auto before = trap::reported_paths({prev, g_shared->primary});
      const auto after = trap::reported_paths({r, primary});
      if (before != after) {
        trap::interface_transition(before, after, emit_route_locked);
        notify_events = true;
      }
    }
    g_shared->report = r;
    g_shared->primary = primary;
    g_shared->ap_active = (r.reserved[0] & kReportFlagApActive) != 0;
    g_shared->effective_ipv4_addr = eff_addr;
    g_shared->effective_ipv4_mask = eff_mask;
    g_shared->has_report = true;
    Report now_eff = effective_report_locked();

    g_shared->generation.fetch_add(1, std::memory_order_release);

    {
      bool prev_assoc = prev.powered && prev.associated;
      bool now_assoc = now_eff.powered && now_eff.associated;
      if (prev.powered != now_eff.powered) {
        push_80211_event_locked(kEvtPowerChanged);
        notify_events = true;
      }
      bool link_changed = (prev_assoc != now_assoc) ||
                          (prev.ssid_len != now_eff.ssid_len) ||
                          (memcmp(prev.ssid, now_eff.ssid, std::min<uint32_t>(now_eff.ssid_len, 32)) != 0) ||
                          (memcmp(prev.bssid, now_eff.bssid, 6) != 0) ||
                          (prev.security != now_eff.security);
      if (link_changed) {
        if (!g_shared->association_wait.active) g_shared->association_wait = {};
        LinkChangedData lc{};
        lc.down = now_assoc ? 0 : 1;
        lc.rssi = std::clamp(now_eff.rssi, -100, -20);
        lc.noise = static_cast<uint16_t>(static_cast<int16_t>(-95));
        lc.snr = static_cast<uint16_t>(std::max(0, lc.rssi + 95));
        lc.involuntary = !now_assoc && g_shared->association_wait.active;
        if (prev_assoc && now_assoc && (prev.ssid_len != now_eff.ssid_len ||
            memcmp(prev.ssid, now_eff.ssid, now_eff.ssid_len)))
          push_80211_event_locked(kEvtSsidChanged);
        push_80211_event_locked(kEvtLinkChanged, &lc, sizeof lc);
        notify_events = true;
      }
      const bool prev_dl_up = prev_assoc || prev_eff_addr != 0;
      const bool now_dl_up = now_assoc || eff_addr != 0;
      if (prev_dl_up != now_dl_up || (link_changed && now_assoc)) {
        push_dl_event_locked(now_dl_up ? kKevDlLinkOn : kKevDlLinkOff);
        notify_events = true;
      }
      if (prev_eff_addr != eff_addr || prev_eff_mask != eff_mask) {
        if (prev_eff_addr) push_inet_event_locked(kKevInetAddrDeleted, prev_eff_addr, prev_eff_mask);
        if (eff_addr) push_inet_event_locked(kKevInetNewAddr, eff_addr, eff_mask);
        notify_events = true;
      }
    }
  }
  association_tick();
  bool wake_scan = false;
  {
    shm::Hold hold(g_shared->lock);
    if (r.powered && g_shared->client_connected && g_shared->background_scan.enabled() &&
        !g_shared->scan_flight.in_flight && !g_shared->scan_waiting_host &&
        !g_shared->scan_enumerating && !g_shared->scan_results_pending && scan_clock_ms() - g_shared->last_scan_cmd_ms >= 4000) {
      start_host_scan_locked(false);
      wake_scan = true;
    }
  }
  if (wake_scan) shm::futex_wake_all(&g_shared->cmd_wake_gen);
  shm::futex_wake_all(&g_shared->generation);
  if (notify_events) shm::futex_wake_all(&g_shared->event_seq);

  if (first || notify_events) {
    ILOG(kWifi, "wifi.path linked=%d gateway=%d primary=%d", r.linked(), r.ipv4_gw != 0, r.is_default());
    // This log is shared in bug reports. Keep network names and addresses out of it.
    logf("ikernel: wifi: %s, %s, sec=%u, rssi=%d dBm, freq=%u MHz, %u Mbps, en0 IPv4=%s",
         r.powered ? "on" : "off", r.associated ? "associated" : "idle",
         static_cast<unsigned>(r.security), r.rssi, r.frequency, r.link_speed,
         eff_addr ? "present" : "absent");
  }
}

void network_snapshot(NetworkReport* out) {
  *out = {};
  if (!enabled()) return;
  shm::Hold hold(g_shared->lock);
  if (g_shared->has_report) *out = {g_shared->report, g_shared->primary};
}

void set_socket_binding_path(const char* path) {
  if (!g_shared) return;
  shm::Hold hold(g_shared->lock);
  if (!path || !strncmp(path, "tcp:", 4)) g_shared->socket_binding_path[0] = 0;
  else snprintf(g_shared->socket_binding_path, sizeof g_shared->socket_binding_path, "%s.bind", path);
}

int bind_socket_network(int fd, uint32_t host_index) {
  if (host_index == 1) host_index = 0;  // Loopback has no Android Network.
  if (!g_shared) return 0;
  char endpoint[108]{};
  {
    shm::Hold hold(g_shared->lock);
    memcpy(endpoint, g_shared->socket_binding_path, sizeof endpoint);
  }
  // TCP diagnostic bridges have no descriptor transport.
  if (!endpoint[0]) return 0;
  threads::BlockingGuard blocking;
  int control = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (control < 0) return errno;
  timeval timeout{2, 0};
  setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
  setsockopt(control, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
  int error = 0;
  if (idroid_ipc_unix_connect(control, endpoint) || !ipc::transport::peer_is_self(control)) error = errno ? errno : EACCES;
  else {
    uint8_t request[4];
    for (unsigned i = 0; i < 4; ++i) request[i] = static_cast<uint8_t>(host_index >> (8 * i));
    iovec vector{request, sizeof request};
    alignas(cmsghdr) char ancillary[CMSG_SPACE(sizeof(int))]{};
    msghdr message{};
    message.msg_iov = &vector;
    message.msg_iovlen = 1;
    if (idroid_ipc_fds_attach(&message, ancillary, sizeof ancillary, &fd, 1) ||
        sendmsg(control, &message, MSG_NOSIGNAL) != sizeof request) error = errno ? errno : EIO;
    else {
      uint8_t response[4];
      if (!ipc::transport::read_all(control, response, sizeof response)) error = errno ? errno : EIO;
      else for (unsigned i = 0; i < 4; ++i) error |= static_cast<unsigned>(response[i]) << (8 * i);
    }
  }
  close(control);
  return error;
}

void current(Report* out) {
  if (g_shared) {
    shm::Hold hold(g_shared->lock);
    if (g_shared->has_report) {
      *out = effective_report_locked();
      return;
    }
  }
  *out = default_fallback_report();
}

bool powered() {
  Report r{};
  current(&r);
  return r.powered != 0;
}

bool associated() {
  Report r{};
  current(&r);
  return r.powered != 0 && r.associated != 0;
}

bool ap_active() {
  if (!g_shared) return false;
  shm::Hold hold(g_shared->lock);
  return g_shared->ap_active;
}

int open_kev_socket() {
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0, pair) != 0) return -1;
  int write_fd = fcntl(pair[1], F_DUPFD_CLOEXEC, 920);
  close(pair[1]);
  if (write_fd < 0) {
    close(pair[0]);
    return -1;
  }
  std::lock_guard<std::mutex> hold(g_kev_lock);
  g_kev_sockets.push_back(KevSocket{pair[0], write_fd, 0, 0, 0, false});
  ensure_kev_watcher_locked();
  return pair[0];
}

bool set_kev_filter(int fd, uint64_t arg, Sys* out) {
  if (!arg || !vm::range_in_guest(arg, 12)) {
    *out = Sys::fail(d::EFAULT_);
    return true;
  }
  uint32_t req[3];
  memcpy(req, gp<void>(arg), sizeof req);
  int notify_fd = -1;
  {
    std::lock_guard<std::mutex> hold(g_kev_lock);
    for (auto& s : g_kev_sockets) {
      if (s.guest_fd == fd) {
        s.vendor = req[0];
        s.kev_class = req[1];
        s.kev_subclass = req[2];
        s.filtered = true;
        if (s.kev_class == kKevClassIeee80211) notify_fd = s.write_fd;
        break;
      }
    }
  }
  // When an IEEE 802.11 listener subscribes while already associated, deliver an initial
  // LINK_CHANGED carrying the current RSSI/SNR so wifid updates status bar bars immediately.
  if (notify_fd >= 0) {
    Report r{};
    current(&r);
    if (r.powered && r.associated) {
      LinkChangedData lc{};
      lc.down = 0;
      lc.rssi = std::clamp(r.rssi, -100, -20);
      lc.noise = static_cast<uint16_t>(static_cast<int16_t>(-95));
      lc.snr = static_cast<uint16_t>(std::max(0, lc.rssi + 95));
      uint8_t pkt[sizeof(KevHeader) + 16 + sizeof(LinkChangedData)] = {};
      KevHeader hdr{};
      hdr.total_size = sizeof pkt;
      hdr.vendor_code = kKevVendorApple;
      hdr.kev_class = kKevClassIeee80211;
      hdr.kev_subclass = kKevSubclass80211;
      hdr.id = g_kev_id_counter++;
      hdr.event_code = kEvtLinkChanged;
      memcpy(pkt, &hdr, sizeof hdr);
      memcpy(pkt + sizeof hdr, "en0", 4);
      memcpy(pkt + sizeof hdr + 16, &lc, sizeof lc);
      send(notify_fd, pkt, sizeof pkt, MSG_DONTWAIT | MSG_NOSIGNAL);
    }
  }
  *out = Sys::ok();
  return true;
}

void watch_route(int fd, int protocol) {
  std::lock_guard<std::mutex> hold(g_kev_lock);
  ensure_kev_watcher_locked();
  g_route_listeners.push_back({{fd}, protocol, g_shared->event_seq.load(std::memory_order_acquire)});
}

void duplicate_route(int from, int to) {
  std::lock_guard<std::mutex> hold(g_kev_lock);
  for (auto& r : g_route_listeners) {
    auto& fds = r.descriptors;
    if (std::find(fds.begin(), fds.end(), from) != fds.end()) {
      fds.push_back(to);
      return;
    }
  }
}

void on_fd_closed(int fd) {
  std::lock_guard<std::mutex> hold(g_kev_lock);
  std::erase_if(g_route_listeners, [&](RouteListener& r) {
    std::erase(r.descriptors, fd);
    return r.descriptors.empty();
  });
  std::erase_if(g_kev_sockets, [&](const KevSocket& s) {
    if (s.guest_fd != fd) return false;
    close(s.write_fd);
    return true;
  });
}

bool is_internal_fd(int fd) {
  if (fd < 0) return false;
  std::lock_guard<std::mutex> hold(g_kev_lock);
  for (const auto& s : g_kev_sockets)
    if (s.write_fd == fd) return true;
  return false;
}

bool handle_ioctl(int /*fd*/, uint32_t cmd, uint64_t arg, Sys* out) {
  if (!enabled()) return false;
  if (cmd == 0xc02869c9u || cmd == 0x802869c8u) {  // SIOCGA80211 / SIOCSA80211
    if (!arg || !vm::range_in_guest(arg, sizeof(A80211Req))) {
      *out = Sys::fail(d::EFAULT_);
      return true;
    }
    A80211Req req{};
    memcpy(&req, gp<void>(arg), sizeof req);
    req.if_name[15] = 0;
    if (strcmp(req.if_name, "en0") != 0) {
      *out = Sys::fail(d::ENXIO_);
      return true;
    }
    *out = cmd == 0xc02869c9u ? handle_get_a80211(arg, req) : handle_set_a80211(req);
    return true;
  }
  switch (cmd) {
    case 0x80206910u:  // SIOCSIFFLAGS
    case 0x8040691au:  // SIOCAIFADDR
    case 0x8080691au:  // SIOCAIFADDR_IN6
      *out = Sys::ok();
      return true;
    default:
      return false;
  }
}

void before_fork() {
  g_kev_lock.lock();
}

void after_fork(bool child) {
  if (child) {
    for (const auto& s : g_kev_sockets) close(s.write_fd);
    g_kev_sockets.clear();
    g_route_listeners.clear();
    g_kev_watching = false;
  }
  g_kev_lock.unlock();
}

}  // namespace idroid::wifi
