// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstddef>
#include <cstdint>

namespace idroid::wifi { struct NetworkReport; }
namespace idroid::trap {
// NetworkLink writes one network-v4 record per IPv4 address. The low bit is
// the original default-route flag. Bits 1..4 and the high 24 bits (ifindex)
// follow tiann/iDroid #1685. Only a matching record can describe this path.
struct NetworkRoute {
  uint32_t addr = 0, mask = 0, gateway = 0;  // network byte order
  uint32_t flags = 0;  // host byte order
  bool published = false;
  bool operator==(const NetworkRoute&) const = default;

  // NECP follows the effective UDP route, not full IPv4 prefix coverage.
  // A working default VPN may deliberately exclude multicast/reserved ranges.
  // Saved metadata alone can never bring the path up.
  bool routed() const { return addr != 0; }
  bool expensive() const { return (flags & 0x60) == 0x60; }  // cost known and metered
  // Keep the Wi-Fi control plane while cellular carries the data path.
  int32_t media(bool wifi_bridge) const {
    return wifi_bridge && functional_type() != 5 ? 0x80 : 0x20;
  }
  uint32_t functional_type() const {  // IFRTYPE_FUNCTIONAL_* in XNU bsd/net/if.h
    if (!(flags & 4)) return 0;
    switch (flags & (2 | 8 | 16)) {
      case 2: return 3;   // Wi-Fi
      case 8: return 5;   // cellular
      case 16: return 2;  // wired
      default: return 0;  // VPN or ambiguous transport
    }
  }
};
NetworkRoute network_route();  // Default path for unscoped traffic.
struct NetworkSnapshot {
  NetworkRoute en0, other;
  bool managed = false;
  bool powered = false, linked = false;
  uint32_t en0_flags() const {
    if (!managed) return en0.addr ? 0x8863 : 0x8822;
    return linked ? 0x8863 : powered ? 0x8823 : 0x8822;
  }
  bool operator==(const NetworkSnapshot&) const = default;
  const char* other_name() const {
    if (other.flags & 128) return "utun0";
    return other.functional_type() == 5 ? "pdp_ip0" : "en1";
  }
  uint32_t other_type() const { return (other.flags & (8 | 128)) ? 0x17 : 6; }
  uint32_t other_flags() const { return other_type() == 6 ? 0x8863 : 0x8051; }
  uint32_t default_index() const { return other.addr ? 5 : 4; }
  NetworkRoute primary() const {
    if (other.addr) return other;
    return !managed || (en0.flags & 1) ? en0 : NetworkRoute{};
  }
};
NetworkSnapshot network_snapshot();
NetworkSnapshot reported_paths(const wifi::NetworkReport& report);
void init_interfaces();
void set_listener_interface(const char* name);
enum AgentOption : unsigned {
  kAgentRegister = 1, kAgentUnregister = 2, kAgentUpdate = 3, kAgentUseCount = 16,
  kAgentSessionMode = 28, kAgentUnregisterAll = 29,
};
struct AgentSession {
  uint64_t owner = 0;
  bool multiple = false;
};
int copy_agent(const uint8_t* uuid, uint8_t* out, size_t size);
int agent_option(AgentSession& session, unsigned op, void* data, uint32_t size, bool get);
void agent_close(AgentSession& session);
void agent_process_exit(int32_t pid);
struct AgentPolicy {
  uint32_t id, order, skip, uid;
  uint32_t conditions, negative;
  uint8_t result, uuid[16];
  bool exact;
  char interface[16], domain[256], entitlement[160], agent_domain[32], agent_type[32];
};
struct PolicyClient {
  uint32_t uid, bound;
  char domain[256];
};
struct PathAgent {
  uint32_t generation;
  uint8_t uuid[16];
};
void apply_agent_policies(uint64_t session, const AgentPolicy* rules, unsigned count, uint32_t priority = 10);
uint32_t agent_generation();
unsigned path_agents(const PolicyClient& client, const char* executable, uint32_t index, const char* interface,
                     PathAgent* result, unsigned capacity, bool& blocked);
void interface_transition(const NetworkSnapshot& previous, const NetworkSnapshot& current,
                          void (*emit)(const void*, uint32_t));
}  // namespace idroid::trap
