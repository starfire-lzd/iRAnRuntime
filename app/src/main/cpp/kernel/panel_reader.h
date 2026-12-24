// SPDX-License-Identifier: GPL-3.0-or-later

// The panel link's input reader, from MapleDroid-Next 40ae255 (bywanfeng, cherry-picked from
// c439f53). One reader per connection: take whatever is already queued, but never wait for
// another packet once this one is complete. A timestamp, a touch and a sensor sample written
// together used to take three recv calls; now one read delivers all of them.
#pragma once
#include "hostlink/protocol.h"
#include <cerrno>
#include <cstdint>
#include <cstring>

namespace idroid::hostlink {

constexpr uint32_t kDeviceMotionMagic = HL_DEVICE_MOTION_MAGIC;  // 'IDDM'
constexpr uint32_t kKeyboardMagic = HL_KEYBOARD_MAGIC;      // 'IDKB'
constexpr uint32_t kGamepadMagic = HL_GAMEPAD_MAGIC;       // 'IDGP'
constexpr uint32_t kGamepadDeviceMagic = HL_GAMEPAD_DEVICE_MAGIC; // 'IDGD'
constexpr uint32_t kMouseDeviceMagic = HL_MOUSE_DEVICE_MAGIC;   // 'IDMD'
constexpr uint32_t kMouseMagic = HL_MOUSE_MAGIC;         // 'IDMR'
constexpr uint32_t kPadTouchMagic = HL_PAD_TOUCH_MAGIC;      // 'IDGT'
// An external device's record: the 20-byte header, then DeviceInfo's uuid and name.
constexpr size_t kDeviceRecordSize = 20 + 40 + 128;

// Every record is 20 bytes but these.
constexpr size_t record_size(uint32_t magic) {
  switch (magic) {
    case kDeviceMotionMagic: return 48;  // magic + 10 floats + padding
    case kMouseMagic:
    case kGamepadMagic: return 32;
    case kPadTouchMagic: return 24;
    case kKeyboardMagic:
    case kMouseDeviceMagic:
    case kGamepadDeviceMagic: return kDeviceRecordSize;
    default: return 20;
  }
}

// One reader per connection. Take whatever is already queued, but never
// wait for another packet once this one is complete. See hostlink.h.
class PanelReader {
 public:
  template <typename Read>
  const uint8_t* next(Read read) {
    for (;;) {
      if (end_ - start_ >= 20) {
        const uint8_t* packet = data_ + start_;
        uint32_t magic;
        magic = hl_get_uint(packet, sizeof magic);
        const size_t size = record_size(magic);
        if (end_ - start_ >= size) {
          start_ += size;
          return packet;
        }
      }
      if (start_) {
        end_ -= start_;
        if (end_) memmove(data_, data_ + start_, end_);
        start_ = 0;
      }
      auto n = read(data_ + end_, sizeof data_ - end_);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) return nullptr;
      end_ += static_cast<size_t>(n);
    }
  }

  template <typename Read>
  bool payload(Read read, uint8_t* output, size_t size) {
    size_t buffered = end_ - start_;
    if (buffered > size) buffered = size;
    if (buffered) memcpy(output, data_ + start_, buffered);
    start_ += buffered;
    while (buffered < size) {
      auto n = read(output + buffered, size - buffered);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) return false;
      buffered += static_cast<size_t>(n);
    }
    return true;
  }

 private:
  uint8_t data_[512];
  size_t start_ = 0, end_ = 0;
};

}  // namespace idroid::hostlink
