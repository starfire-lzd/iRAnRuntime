// SPDX-License-Identifier: GPL-3.0-or-later
#include "control-protocol.h"
#include <string.h>

uint64_t rc_get_uint(const uint8_t *data, size_t bytes) {
    uint64_t value = 0;
    for (size_t i = 0; i < bytes; ++i) value |= (uint64_t)data[i] << (8 * i);
    return value;
}
void rc_put_uint(uint8_t *data, uint64_t value, size_t bytes) {
    for (size_t i = 0; i < bytes; ++i) data[i] = (uint8_t)(value >> (8 * i));
}

size_t rc_size_ControlHeader(const RC_ControlHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1413694537) return 0;
    size += 4;
    if (value->op < 1) return 0;
    if (value->op > 14) return 0;
    size += 4;
    size += 4;
    if (value->length > 1048576) return 0;
    size += 4;
    return size;
}

size_t rc_read_ControlHeader(const uint8_t *data, size_t length, RC_ControlHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->op = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->requestId = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    return rc_size_ControlHeader(value) == position ? position : 0;
}

size_t rc_write_ControlHeader(uint8_t *data, size_t capacity, const RC_ControlHeader *value) {
    size_t size = rc_size_ControlHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->op, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->requestId, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    return position;
}

size_t rc_size_ControlFrame(const RC_ControlFrame *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1413694537) return 0;
    size += 4;
    if (value->op < 1) return 0;
    if (value->op > 14) return 0;
    size += 4;
    size += 4;
    if (value->length > 1048576) return 0;
    size += 4;
    size_t payloadSize = 1;
    if (payloadSize > 1048576) return 0;
    if ((uint64_t)value->length && payloadSize > 1048576 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize > SIZE_MAX - size) return 0;
    size += payloadSize;
    return size;
}

size_t rc_read_ControlFrame(const uint8_t *data, size_t length, RC_ControlFrame *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->op = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->requestId = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    size_t payloadSize = 1;
    if (payloadSize > 1048576) return 0;
    if ((uint64_t)value->length && payloadSize > 1048576 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize > length - position) return 0;
    value->payload = data + position;
    position += payloadSize;
    return rc_size_ControlFrame(value) == position ? position : 0;
}

size_t rc_write_ControlFrame(uint8_t *data, size_t capacity, const RC_ControlFrame *value) {
    size_t size = rc_size_ControlFrame(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->op, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->requestId, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    size_t payloadSize = 1;
    if (payloadSize > 1048576) return 0;
    if ((uint64_t)value->length && payloadSize > 1048576 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize && !value->payload) return 0;
    if (payloadSize) memcpy(data + position, value->payload, payloadSize);
    position += payloadSize;
    return position;
}

size_t rc_size_ProcessRecord(const RC_ProcessRecord *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 1048576 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > SIZE_MAX - size) return 0;
    size += bundleSize;
    return size;
}

size_t rc_read_ProcessRecord(const uint8_t *data, size_t length, RC_ProcessRecord *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->pid = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->generation = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->state = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->bundleLength = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 1048576 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > length - position) return 0;
    value->bundle = data + position;
    position += bundleSize;
    return rc_size_ProcessRecord(value) == position ? position : 0;
}

size_t rc_write_ProcessRecord(uint8_t *data, size_t capacity, const RC_ProcessRecord *value) {
    size_t size = rc_size_ProcessRecord(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->pid, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->generation, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->state, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->bundleLength, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 1048576) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 1048576 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize && !value->bundle) return 0;
    if (bundleSize) memcpy(data + position, value->bundle, bundleSize);
    position += bundleSize;
    return position;
}

size_t rc_size_ControlResult(const RC_ControlResult *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    return size;
}

size_t rc_read_ControlResult(const uint8_t *data, size_t length, RC_ControlResult *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->error = (int32_t)rc_get_uint(data + position, 4);
    position += 4;
    return rc_size_ControlResult(value) == position ? position : 0;
}

size_t rc_write_ControlResult(uint8_t *data, size_t capacity, const RC_ControlResult *value) {
    size_t size = rc_size_ControlResult(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->error, 4);
    position += 4;
    return position;
}

size_t rc_size_SecondaryScene(const RC_SecondaryScene *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > SIZE_MAX - size) return 0;
    size += bundleSize;
    return size;
}

size_t rc_read_SecondaryScene(const uint8_t *data, size_t length, RC_SecondaryScene *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->width = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->height = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->bundleLength = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > length - position) return 0;
    value->bundle = data + position;
    position += bundleSize;
    return rc_size_SecondaryScene(value) == position ? position : 0;
}

size_t rc_write_SecondaryScene(uint8_t *data, size_t capacity, const RC_SecondaryScene *value) {
    size_t size = rc_size_SecondaryScene(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->width, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->height, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->bundleLength, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize && !value->bundle) return 0;
    if (bundleSize) memcpy(data + position, value->bundle, bundleSize);
    position += bundleSize;
    return position;
}

size_t rc_size_ProcessExit(const RC_ProcessExit *value) {
    if (!value) return 0;
    size_t size = 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > SIZE_MAX - size) return 0;
    size += bundleSize;
    return size;
}

size_t rc_read_ProcessExit(const uint8_t *data, size_t length, RC_ProcessExit *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->pid = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->generation = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->waitStatus = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->bundleLength = (uint32_t)rc_get_uint(data + position, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize > length - position) return 0;
    value->bundle = data + position;
    position += bundleSize;
    return rc_size_ProcessExit(value) == position ? position : 0;
}

size_t rc_write_ProcessExit(uint8_t *data, size_t capacity, const RC_ProcessExit *value) {
    size_t size = rc_size_ProcessExit(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->pid, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->generation, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->waitStatus, 4);
    position += 4;
    rc_put_uint(data + position, (uint64_t)value->bundleLength, 4);
    position += 4;
    size_t bundleSize = 1;
    if (bundleSize > 511) return 0;
    if ((uint64_t)value->bundleLength && bundleSize > 511 / (uint64_t)value->bundleLength) return 0;
    bundleSize *= (uint64_t)value->bundleLength;
    if (bundleSize && !value->bundle) return 0;
    if (bundleSize) memcpy(data + position, value->bundle, bundleSize);
    position += bundleSize;
    return position;
}

size_t rc_size_DeviceState(const RC_DeviceState *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->connected < 0) return 0;
    if (value->connected > 1) return 0;
    size += 1;
    return size;
}

size_t rc_read_DeviceState(const uint8_t *data, size_t length, RC_DeviceState *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (1 > length - position) return 0;
    value->connected = (uint8_t)rc_get_uint(data + position, 1);
    position += 1;
    return rc_size_DeviceState(value) == position ? position : 0;
}

size_t rc_write_DeviceState(uint8_t *data, size_t capacity, const RC_DeviceState *value) {
    size_t size = rc_size_DeviceState(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->connected, 1);
    position += 1;
    return position;
}

size_t rc_size_IdleSleepState(const RC_IdleSleepState *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->enabled < 0) return 0;
    if (value->enabled > 1) return 0;
    size += 1;
    return size;
}

size_t rc_read_IdleSleepState(const uint8_t *data, size_t length, RC_IdleSleepState *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (1 > length - position) return 0;
    value->enabled = (uint8_t)rc_get_uint(data + position, 1);
    position += 1;
    return rc_size_IdleSleepState(value) == position ? position : 0;
}

size_t rc_write_IdleSleepState(uint8_t *data, size_t capacity, const RC_IdleSleepState *value) {
    size_t size = rc_size_IdleSleepState(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    rc_put_uint(data + position, (uint64_t)value->enabled, 1);
    position += 1;
    return position;
}

