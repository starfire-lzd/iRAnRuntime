// SPDX-License-Identifier: GPL-3.0-or-later

// Host Wi-Fi bridge for iOS's en0 control plane (Apple80211 ioctls and Darwin
// PF_SYSTEM SYSPROTO_EVENT delivery). The Android app streams live Wi-Fi state
// and nearby scan tables over --wifi-socket and triggers fresh scans on guest
// scan requests; ikernel keeps the latest snapshot in the shared arena so
// wifid, configd, and SpringBoard observe the same state.
#pragma once
#include "hostlink/protocol.h"
#include <atomic>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <cstring>

#include "trap.h"

namespace idroid::wifi {

inline constexpr uint32_t kReportMagic = HL_WIFI_REPORT_MAGIC;   // 'IDWF'
inline constexpr uint32_t kScanMagic = HL_WIFI_SCAN_MAGIC;     // 'IDWS'
inline constexpr uint32_t kTimedScanMagic = HL_WIFI_TIMED_SCAN_MAGIC; // 'IDWT'
inline constexpr size_t kLegacyScanEntrySize = 564;
inline constexpr size_t kTimedScanEntrySize = 580;
inline constexpr uint32_t kCommandMagic = HL_WIFI_COMMAND_MAGIC;  // 'IDWC'
inline constexpr uint32_t kDiscoveryMagic = HL_WIFI_DISCOVERY_MAGIC; // 'IDWD'
inline constexpr uint32_t kP2pMagic = HL_WIFI_P2P_MAGIC;       // 'IDWP'

inline constexpr size_t kMaxScanResults = 64;
inline constexpr size_t kMaxScanIeBytes = 512;
inline constexpr size_t kMaxDiscoveryResults = 16;
inline constexpr uint32_t kReportFlagApActive = 1;
inline constexpr uint32_t kReportFlagP2pGroup = 1;       // Report::reserved[1] bit 0
inline constexpr uint32_t kReportFlagP2pGroupOwner = 2;  // Report::reserved[1] bit 1
inline constexpr uint32_t kReportFlagP2pDiscovering = 4; // Report::reserved[1] bit 2

// Host-reported Wi-Fi security classification carried in Report::security and ScanEntry::security.
enum Security : uint8_t {
  kSecUnknown = 0,
  kSecOpen = 1,
  kSecWep = 2,
  kSecWpa2Psk = 3,
  kSecWpa3Sae = 4,
  kSecEap = 5,
};

// Fixed-size payload following the 4-byte 'IDWF' magic on the Wi-Fi host link.
// All fields are little-endian except ipv4_addr / ipv4_mask / ipv4_gw (network byte order).
struct Report {
  uint32_t powered;     // 1 = Wi-Fi radio on, 0 = off
  uint32_t associated;  // 1 = connected to an AP, 0 = idle
  int32_t rssi;         // dBm (e.g. -55), 0 if unknown
  uint32_t frequency;   // MHz (e.g. 2437, 5180), 0 if unknown
  uint32_t link_speed;  // Mbps (e.g. 866), 0 if unknown
  uint32_t ipv4_addr;   // network byte order, 0 if none
  uint32_t ipv4_mask;   // network byte order, 0 if none
  uint32_t ipv4_gw;     // network byte order, 0 if none
  uint32_t ssid_len;    // 0..32
  uint8_t ssid[32];     // UTF-8 SSID bytes
  uint8_t bssid[6];     // AP MAC address
  uint8_t security;     // Security enum value (0 = unknown)
  uint8_t reserved0;    // padding for 4-byte alignment
  uint32_t reserved[2]; // word 0: AP, link metadata, default path, host ifindex at bit 8
  bool has_interface() const { return reserved[0] & 2; }
  bool linked() const { return powered && associated; }
  bool is_default() const { return linked() && (reserved[0] & 4); }
  uint32_t ifindex() const { return linked() ? reserved[0] >> 8 : 0; }
  bool on_link(uint32_t destination) const {
    return linked() && ipv4_addr && ipv4_mask && ((destination ^ ipv4_addr) & ipv4_mask) == 0;
  }
};
static_assert(sizeof(Report) == 84);

// A host-authorized association wait retains identity only, never authentication material.
struct AssociationWait {
  bool active = false;
  uint32_t request = 0, result = 0;
  bool available = false;
  bool acknowledge(uint32_t seq, uint32_t status) {
    if (!active || !request || seq != request) return false;
    available = status == 1;
    if (!available) { active = false; result = 2; }
    return true;
  }
  uint8_t ssid[32]{}, bssid[6]{};
  uint32_t ssid_len = 0;
  uint8_t security = kSecUnknown;
  uint64_t deadline_ms = 0;
  void start(const uint8_t* name, uint32_t len, const uint8_t* mac, uint8_t auth, uint64_t now) {
    *this = {};
    active = true;
    ssid_len = len;
    memcpy(ssid, name, len);
    memcpy(bssid, mac, 6);
    security = auth;
    deadline_ms = now + 30000;
  }
  const char* reason(const Report& r, bool online) const {
    static constexpr uint8_t zero[6]{};
    if (!online || !r.powered || !r.associated || !r.frequency || !r.ipv4_addr ||
        memcmp(r.bssid, zero, 6) == 0) return "link_unavailable";
    if (r.ssid_len != ssid_len || memcmp(r.ssid, ssid, ssid_len)) return "ssid_mismatch";
    if (memcmp(bssid, zero, 6) && memcmp(r.bssid, bssid, 6)) return "bssid_mismatch";
    if (security != kSecUnknown && r.security != security) return "auth_mismatch";
    return "matched";
  }
  // 1 = actual host match, 2 = timeout, 0 = still waiting or already completed.
  int update(const Report& r, bool online, uint64_t now) {
    if (!active) return 0;
    if (now >= deadline_ms) { active = false; return result = 2; }
    if (request && !available) return 0;
    if (!strcmp(reason(r, online), "matched")) { active = false; return result = 1; }
    return 0;
  }
};
void association_tick();
void join_result(uint32_t seq, uint32_t status);
inline constexpr uint32_t kJoinResultMagic = HL_WIFI_JOIN_RESULT_MAGIC;  // IDWJ

// The first 564 bytes are the legacy wire entry. IDWT appends two unaligned u64s:
// observation boot microseconds and Java sampled boot nanoseconds. Internal times
// below are normalized at receipt and copied unchanged with cached snapshots.
// Scan batches have u32 magic, u32 scan_seq, u32 count, followed by wire entries.
struct ScanEntry {
  int32_t rssi;
  uint32_t frequency;
  uint16_t capability;    // 802.11 capability info (0 = synthesize from security)
  uint8_t security;       // Security enum value
  uint8_t ssid_len;       // 0..32
  uint8_t ssid[32];
  uint8_t bssid[6];
  uint16_t ie_len;        // 0..kMaxScanIeBytes (0 = synthesize minimal IEs)
  uint8_t ies[kMaxScanIeBytes];
  uint64_t observed_boot_ns;
  uint64_t guest_timestamp_ns;
};
static_assert(offsetof(ScanEntry, ies) + kMaxScanIeBytes == kLegacyScanEntrySize);

inline void set_scan_time(ScanEntry& e, uint64_t observed_us, uint64_t sampled_boot_ns,
                          uint64_t boot_now_ns, uint64_t guest_now_ns) {
  if (!observed_us || observed_us > UINT64_MAX / 1000) return;
  const uint64_t observed_ns = observed_us * 1000;
  if (observed_ns > sampled_boot_ns || sampled_boot_ns > boot_now_ns) return;
  e.observed_boot_ns = observed_ns;
  const uint64_t age = boot_now_ns - observed_ns;
  e.guest_timestamp_ns = age < guest_now_ns ? guest_now_ns - age : 0;
}

inline ScanEntry decode_scan_entry(const uint8_t* row, bool timed, uint64_t boot_ns,
                                   uint64_t guest_ns) {
  ScanEntry entry{};
  memcpy(&entry, row, kLegacyScanEntrySize);
  if (timed) {
    uint64_t observed_us, sampled_ns;
    memcpy(&observed_us, row + kLegacyScanEntrySize, 8);
    memcpy(&sampled_ns, row + kLegacyScanEntrySize + 8, 8);
    set_scan_time(entry, observed_us, sampled_ns, boot_ns, guest_ns);
  }
  return entry;
}

inline uint32_t scan_age_ms(const ScanEntry& e, uint64_t boot_now_ns) {
  if (!e.observed_boot_ns || e.observed_boot_ns > boot_now_ns) return UINT32_MAX;
  const uint64_t ms = (boot_now_ns - e.observed_boot_ns) / 1000000;
  return ms > UINT32_MAX ? UINT32_MAX : static_cast<uint32_t>(ms);
}

// iOS 24B156 background scan configuration. Unknown policy bits are retained.
struct BackgroundScanConfig {
  uint8_t bytes[8240]{};
  uint32_t word(size_t offset) const {
    uint32_t value;
    memcpy(&value, bytes + offset, sizeof value);
    return value;
  }
  bool valid() const {
    if (word(0) != 1 || word(4) > 16 || word(0x388) > 360 || word(0xd64) > 399)
      return false;
    for (uint32_t i = 0; i < word(4); ++i)
      if (word(8 + i * 56) != 1 || word(12 + i * 56) > 32) return false;
    return true;
  }
  bool enabled() const { return word(4) || word(0x388); }
  bool matches(const ScanEntry& entry, uint32_t channel) const {
    bool network = !word(4) && !word(0x388);
    for (uint32_t i = 0; i < word(4); ++i) {
      size_t base = 8 + i * 56;
      int32_t threshold = static_cast<int32_t>(word(base + 0x34));
      if (!(bytes[base + 0x30] & 8) && word(base + 4) == entry.ssid_len &&
          !memcmp(bytes + base + 8, entry.ssid, entry.ssid_len) &&
          (threshold >= 0 || entry.rssi >= threshold)) network = true;
    }
    for (uint32_t i = 0; i < word(0x388); ++i)
      if (!memcmp(bytes + 0x38c + i * 7, entry.bssid, 6)) network = true;
    if (!network) return false;
    if (!word(0xd64)) return true;
    for (uint32_t i = 0; i < word(0xd64); ++i)
      if (word(0xd68 + i * 12 + 4) == channel) return true;
    return false;
  }
};
static_assert(sizeof(BackgroundScanConfig) == 8240);

// The bridge replies serially with its own scan counter, not Command::seq.
struct ScanFlight {
  enum Reply { Discard, Foreground, Background };
  uint32_t sequence = 0;
  bool in_flight = false;
  bool foreground = false;
  bool cancelled = false;
  bool pending_foreground = false;
  void start(bool user_request) {
    in_flight = true;
    foreground = user_request;
    cancelled = false;
  }
  void request_foreground() {
    if (in_flight) {
      cancelled = true;
      pending_foreground = true;
    }
  }
  void abort() {
    cancelled = true;
    pending_foreground = false;
  }
  Reply complete() {
    Reply reply = !in_flight || cancelled ? Discard : foreground ? Foreground : Background;
    in_flight = false;
    sequence = 0;
    return reply;
  }
};

enum CommandOp : uint32_t {
  kCmdNone = 0,
  kCmdScan = 1,
  kCmdJoin = 2,
  kCmdDisconnect = 3,
  kCmdStartAp = 4,
  kCmdStopAp = 5,
  kCmdP2pDiscover = 6,
  kCmdP2pStopDiscover = 7,
  kCmdP2pConnect = 8,
  kCmdP2pStartGroup = 9,
  kCmdP2pStopGroup = 10,
  kCmdP2pQuery = 11,
  kCmdBrowse = 12,  // arg: enable, service type in the 32-byte name field
};

// Fixed-size server-to-client control command sent over --wifi-socket.
struct Command {
  uint32_t magic;       // kCommandMagic ('IDWC')
  uint32_t seq;         // monotonic command sequence (> 0)
  uint32_t op;          // CommandOp
  uint32_t arg;         // kCmdJoin: preferred MHz (0 = unspecified); other ops: operation argument
  uint8_t ssid_len;     // 0..32, kCmdJoin
  uint8_t security;     // Security enum, kCmdJoin
  uint8_t bssid[6];     // optional AP lock, all zero = any
  uint8_t passphrase_len;  // 0..64, kCmdJoin
  uint8_t reserved0[3];
  uint8_t ssid[32];
  uint8_t passphrase[64];
};
static_assert(sizeof(Command) == 124);


// One host-discovered Bonjour/mDNS service (IDWD header: u32 magic, u32 seq, u32 count).
struct DiscoveryEntry {
  char host[128];     // resolved host name (for example Apple-TV.local)
  char name[64];      // Bonjour service instance name
  char type[48];      // service type (for example _airplay._tcp)
  uint32_t ipv4;      // network byte order, 0 if unresolved
  uint16_t port;      // host byte order
  uint16_t reserved;
};
static_assert(sizeof(DiscoveryEntry) == 248);

// Host-reported Wi-Fi Direct / P2P group state ('IDWP', fields after magic).
// flags: bit 0 group formed, bit 1 this device is GO, bit 2 discovering, bit 3 client connected.
struct P2pInfo {
  uint32_t flags;
  uint32_t ssid_len;      // 0..32
  uint8_t ssid[32];
  uint8_t passphrase[64];
  uint8_t owner[6];       // GO device address
  uint8_t client[6];      // connected client address (client mode: this device)
  uint32_t frequency;     // MHz
  uint32_t peer_count;    // discovered peers
  char ifname[16];        // p2p-wlan0-0 etc
};
static_assert(sizeof(P2pInfo) == 140);

// Allocates shared arena state; call once before the first fork.
void init();
bool load_profile(int fd);

// Marks the Wi-Fi bridge active (called when --wifi-socket is given, before iokit::init()).
void enable();
bool enabled();

// Tracks whether the Android WifiLink client is currently attached to --wifi-socket.
void set_client_connected(bool connected);

// Waits briefly for the host's first Wi-Fi report after the listener starts.
bool wait_for_report();
bool wait_for_report_until(std::chrono::steady_clock::time_point deadline);

// Updates the shared Wi-Fi state and emits Darwin kernel events on transitions.
inline constexpr uint32_t kNetworkMagic = HL_WIFI_NETWORK_MAGIC;  // IDWN
struct DefaultRoute {
  uint32_t addr, mask, gateway, flags;
};
struct NetworkReport {
  Report link;
  DefaultRoute primary;
};
static_assert(sizeof(NetworkReport) == 100);
void report(const Report& r, DefaultRoute primary = {});
void network_snapshot(NetworkReport* out);
// The host broker owns Android Network access; zero clears the socket's selection.
void set_socket_binding_path(const char* path);
int bind_socket_network(int fd, uint32_t host_index);
void watch_route(int fd, int protocol);
void duplicate_route(int from, int to);

// Replaces the shared nearby-AP scan table and delivers KEV_IEEE80211 SCAN_DONE.
void report_scans(uint32_t scan_seq, const ScanEntry* entries, size_t count);

// Replaces the host-discovered Bonjour/mDNS service table.
bool browse_service(const char* type, bool enable);
void report_discovery(uint32_t seq, const DiscoveryEntry* entries, size_t count);

// Stores the latest host P2P group state.
void report_p2p(const P2pInfo& info);

// Copies the latest P2P state (zeroed when none has arrived).
void p2p_info(P2pInfo* out);
bool p2p_active();

// Queues a P2P control command for the Android bridge (used by native callers and diagnostics).
bool enqueue_p2p_command(uint32_t op, uint32_t arg, const uint8_t* bssid,
                         const char* ssid, const char* passphrase);

// Resolves a host name from the host-discovered mDNS table (ipv4 is network byte order).
bool resolve_mdns(const char* name, size_t len, uint32_t* ipv4);

// Copies the host-discovered Bonjour service table (at most max entries).
size_t list_discovery(DiscoveryEntry* out, size_t max);

// Command queue hooks used by hostlink::serve_wifi to forward SIOCSA80211 requests.
std::atomic<uint32_t>* cmd_generation();
uint32_t latest_command_seq();
void wake_cmd_watchers();
bool next_command(uint32_t after_seq, Command* out, uint32_t* new_cursor);

// Copies the latest Wi-Fi snapshot (returns a sensible fallback if no report arrived yet).
void current(Report* out);
bool powered();
bool associated();
bool ap_active();

// Fork hooks for per-process kernel-event socket state.
void before_fork();
void after_fork(bool child);

// Opens a PF_SYSTEM / SYSPROTO_EVENT socketpair delivering Apple80211 + network events.
int open_kev_socket();
bool set_kev_filter(int fd, uint64_t arg, trap::Sys* out);
void on_fd_closed(int fd);
bool is_internal_fd(int fd);

// Handles Apple80211 ioctls (SIOCGA80211 / SIOCSA80211) and interface write acks.
// Returns true if handled.
bool handle_ioctl(int fd, uint32_t cmd, uint64_t arg, trap::Sys* out);

}  // namespace idroid::wifi
