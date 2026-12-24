// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <atomic>
#include <cstdint>

namespace idroid::proc {

// Counts guest user execution, excluding host syscalls and bridge workers.
// Sequential consistency pairs entry with publication of a suspension request:
// either entry observes the request or the suspender observes the active guest.
class ProcessExecution {
 public:
  bool enter(const int32_t& requests) {
    active_.fetch_add(1, std::memory_order_seq_cst);
    if (__atomic_load_n(&requests, __ATOMIC_SEQ_CST) == 0) return true;
    active_.fetch_sub(1, std::memory_order_seq_cst);
    return false;
  }
  bool leave() { return active_.fetch_sub(1, std::memory_order_seq_cst) == 1; }
  uint32_t active() const { return active_.load(std::memory_order_seq_cst); }

 private:
  std::atomic<uint32_t> active_{0};
};

}  // namespace idroid::proc
