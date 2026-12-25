// SPDX-License-Identifier: GPL-3.0-or-later
#include "protocol.h"
#include <string.h>

uint64_t hl_get_uint(const uint8_t *data, size_t bytes) {
    uint64_t value = 0;
    for (size_t i = 0; i < bytes; ++i) value |= (uint64_t)data[i] << (8 * i);
    return value;
}
void hl_put_uint(uint8_t *data, uint64_t value, size_t bytes) {
    for (size_t i = 0; i < bytes; ++i) data[i] = (uint8_t)(value >> (8 * i));
}

size_t hl_size_BluetoothPeer(const HL_BluetoothPeer *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1346520137) return 0;
    size += 4;
    size += 8;
    return size;
}

size_t hl_read_BluetoothPeer(const uint8_t *data, size_t length, HL_BluetoothPeer *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (8 > length - position) return 0;
    value->address = (uint64_t)hl_get_uint(data + position, 8);
    position += 8;
    return hl_size_BluetoothPeer(value) == position ? position : 0;
}

size_t hl_write_BluetoothPeer(uint8_t *data, size_t capacity, const HL_BluetoothPeer *value) {
    size_t size = hl_size_BluetoothPeer(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->address, 8);
    position += 8;
    return position;
}

size_t hl_size_BatteryReport(const HL_BatteryReport *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1413629001) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_BatteryReport(const uint8_t *data, size_t length, HL_BatteryReport *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->percent = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->status = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->plugged = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->present = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->temperature = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->voltage = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->current = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->charge = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->cycles = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_BatteryReport(value) == position ? position : 0;
}

size_t hl_write_BatteryReport(uint8_t *data, size_t capacity, const HL_BatteryReport *value) {
    size_t size = hl_size_BatteryReport(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->percent, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->status, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->plugged, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->present, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->temperature, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->voltage, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->current, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->charge, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->cycles, 4);
    position += 4;
    return position;
}

size_t hl_size_LocationReport(const HL_LocationReport *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1129071689) return 0;
    size += 4;
    size += 8;
    size += 8;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 8;
    return size;
}

size_t hl_read_LocationReport(const uint8_t *data, size_t length, HL_LocationReport *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (8 > length - position) return 0;
    uint64_t latitudeBits = (uint64_t)hl_get_uint(data + position, 8);
    memcpy(&value->latitude, &latitudeBits, 8);
    position += 8;
    if (8 > length - position) return 0;
    uint64_t longitudeBits = (uint64_t)hl_get_uint(data + position, 8);
    memcpy(&value->longitude, &longitudeBits, 8);
    position += 8;
    if (4 > length - position) return 0;
    uint32_t altitudeBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->altitude, &altitudeBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t horizontalAccuracyBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->horizontalAccuracy, &horizontalAccuracyBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t verticalAccuracyBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->verticalAccuracy, &verticalAccuracyBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t speedBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->speed, &speedBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t courseBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->course, &courseBits, 4);
    position += 4;
    if (8 > length - position) return 0;
    value->bootTimeNanos = (uint64_t)hl_get_uint(data + position, 8);
    position += 8;
    return hl_size_LocationReport(value) == position ? position : 0;
}

size_t hl_write_LocationReport(uint8_t *data, size_t capacity, const HL_LocationReport *value) {
    size_t size = hl_size_LocationReport(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    uint64_t latitudeBits;
    memcpy(&latitudeBits, &value->latitude, 8);
    hl_put_uint(data + position, latitudeBits, 8);
    position += 8;
    uint64_t longitudeBits;
    memcpy(&longitudeBits, &value->longitude, 8);
    hl_put_uint(data + position, longitudeBits, 8);
    position += 8;
    uint32_t altitudeBits;
    memcpy(&altitudeBits, &value->altitude, 4);
    hl_put_uint(data + position, altitudeBits, 4);
    position += 4;
    uint32_t horizontalAccuracyBits;
    memcpy(&horizontalAccuracyBits, &value->horizontalAccuracy, 4);
    hl_put_uint(data + position, horizontalAccuracyBits, 4);
    position += 4;
    uint32_t verticalAccuracyBits;
    memcpy(&verticalAccuracyBits, &value->verticalAccuracy, 4);
    hl_put_uint(data + position, verticalAccuracyBits, 4);
    position += 4;
    uint32_t speedBits;
    memcpy(&speedBits, &value->speed, 4);
    hl_put_uint(data + position, speedBits, 4);
    position += 4;
    uint32_t courseBits;
    memcpy(&courseBits, &value->course, 4);
    hl_put_uint(data + position, courseBits, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->bootTimeNanos, 8);
    position += 8;
    return position;
}

size_t hl_size_TorchRequest(const HL_TorchRequest *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1381254217) return 0;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_TorchRequest(const uint8_t *data, size_t length, HL_TorchRequest *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->operation = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t levelBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->level, &levelBits, 4);
    position += 4;
    return hl_size_TorchRequest(value) == position ? position : 0;
}

size_t hl_write_TorchRequest(uint8_t *data, size_t capacity, const HL_TorchRequest *value) {
    size_t size = hl_size_TorchRequest(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->operation, 4);
    position += 4;
    uint32_t levelBits;
    memcpy(&levelBits, &value->level, 4);
    hl_put_uint(data + position, levelBits, 4);
    position += 4;
    return position;
}

size_t hl_size_TorchStatus(const HL_TorchStatus *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1398031433) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_TorchStatus(const uint8_t *data, size_t length, HL_TorchStatus *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->flags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->maxStrength = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t levelBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->level, &levelBits, 4);
    position += 4;
    return hl_size_TorchStatus(value) == position ? position : 0;
}

size_t hl_write_TorchStatus(uint8_t *data, size_t capacity, const HL_TorchStatus *value) {
    size_t size = hl_size_TorchStatus(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->flags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->maxStrength, 4);
    position += 4;
    uint32_t levelBits;
    memcpy(&levelBits, &value->level, 4);
    hl_put_uint(data + position, levelBits, 4);
    position += 4;
    return position;
}

size_t hl_size_Volume(const HL_Volume *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1280721993) return 0;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_Volume(const uint8_t *data, size_t length, HL_Volume *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t levelBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->level, &levelBits, 4);
    position += 4;
    return hl_size_Volume(value) == position ? position : 0;
}

size_t hl_write_Volume(uint8_t *data, size_t capacity, const HL_Volume *value) {
    size_t size = hl_size_Volume(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    uint32_t levelBits;
    memcpy(&levelBits, &value->level, 4);
    hl_put_uint(data + position, levelBits, 4);
    position += 4;
    return position;
}

size_t hl_size_VolumeReplay(const HL_VolumeReplay *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1381385289) return 0;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_VolumeReplay(const uint8_t *data, size_t length, HL_VolumeReplay *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t levelBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->level, &levelBits, 4);
    position += 4;
    return hl_size_VolumeReplay(value) == position ? position : 0;
}

size_t hl_write_VolumeReplay(uint8_t *data, size_t capacity, const HL_VolumeReplay *value) {
    size_t size = hl_size_VolumeReplay(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    uint32_t levelBits;
    memcpy(&levelBits, &value->level, 4);
    hl_put_uint(data + position, levelBits, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelInput(const HL_PanelInput *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelInput(const uint8_t *data, size_t length, HL_PanelInput *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->a = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->b = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->c = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->d = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelInput(value) == position ? position : 0;
}

size_t hl_write_PanelInput(uint8_t *data, size_t capacity, const HL_PanelInput *value) {
    size_t size = hl_size_PanelInput(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->a, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->b, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->c, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->d, 4);
    position += 4;
    return position;
}

size_t hl_size_ForegroundInput(const HL_ForegroundInput *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1195787337) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t bundleSize = 1;
    if (bundleSize > 512) return 0;
    if ((uint64_t)value->length && bundleSize > 512 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize > SIZE_MAX - size) return 0;
    size += bundleSize;
    return size;
}

size_t hl_read_ForegroundInput(const uint8_t *data, size_t length, HL_ForegroundInput *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved0 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved1 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved2 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 512) return 0;
    if ((uint64_t)value->length && bundleSize > 512 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize > length - position) return 0;
    value->bundle = data + position;
    position += bundleSize;
    return hl_size_ForegroundInput(value) == position ? position : 0;
}

size_t hl_write_ForegroundInput(uint8_t *data, size_t capacity, const HL_ForegroundInput *value) {
    size_t size = hl_size_ForegroundInput(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved0, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved1, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved2, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 512) return 0;
    if ((uint64_t)value->length && bundleSize > 512 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize && !value->bundle) return 0;
    if (bundleSize) memcpy(data + position, value->bundle, bundleSize);
    position += bundleSize;
    return position;
}

size_t hl_size_PanelOutput(const HL_PanelOutput *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelOutput(const uint8_t *data, size_t length, HL_PanelOutput *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->width = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->height = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelOutput(value) == position ? position : 0;
}

size_t hl_write_PanelOutput(uint8_t *data, size_t capacity, const HL_PanelOutput *value) {
    size_t size = hl_size_PanelOutput(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->width, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->height, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelFrame(const HL_PanelFrame *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1111901257) return 0;
    size += 4;
    if (value->width < 1) return 0;
    if (value->width > 8192) return 0;
    size += 4;
    if (value->height < 1) return 0;
    if (value->height > 8192) return 0;
    size += 4;
    size += 4;
    size_t pixelsSize = 4;
    if (pixelsSize > 268435456) return 0;
    if ((uint64_t)value->width && pixelsSize > 268435456 / (uint64_t)value->width) return 0;
    pixelsSize *= (uint64_t)value->width;
    if ((uint64_t)value->height && pixelsSize > 268435456 / (uint64_t)value->height) return 0;
    pixelsSize *= (uint64_t)value->height;
    if (pixelsSize > SIZE_MAX - size) return 0;
    size += pixelsSize;
    return size;
}

size_t hl_read_PanelFrame(const uint8_t *data, size_t length, HL_PanelFrame *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->width = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->height = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t pixelsSize = 4;
    if (pixelsSize > 268435456) return 0;
    if ((uint64_t)value->width && pixelsSize > 268435456 / (uint64_t)value->width) return 0;
    pixelsSize *= (uint64_t)value->width;
    if ((uint64_t)value->height && pixelsSize > 268435456 / (uint64_t)value->height) return 0;
    pixelsSize *= (uint64_t)value->height;
    if (pixelsSize > length - position) return 0;
    value->pixels = data + position;
    position += pixelsSize;
    return hl_size_PanelFrame(value) == position ? position : 0;
}

size_t hl_write_PanelFrame(uint8_t *data, size_t capacity, const HL_PanelFrame *value) {
    size_t size = hl_size_PanelFrame(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->width, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->height, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    size_t pixelsSize = 4;
    if (pixelsSize > 268435456) return 0;
    if ((uint64_t)value->width && pixelsSize > 268435456 / (uint64_t)value->width) return 0;
    pixelsSize *= (uint64_t)value->width;
    if ((uint64_t)value->height && pixelsSize > 268435456 / (uint64_t)value->height) return 0;
    pixelsSize *= (uint64_t)value->height;
    if (pixelsSize && !value->pixels) return 0;
    if (pixelsSize) memcpy(data + position, value->pixels, pixelsSize);
    position += pixelsSize;
    return position;
}

size_t hl_size_PanelControl(const HL_PanelControl *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1347306569) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelControl(const uint8_t *data, size_t length, HL_PanelControl *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->version = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->enabled = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved0 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved1 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelControl(value) == position ? position : 0;
}

size_t hl_write_PanelControl(uint8_t *data, size_t capacity, const HL_PanelControl *value) {
    size_t size = hl_size_PanelControl(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->version, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->enabled, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved0, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved1, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelTouch(const HL_PanelTouch *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1129595977) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelTouch(const uint8_t *data, size_t length, HL_PanelTouch *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->finger = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->phase = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t xBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->x, &xBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t yBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->y, &yBits, 4);
    position += 4;
    return hl_size_PanelTouch(value) == position ? position : 0;
}

size_t hl_write_PanelTouch(uint8_t *data, size_t capacity, const HL_PanelTouch *value) {
    size_t size = hl_size_PanelTouch(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->finger, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->phase, 4);
    position += 4;
    uint32_t xBits;
    memcpy(&xBits, &value->x, 4);
    hl_put_uint(data + position, xBits, 4);
    position += 4;
    uint32_t yBits;
    memcpy(&yBits, &value->y, 4);
    hl_put_uint(data + position, yBits, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelText(const HL_PanelText *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1481917513) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > SIZE_MAX - size) return 0;
    size += textSize;
    return size;
}

size_t hl_read_PanelText(const uint8_t *data, size_t length, HL_PanelText *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->session = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->operation = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved2 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > length - position) return 0;
    value->text = data + position;
    position += textSize;
    return hl_size_PanelText(value) == position ? position : 0;
}

size_t hl_write_PanelText(uint8_t *data, size_t capacity, const HL_PanelText *value) {
    size_t size = hl_size_PanelText(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->session, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->operation, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved2, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize && !value->text) return 0;
    if (textSize) memcpy(data + position, value->text, textSize);
    position += textSize;
    return position;
}

size_t hl_size_AudioHeader(const HL_AudioHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1430340681) return 0;
    size += 4;
    if (value->rate < 8000) return 0;
    if (value->rate > 192000) return 0;
    size += 4;
    if (value->channels < 1) return 0;
    if (value->channels > 2) return 0;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_AudioHeader(const uint8_t *data, size_t length, HL_AudioHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->rate = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->channels = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->bits = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_AudioHeader(value) == position ? position : 0;
}

size_t hl_write_AudioHeader(uint8_t *data, size_t capacity, const HL_AudioHeader *value) {
    size_t size = hl_size_AudioHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->rate, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->channels, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->bits, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelPower(const HL_PanelPower *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1464878153) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelPower(const uint8_t *data, size_t length, HL_PanelPower *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->powered = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->frameRate = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->brightness = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelPower(value) == position ? position : 0;
}

size_t hl_write_PanelPower(uint8_t *data, size_t capacity, const HL_PanelPower *value) {
    size_t size = hl_size_PanelPower(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->powered, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->frameRate, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->brightness, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelFocus(const HL_PanelFocus *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1179206729) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize > SIZE_MAX - size) return 0;
    size += dataSize;
    return size;
}

size_t hl_read_PanelFocus(const uint8_t *data, size_t length, HL_PanelFocus *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->session = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->display = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize > length - position) return 0;
    value->data = data + position;
    position += dataSize;
    return hl_size_PanelFocus(value) == position ? position : 0;
}

size_t hl_write_PanelFocus(uint8_t *data, size_t capacity, const HL_PanelFocus *value) {
    size_t size = hl_size_PanelFocus(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->session, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->display, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize && !value->data) return 0;
    if (dataSize) memcpy(data + position, value->data, dataSize);
    position += dataSize;
    return position;
}

size_t hl_size_PanelSensorRate(const HL_PanelSensorRate *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1381188681) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelSensorRate(const uint8_t *data, size_t length, HL_PanelSensorRate *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sensor = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->interval = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved0 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelSensorRate(value) == position ? position : 0;
}

size_t hl_write_PanelSensorRate(uint8_t *data, size_t capacity, const HL_PanelSensorRate *value) {
    size_t size = hl_size_PanelSensorRate(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sensor, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->interval, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved0, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelForeground(const HL_PanelForeground *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1195787337) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->length && bundleSize > 1048576 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize > SIZE_MAX - size) return 0;
    size += bundleSize;
    return size;
}

size_t hl_read_PanelForeground(const uint8_t *data, size_t length, HL_PanelForeground *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved0 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved1 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->length && bundleSize > 1048576 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize > length - position) return 0;
    value->bundle = data + position;
    position += bundleSize;
    return hl_size_PanelForeground(value) == position ? position : 0;
}

size_t hl_write_PanelForeground(uint8_t *data, size_t capacity, const HL_PanelForeground *value) {
    size_t size = hl_size_PanelForeground(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved0, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved1, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->length && bundleSize > 1048576 / (uint64_t)value->length) return 0;
    bundleSize *= (uint64_t)value->length;
    if (bundleSize && !value->bundle) return 0;
    if (bundleSize) memcpy(data + position, value->bundle, bundleSize);
    position += bundleSize;
    return position;
}

size_t hl_size_PanelTextOutput(const HL_PanelTextOutput *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1481917513) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > SIZE_MAX - size) return 0;
    size += textSize;
    return size;
}

size_t hl_read_PanelTextOutput(const uint8_t *data, size_t length, HL_PanelTextOutput *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->session = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->operation = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > length - position) return 0;
    value->text = data + position;
    position += textSize;
    return hl_size_PanelTextOutput(value) == position ? position : 0;
}

size_t hl_write_PanelTextOutput(uint8_t *data, size_t capacity, const HL_PanelTextOutput *value) {
    size_t size = hl_size_PanelTextOutput(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->session, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->operation, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize && !value->text) return 0;
    if (textSize) memcpy(data + position, value->text, textSize);
    position += textSize;
    return position;
}

size_t hl_size_PanelFocusInput(const HL_PanelFocusInput *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1179206729) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize > SIZE_MAX - size) return 0;
    size += dataSize;
    return size;
}

size_t hl_read_PanelFocusInput(const uint8_t *data, size_t length, HL_PanelFocusInput *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->session = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->display = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved2 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize > length - position) return 0;
    value->data = data + position;
    position += dataSize;
    return hl_size_PanelFocusInput(value) == position ? position : 0;
}

size_t hl_write_PanelFocusInput(uint8_t *data, size_t capacity, const HL_PanelFocusInput *value) {
    size_t size = hl_size_PanelFocusInput(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->session, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->display, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved2, 4);
    position += 4;
    size_t dataSize = 1;
    if (dataSize > 1048576) return 0;
    if ((uint64_t)value->length && dataSize > 1048576 / (uint64_t)value->length) return 0;
    dataSize *= (uint64_t)value->length;
    if (dataSize && !value->data) return 0;
    if (dataSize) memcpy(data + position, value->data, dataSize);
    position += dataSize;
    return position;
}

size_t hl_size_PanelMotionVector(const HL_PanelMotionVector *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1314079817) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelMotionVector(const uint8_t *data, size_t length, HL_PanelMotionVector *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sensor = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t xBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->x, &xBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t yBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->y, &yBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t zBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->z, &zBits, 4);
    position += 4;
    return hl_size_PanelMotionVector(value) == position ? position : 0;
}

size_t hl_write_PanelMotionVector(uint8_t *data, size_t capacity, const HL_PanelMotionVector *value) {
    size_t size = hl_size_PanelMotionVector(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sensor, 4);
    position += 4;
    uint32_t xBits;
    memcpy(&xBits, &value->x, 4);
    hl_put_uint(data + position, xBits, 4);
    position += 4;
    uint32_t yBits;
    memcpy(&yBits, &value->y, 4);
    hl_put_uint(data + position, yBits, 4);
    position += 4;
    uint32_t zBits;
    memcpy(&zBits, &value->z, 4);
    hl_put_uint(data + position, zBits, 4);
    position += 4;
    return position;
}

size_t hl_size_PanelDeviceMotion(const HL_PanelDeviceMotion *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1296319561) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_PanelDeviceMotion(const uint8_t *data, size_t length, HL_PanelDeviceMotion *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t xBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->x, &xBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t yBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->y, &yBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t zBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->z, &zBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t wBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->w, &wBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t rxBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->rx, &rxBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t ryBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->ry, &ryBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t rzBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->rz, &rzBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t axBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->ax, &axBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t ayBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->ay, &ayBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    uint32_t azBits = (uint32_t)hl_get_uint(data + position, 4);
    memcpy(&value->az, &azBits, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->reserved0 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_PanelDeviceMotion(value) == position ? position : 0;
}

size_t hl_write_PanelDeviceMotion(uint8_t *data, size_t capacity, const HL_PanelDeviceMotion *value) {
    size_t size = hl_size_PanelDeviceMotion(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    uint32_t xBits;
    memcpy(&xBits, &value->x, 4);
    hl_put_uint(data + position, xBits, 4);
    position += 4;
    uint32_t yBits;
    memcpy(&yBits, &value->y, 4);
    hl_put_uint(data + position, yBits, 4);
    position += 4;
    uint32_t zBits;
    memcpy(&zBits, &value->z, 4);
    hl_put_uint(data + position, zBits, 4);
    position += 4;
    uint32_t wBits;
    memcpy(&wBits, &value->w, 4);
    hl_put_uint(data + position, wBits, 4);
    position += 4;
    uint32_t rxBits;
    memcpy(&rxBits, &value->rx, 4);
    hl_put_uint(data + position, rxBits, 4);
    position += 4;
    uint32_t ryBits;
    memcpy(&ryBits, &value->ry, 4);
    hl_put_uint(data + position, ryBits, 4);
    position += 4;
    uint32_t rzBits;
    memcpy(&rzBits, &value->rz, 4);
    hl_put_uint(data + position, rzBits, 4);
    position += 4;
    uint32_t axBits;
    memcpy(&axBits, &value->ax, 4);
    hl_put_uint(data + position, axBits, 4);
    position += 4;
    uint32_t ayBits;
    memcpy(&ayBits, &value->ay, 4);
    hl_put_uint(data + position, ayBits, 4);
    position += 4;
    uint32_t azBits;
    memcpy(&azBits, &value->az, 4);
    hl_put_uint(data + position, azBits, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->reserved0, 4);
    position += 4;
    return position;
}

size_t hl_size_EditorState(const HL_EditorState *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > SIZE_MAX - size) return 0;
    size += textSize;
    return size;
}

size_t hl_read_EditorState(const uint8_t *data, size_t length, HL_EditorState *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->flags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->keyboardType = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->returnKeyType = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->selectionStart = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->selectionEnd = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->markedStart = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->markedEnd = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize > length - position) return 0;
    value->text = data + position;
    position += textSize;
    return hl_size_EditorState(value) == position ? position : 0;
}

size_t hl_write_EditorState(uint8_t *data, size_t capacity, const HL_EditorState *value) {
    size_t size = hl_size_EditorState(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->flags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->keyboardType, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->returnKeyType, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->selectionStart, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->selectionEnd, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->markedStart, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->markedEnd, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    size_t textSize = 1;
    if (textSize > 1048576) return 0;
    if ((uint64_t)value->length && textSize > 1048576 / (uint64_t)value->length) return 0;
    textSize *= (uint64_t)value->length;
    if (textSize && !value->text) return 0;
    if (textSize) memcpy(data + position, value->text, textSize);
    position += textSize;
    return position;
}

size_t hl_size_EditorRange(const HL_EditorRange *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_EditorRange(const uint8_t *data, size_t length, HL_EditorRange *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->first = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->second = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_EditorRange(value) == position ? position : 0;
}

size_t hl_write_EditorRange(uint8_t *data, size_t capacity, const HL_EditorRange *value) {
    size_t size = hl_size_EditorRange(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->first, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->second, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiReport(const HL_WifiReport *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1180124233) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > SIZE_MAX - size) return 0;
    size += bssidSize;
    size += 1;
    size += 1;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiReport(const uint8_t *data, size_t length, HL_WifiReport *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->powered = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->associated = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->rssi = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->frequency = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->linkSpeed = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->ipv4 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->mask = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->gateway = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->ssidLength = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > length - position) return 0;
    value->bssid = data + position;
    position += bssidSize;
    if (1 > length - position) return 0;
    value->security = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (1 > length - position) return 0;
    value->reserved = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (4 > length - position) return 0;
    value->interfaceFlags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->p2pFlags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiReport(value) == position ? position : 0;
}

size_t hl_write_WifiReport(uint8_t *data, size_t capacity, const HL_WifiReport *value) {
    size_t size = hl_size_WifiReport(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->powered, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->associated, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->rssi, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->frequency, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->linkSpeed, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ipv4, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->mask, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->gateway, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize && !value->bssid) return 0;
    if (bssidSize) memcpy(data + position, value->bssid, bssidSize);
    position += bssidSize;
    hl_put_uint(data + position, (uint64_t)value->security, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->reserved, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->interfaceFlags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->p2pFlags, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiNetwork(const HL_WifiNetwork *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1314341961) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > SIZE_MAX - size) return 0;
    size += bssidSize;
    size += 1;
    size += 1;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiNetwork(const uint8_t *data, size_t length, HL_WifiNetwork *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->powered = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->associated = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->rssi = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->frequency = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->linkSpeed = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->ipv4 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->mask = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->gateway = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->ssidLength = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > length - position) return 0;
    value->bssid = data + position;
    position += bssidSize;
    if (1 > length - position) return 0;
    value->security = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (1 > length - position) return 0;
    value->reserved = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (4 > length - position) return 0;
    value->interfaceFlags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->p2pFlags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->defaultIpv4 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->defaultMask = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->defaultGateway = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->defaultFlags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiNetwork(value) == position ? position : 0;
}

size_t hl_write_WifiNetwork(uint8_t *data, size_t capacity, const HL_WifiNetwork *value) {
    size_t size = hl_size_WifiNetwork(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->powered, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->associated, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->rssi, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->frequency, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->linkSpeed, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ipv4, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->mask, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->gateway, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize && !value->bssid) return 0;
    if (bssidSize) memcpy(data + position, value->bssid, bssidSize);
    position += bssidSize;
    hl_put_uint(data + position, (uint64_t)value->security, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->reserved, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->interfaceFlags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->p2pFlags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->defaultIpv4, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->defaultMask, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->defaultGateway, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->defaultFlags, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiCommand(const HL_WifiCommand *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1129792585) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 1;
    size += 1;
    size_t bssidSize = 6;
    if (bssidSize > SIZE_MAX - size) return 0;
    size += bssidSize;
    size += 1;
    size_t reservedSize = 3;
    if (reservedSize > SIZE_MAX - size) return 0;
    size += reservedSize;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize > SIZE_MAX - size) return 0;
    size += passphraseSize;
    return size;
}

size_t hl_read_WifiCommand(const uint8_t *data, size_t length, HL_WifiCommand *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->operation = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->argument = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (1 > length - position) return 0;
    value->ssidLength = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (1 > length - position) return 0;
    value->security = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    size_t bssidSize = 6;
    if (bssidSize > length - position) return 0;
    value->bssid = data + position;
    position += bssidSize;
    if (1 > length - position) return 0;
    value->passphraseLength = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    size_t reservedSize = 3;
    if (reservedSize > length - position) return 0;
    value->reserved = data + position;
    position += reservedSize;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize > length - position) return 0;
    value->passphrase = data + position;
    position += passphraseSize;
    return hl_size_WifiCommand(value) == position ? position : 0;
}

size_t hl_write_WifiCommand(uint8_t *data, size_t capacity, const HL_WifiCommand *value) {
    size_t size = hl_size_WifiCommand(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->operation, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->argument, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->security, 1);
    position += 1;
    size_t bssidSize = 6;
    if (bssidSize && !value->bssid) return 0;
    if (bssidSize) memcpy(data + position, value->bssid, bssidSize);
    position += bssidSize;
    hl_put_uint(data + position, (uint64_t)value->passphraseLength, 1);
    position += 1;
    size_t reservedSize = 3;
    if (reservedSize && !value->reserved) return 0;
    if (reservedSize) memcpy(data + position, value->reserved, reservedSize);
    position += reservedSize;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize && !value->passphrase) return 0;
    if (passphraseSize) memcpy(data + position, value->passphrase, passphraseSize);
    position += passphraseSize;
    return position;
}

size_t hl_size_WifiScanHeader(const HL_WifiScanHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1398228041) return 0;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiScanHeader(const uint8_t *data, size_t length, HL_WifiScanHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->count = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiScanHeader(value) == position ? position : 0;
}

size_t hl_write_WifiScanHeader(uint8_t *data, size_t capacity, const HL_WifiScanHeader *value) {
    size_t size = hl_size_WifiScanHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->count, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiTimedScanHeader(const HL_WifiTimedScanHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1415005257) return 0;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiTimedScanHeader(const uint8_t *data, size_t length, HL_WifiTimedScanHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->count = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiTimedScanHeader(value) == position ? position : 0;
}

size_t hl_write_WifiTimedScanHeader(uint8_t *data, size_t capacity, const HL_WifiTimedScanHeader *value) {
    size_t size = hl_size_WifiTimedScanHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->count, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiLegacyScanEntry(const HL_WifiLegacyScanEntry *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 2;
    size += 1;
    size += 1;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > SIZE_MAX - size) return 0;
    size += bssidSize;
    size += 2;
    size_t iesSize = 512;
    if (iesSize > SIZE_MAX - size) return 0;
    size += iesSize;
    return size;
}

size_t hl_read_WifiLegacyScanEntry(const uint8_t *data, size_t length, HL_WifiLegacyScanEntry *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->rssi = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->frequency = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (2 > length - position) return 0;
    value->capability = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    if (1 > length - position) return 0;
    value->security = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (1 > length - position) return 0;
    value->ssidLength = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > length - position) return 0;
    value->bssid = data + position;
    position += bssidSize;
    if (2 > length - position) return 0;
    value->ieLength = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    size_t iesSize = 512;
    if (iesSize > length - position) return 0;
    value->ies = data + position;
    position += iesSize;
    return hl_size_WifiLegacyScanEntry(value) == position ? position : 0;
}

size_t hl_write_WifiLegacyScanEntry(uint8_t *data, size_t capacity, const HL_WifiLegacyScanEntry *value) {
    size_t size = hl_size_WifiLegacyScanEntry(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->rssi, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->frequency, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->capability, 2);
    position += 2;
    hl_put_uint(data + position, (uint64_t)value->security, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 1);
    position += 1;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize && !value->bssid) return 0;
    if (bssidSize) memcpy(data + position, value->bssid, bssidSize);
    position += bssidSize;
    hl_put_uint(data + position, (uint64_t)value->ieLength, 2);
    position += 2;
    size_t iesSize = 512;
    if (iesSize && !value->ies) return 0;
    if (iesSize) memcpy(data + position, value->ies, iesSize);
    position += iesSize;
    return position;
}

size_t hl_size_WifiScanEntry(const HL_WifiScanEntry *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 2;
    size += 1;
    size += 1;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > SIZE_MAX - size) return 0;
    size += bssidSize;
    size += 2;
    size_t iesSize = 512;
    if (iesSize > SIZE_MAX - size) return 0;
    size += iesSize;
    size += 8;
    size += 8;
    return size;
}

size_t hl_read_WifiScanEntry(const uint8_t *data, size_t length, HL_WifiScanEntry *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->rssi = (int32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->frequency = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (2 > length - position) return 0;
    value->capability = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    if (1 > length - position) return 0;
    value->security = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    if (1 > length - position) return 0;
    value->ssidLength = (uint8_t)hl_get_uint(data + position, 1);
    position += 1;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize > length - position) return 0;
    value->bssid = data + position;
    position += bssidSize;
    if (2 > length - position) return 0;
    value->ieLength = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    size_t iesSize = 512;
    if (iesSize > length - position) return 0;
    value->ies = data + position;
    position += iesSize;
    if (8 > length - position) return 0;
    value->observedMicros = (uint64_t)hl_get_uint(data + position, 8);
    position += 8;
    if (8 > length - position) return 0;
    value->sampledBootNanos = (uint64_t)hl_get_uint(data + position, 8);
    position += 8;
    return hl_size_WifiScanEntry(value) == position ? position : 0;
}

size_t hl_write_WifiScanEntry(uint8_t *data, size_t capacity, const HL_WifiScanEntry *value) {
    size_t size = hl_size_WifiScanEntry(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->rssi, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->frequency, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->capability, 2);
    position += 2;
    hl_put_uint(data + position, (uint64_t)value->security, 1);
    position += 1;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 1);
    position += 1;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t bssidSize = 6;
    if (bssidSize && !value->bssid) return 0;
    if (bssidSize) memcpy(data + position, value->bssid, bssidSize);
    position += bssidSize;
    hl_put_uint(data + position, (uint64_t)value->ieLength, 2);
    position += 2;
    size_t iesSize = 512;
    if (iesSize && !value->ies) return 0;
    if (iesSize) memcpy(data + position, value->ies, iesSize);
    position += iesSize;
    hl_put_uint(data + position, (uint64_t)value->observedMicros, 8);
    position += 8;
    hl_put_uint(data + position, (uint64_t)value->sampledBootNanos, 8);
    position += 8;
    return position;
}

size_t hl_size_WifiDiscoveryHeader(const HL_WifiDiscoveryHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1146569801) return 0;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiDiscoveryHeader(const uint8_t *data, size_t length, HL_WifiDiscoveryHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->count = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiDiscoveryHeader(value) == position ? position : 0;
}

size_t hl_write_WifiDiscoveryHeader(uint8_t *data, size_t capacity, const HL_WifiDiscoveryHeader *value) {
    size_t size = hl_size_WifiDiscoveryHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->count, 4);
    position += 4;
    return position;
}

size_t hl_size_WifiDiscoveryEntry(const HL_WifiDiscoveryEntry *value) {
    if (!value) return 0;
    size_t size = 0;
    size_t hostSize = 128;
    if (hostSize > SIZE_MAX - size) return 0;
    size += hostSize;
    size_t nameSize = 64;
    if (nameSize > SIZE_MAX - size) return 0;
    size += nameSize;
    size_t typeSize = 48;
    if (typeSize > SIZE_MAX - size) return 0;
    size += typeSize;
    size += 4;
    size += 2;
    size += 2;
    return size;
}

size_t hl_read_WifiDiscoveryEntry(const uint8_t *data, size_t length, HL_WifiDiscoveryEntry *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    size_t hostSize = 128;
    if (hostSize > length - position) return 0;
    value->host = data + position;
    position += hostSize;
    size_t nameSize = 64;
    if (nameSize > length - position) return 0;
    value->name = data + position;
    position += nameSize;
    size_t typeSize = 48;
    if (typeSize > length - position) return 0;
    value->type = data + position;
    position += typeSize;
    if (4 > length - position) return 0;
    value->ipv4 = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (2 > length - position) return 0;
    value->port = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    if (2 > length - position) return 0;
    value->reserved = (uint16_t)hl_get_uint(data + position, 2);
    position += 2;
    return hl_size_WifiDiscoveryEntry(value) == position ? position : 0;
}

size_t hl_write_WifiDiscoveryEntry(uint8_t *data, size_t capacity, const HL_WifiDiscoveryEntry *value) {
    size_t size = hl_size_WifiDiscoveryEntry(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    size_t hostSize = 128;
    if (hostSize && !value->host) return 0;
    if (hostSize) memcpy(data + position, value->host, hostSize);
    position += hostSize;
    size_t nameSize = 64;
    if (nameSize && !value->name) return 0;
    if (nameSize) memcpy(data + position, value->name, nameSize);
    position += nameSize;
    size_t typeSize = 48;
    if (typeSize && !value->type) return 0;
    if (typeSize) memcpy(data + position, value->type, typeSize);
    position += typeSize;
    hl_put_uint(data + position, (uint64_t)value->ipv4, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->port, 2);
    position += 2;
    hl_put_uint(data + position, (uint64_t)value->reserved, 2);
    position += 2;
    return position;
}

size_t hl_size_WifiP2p(const HL_WifiP2p *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1347896393) return 0;
    size += 4;
    size += 4;
    size += 4;
    size_t ssidSize = 32;
    if (ssidSize > SIZE_MAX - size) return 0;
    size += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize > SIZE_MAX - size) return 0;
    size += passphraseSize;
    size_t ownerMacSize = 6;
    if (ownerMacSize > SIZE_MAX - size) return 0;
    size += ownerMacSize;
    size_t clientMacSize = 6;
    if (clientMacSize > SIZE_MAX - size) return 0;
    size += clientMacSize;
    size += 4;
    size += 4;
    size_t interfaceNameSize = 16;
    if (interfaceNameSize > SIZE_MAX - size) return 0;
    size += interfaceNameSize;
    return size;
}

size_t hl_read_WifiP2p(const uint8_t *data, size_t length, HL_WifiP2p *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->flags = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->ssidLength = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize > length - position) return 0;
    value->ssid = data + position;
    position += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize > length - position) return 0;
    value->passphrase = data + position;
    position += passphraseSize;
    size_t ownerMacSize = 6;
    if (ownerMacSize > length - position) return 0;
    value->ownerMac = data + position;
    position += ownerMacSize;
    size_t clientMacSize = 6;
    if (clientMacSize > length - position) return 0;
    value->clientMac = data + position;
    position += clientMacSize;
    if (4 > length - position) return 0;
    value->frequency = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->peerCount = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    size_t interfaceNameSize = 16;
    if (interfaceNameSize > length - position) return 0;
    value->interfaceName = data + position;
    position += interfaceNameSize;
    return hl_size_WifiP2p(value) == position ? position : 0;
}

size_t hl_write_WifiP2p(uint8_t *data, size_t capacity, const HL_WifiP2p *value) {
    size_t size = hl_size_WifiP2p(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->flags, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->ssidLength, 4);
    position += 4;
    size_t ssidSize = 32;
    if (ssidSize && !value->ssid) return 0;
    if (ssidSize) memcpy(data + position, value->ssid, ssidSize);
    position += ssidSize;
    size_t passphraseSize = 64;
    if (passphraseSize && !value->passphrase) return 0;
    if (passphraseSize) memcpy(data + position, value->passphrase, passphraseSize);
    position += passphraseSize;
    size_t ownerMacSize = 6;
    if (ownerMacSize && !value->ownerMac) return 0;
    if (ownerMacSize) memcpy(data + position, value->ownerMac, ownerMacSize);
    position += ownerMacSize;
    size_t clientMacSize = 6;
    if (clientMacSize && !value->clientMac) return 0;
    if (clientMacSize) memcpy(data + position, value->clientMac, clientMacSize);
    position += clientMacSize;
    hl_put_uint(data + position, (uint64_t)value->frequency, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->peerCount, 4);
    position += 4;
    size_t interfaceNameSize = 16;
    if (interfaceNameSize && !value->interfaceName) return 0;
    if (interfaceNameSize) memcpy(data + position, value->interfaceName, interfaceNameSize);
    position += interfaceNameSize;
    return position;
}

size_t hl_size_WifiJoinResult(const HL_WifiJoinResult *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1247233097) return 0;
    size += 4;
    size += 4;
    size += 4;
    return size;
}

size_t hl_read_WifiJoinResult(const uint8_t *data, size_t length, HL_WifiJoinResult *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->sequence = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->result = (uint32_t)hl_get_uint(data + position, 4);
    position += 4;
    return hl_size_WifiJoinResult(value) == position ? position : 0;
}

size_t hl_write_WifiJoinResult(uint8_t *data, size_t capacity, const HL_WifiJoinResult *value) {
    size_t size = hl_size_WifiJoinResult(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    hl_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->sequence, 4);
    position += 4;
    hl_put_uint(data + position, (uint64_t)value->result, 4);
    position += 4;
    return position;
}

