// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstdint>
namespace idroid::proc {
// Percent of one logical CPU, across all threads; zero disables accounting.
class CpuUsageBudget {
 public:
  bool sample(uint64_t wall_ns, uint64_t process_cpu_ns, uint32_t percent);
  void reset();
 private:
  uint64_t wall_ = 0, cpu_ = 0;
  int64_t tokens_ = 0;
  uint32_t percent_ = 0;
};
}
