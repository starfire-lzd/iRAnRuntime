// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <stddef.h>

#define CP_PROMPT_MAGIC 0x50524c49
#define CP_PROMPT_HELLO 0x00000001
#define CP_PROMPT_CONNECT 0x00000002
#define CP_PROMPT_REQUEST 0x00000003
#define CP_PROMPT_RESPONSE 0x00000004
#define CP_PROMPT_CANCEL 0x00000005
#define CP_PROMPT_STATE 0x00000006
#define CP_PROMPT_PRESENT 0x00000007
#define CP_PROMPT_PRESENTED 0x00000008
#define CP_PROMPT_DISMISS 0x00000009
#define CP_PROMPT_DISMISSED 0x0000000a
#define CP_PROMPT_HEADER_MIN_BYTES 0x00000014
typedef struct CP_PromptHeader {
    uint32_t magic;
    uint32_t command;
    uint32_t requestId;
    uint32_t value;
    uint32_t length;
} CP_PromptHeader;

#define CP_PROMPT_MESSAGE_MIN_BYTES 0x00000014
typedef struct CP_PromptMessage {
    uint32_t magic;
    uint32_t command;
    uint32_t requestId;
    uint32_t value;
    uint32_t length;
    const uint8_t * payload;
} CP_PromptMessage;

#ifdef __cplusplus
extern "C" {
#endif

uint64_t cp_get_uint(const uint8_t *data, size_t bytes);
void cp_put_uint(uint8_t *data, uint64_t value, size_t bytes);
size_t cp_size_PromptHeader(const CP_PromptHeader *value);
size_t cp_read_PromptHeader(const uint8_t *data, size_t length, CP_PromptHeader *value);
size_t cp_write_PromptHeader(uint8_t *data, size_t capacity, const CP_PromptHeader *value);
size_t cp_size_PromptMessage(const CP_PromptMessage *value);
size_t cp_read_PromptMessage(const uint8_t *data, size_t length, CP_PromptMessage *value);
size_t cp_write_PromptMessage(uint8_t *data, size_t capacity, const CP_PromptMessage *value);

#ifdef __cplusplus
}
#endif
