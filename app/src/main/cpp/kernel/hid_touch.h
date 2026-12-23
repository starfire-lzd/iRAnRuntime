// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <array>
#include <cstdint>
#include <string_view>

namespace hid {
struct Field {
  unsigned offset = 0, bits = 0, maximum = 0;

  unsigned read(const unsigned char* bytes) const {
    unsigned value = 0;
    for (unsigned i = 0; i < bits; ++i)
      value |= ((bytes[(offset + i) / 8] >> ((offset + i) % 8)) & 1u) << i;
    return value;
  }
};

struct TouchReport {
  struct Finger { Field touch, x, y; };
  std::array<Finger, 5> fingers{};
  unsigned count = 0, bytes = 0, report_id = 0;

  // Parallel digitizer reports with one logical collection per contact.
  bool parse(std::string_view descriptor) {
    *this = {};
    unsigned page = 0, usage = 0, bits = 0, repeat = 0, maximum = 0, offset = 0, depth = 0;
    bool screen = false;
    for (size_t p = 0; p < descriptor.size();) {
      unsigned tag = static_cast<unsigned char>(descriptor[p++]);
      unsigned size = tag & 3;
      if (size == 3) size = 4;
      if (tag == 0xfe || size > descriptor.size() - p) return false;
      unsigned v = 0;
      for (unsigned i = 0; i < size; ++i)
        v |= static_cast<unsigned>(static_cast<unsigned char>(descriptor[p++])) << (8 * i);
      switch (tag & 0xfc) {
        case 0x04: page = v; break;
        case 0x08: usage = v; break;
        case 0x24: maximum = v; break;
        case 0x74: bits = v; break;
        case 0x94: repeat = v; break;
        case 0x84:
          if (offset || !v || v > 255) return false;
          report_id = v;
          offset = 8;
          break;
        case 0xa0:
          if (!depth && page == 13 && usage == 4) screen = true;
          else if (screen && page == 13 && usage == 0x22) {
            if (count == fingers.size()) return false;
            ++count;
          } else return false;
          ++depth;
          break;
        case 0xc0:
          if (!depth) return false;
          --depth;
          break;
        case 0x80:
          if (!bits || bits > 32 || !repeat || repeat > 512 || offset + bits * repeat > 4096)
            return false;
          if (depth == 2 && count && repeat == 1 && (v & 7) == 2) {
            auto& f = fingers[count - 1];
            Field field{offset, bits, maximum};
            if (page == 13 && (usage == 0x33 || usage == 0x42)) f.touch = field;
            if (page == 1 && usage == 0x30) f.x = field;
            if (page == 1 && usage == 0x31) f.y = field;
          }
          offset += bits * repeat;
          break;
      }
      if ((tag & 12) == 0) usage = 0;
    }
    for (unsigned i = 0; i < count; ++i)
      if (!fingers[i].touch.bits || !fingers[i].x.maximum || !fingers[i].y.maximum) return false;
    bytes = (offset + 7) / 8;
    return count && !depth;
  }
};
}  // namespace hid
