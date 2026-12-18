// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once
#include <cstdint>

namespace idroid::commpage {
// Maps and fills both commpages. Call after vm::reserve_all().
void install(const char* backing_dir);
bool is_backing_fd(int fd);
uint32_t multiuser_config();
void set_multiuser_config(uint32_t flags);
// kIsMultiUserDevice from XNU osfmk/arm/cpu_capabilities.h.
inline constexpr uint32_t kIsMultiuserDevice = 0x80000000;
// mach_timebase_info: ticks * numer / denom = nanoseconds.
inline constexpr uint64_t kTimebaseNumer = 125, kTimebaseDenom = 3;
inline constexpr uint64_t kFrequency = 24000000;
uint64_t frequency();
uint64_t absolute_time();
void update_fast_time(bool allow);
// Moves the CPU quiescent counter on when its time has come. Called on guest traps (trap.cpp).
void quiescent_tick();
}  // namespace idroid::commpage
