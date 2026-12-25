// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>
#include <cstring>
#include <utility>
#include <vector>

namespace idroid::loader {

// 24B156 CoreMotion encodes the sensor masks as MOVZ immediates in its
// platform switch. Bit 4 is the pressure sensor, including the two masks
// whose low bit is subsequently supplied by CINC.
inline bool motion_capabilities(uint64_t image, uint64_t text, uint64_t size,
                                const char* build, bool barometer,
                                std::vector<std::pair<uint64_t, uint32_t>>& words) {
  if (barometer) return true;
  if (strcmp(build, "24B156")) return false;
  constexpr struct { unsigned offset; uint32_t mov; } masks[] = {
      {0x8430, 0x528002e0}, {0x845c, 0x528006c8}, {0x8464, 0x528003e0},
      {0x8488, 0x528002c8}, {0x8494, 0x528007e0},
  };
  for (auto m : masks) {
    uint64_t address = image + m.offset;
    if (address < text || address + 4 > text + size ||
        *reinterpret_cast<const uint32_t*>(address) != m.mov) return false;
  }
  for (auto m : masks)
    words.emplace_back(image + m.offset, m.mov & ~(0x10u << 5));
  return true;
}

}  // namespace idroid::loader
