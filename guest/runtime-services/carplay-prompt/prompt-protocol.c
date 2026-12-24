// SPDX-License-Identifier: GPL-3.0-or-later
#include "prompt-protocol.h"
#include <string.h>

uint64_t cp_get_uint(const uint8_t *data, size_t bytes) {
    uint64_t value = 0;
    for (size_t i = 0; i < bytes; ++i) value |= (uint64_t)data[i] << (8 * i);
    return value;
}
void cp_put_uint(uint8_t *data, uint64_t value, size_t bytes) {
    for (size_t i = 0; i < bytes; ++i) data[i] = (uint8_t)(value >> (8 * i));
}

size_t cp_size_PromptHeader(const CP_PromptHeader *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1347570761) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    if (value->length > 4096) return 0;
    size += 4;
    return size;
}

size_t cp_read_PromptHeader(const uint8_t *data, size_t length, CP_PromptHeader *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->command = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->requestId = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->value = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    return cp_size_PromptHeader(value) == position ? position : 0;
}

size_t cp_write_PromptHeader(uint8_t *data, size_t capacity, const CP_PromptHeader *value) {
    size_t size = cp_size_PromptHeader(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    cp_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->command, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->requestId, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->value, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    return position;
}

size_t cp_size_PromptMessage(const CP_PromptMessage *value) {
    if (!value) return 0;
    size_t size = 0;
    if (value->magic != 1347570761) return 0;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size += 4;
    size_t payloadSize = 1;
    if (payloadSize > 4096) return 0;
    if ((uint64_t)value->length && payloadSize > 4096 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize > SIZE_MAX - size) return 0;
    size += payloadSize;
    return size;
}

size_t cp_read_PromptMessage(const uint8_t *data, size_t length, CP_PromptMessage *value) {
    if (!data || !value) return 0;
    size_t position = 0;
    if (4 > length - position) return 0;
    value->magic = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->command = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->requestId = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->value = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    if (4 > length - position) return 0;
    value->length = (uint32_t)cp_get_uint(data + position, 4);
    position += 4;
    size_t payloadSize = 1;
    if (payloadSize > 4096) return 0;
    if ((uint64_t)value->length && payloadSize > 4096 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize > length - position) return 0;
    value->payload = data + position;
    position += payloadSize;
    return cp_size_PromptMessage(value) == position ? position : 0;
}

size_t cp_write_PromptMessage(uint8_t *data, size_t capacity, const CP_PromptMessage *value) {
    size_t size = cp_size_PromptMessage(value);
    if (!data || !size || size > capacity) return 0;
    size_t position = 0;
    cp_put_uint(data + position, (uint64_t)value->magic, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->command, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->requestId, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->value, 4);
    position += 4;
    cp_put_uint(data + position, (uint64_t)value->length, 4);
    position += 4;
    size_t payloadSize = 1;
    if (payloadSize > 4096) return 0;
    if ((uint64_t)value->length && payloadSize > 4096 / (uint64_t)value->length) return 0;
    payloadSize *= (uint64_t)value->length;
    if (payloadSize && !value->payload) return 0;
    if (payloadSize) memcpy(data + position, value->payload, payloadSize);
    position += payloadSize;
    return position;
}

