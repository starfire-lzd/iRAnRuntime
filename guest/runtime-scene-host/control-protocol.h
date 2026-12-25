// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <stddef.h>

#define RC_CONTROL_MAGIC 0x54434449
#define RC_CONTROL_HEADER_BYTES 0x00000010
#define RC_CONTROL_LAUNCH 0x00000001
#define RC_CONTROL_TERMINATE 0x00000002
#define RC_CONTROL_RESULT 0x00000003
#define RC_CONTROL_SNAPSHOT 0x00000004
#define RC_CONTROL_MAX_BYTES 0x00100000
#define RC_CONTROL_SECONDARY 0x00000005
#define RC_CONTROL_DISPLAY 0x00000006
#define RC_CONTROL_EXIT 0x00000007
#define RC_CONTROL_DEVICE 0x00000008
#define RC_CONTROL_SHUTDOWN 0x00000009
#define RC_CONTROL_CATALOG 0x0000000c
#define RC_CONTROL_IDLE_SLEEP 0x0000000d
#define RC_CONTROL_CLOSE_PRIMARY 0x0000000e
#define RC_CONTROL_REMOVE_TASK 0x0000000f
#define RC_CONTROL_HEADER_MIN_BYTES 0x00000010
typedef struct RC_ControlHeader {
    uint32_t magic;
    uint32_t op;
    uint32_t requestId;
    uint32_t length;
} RC_ControlHeader;

#define RC_CONTROL_FRAME_MIN_BYTES 0x00000010
typedef struct RC_ControlFrame {
    uint32_t magic;
    uint32_t op;
    uint32_t requestId;
    uint32_t length;
    const uint8_t * payload;
} RC_ControlFrame;

#define RC_PROCESS_RECORD_MIN_BYTES 0x00000010
typedef struct RC_ProcessRecord {
    uint32_t pid;
    uint32_t generation;
    uint32_t state;
    uint32_t bundleLength;
    const uint8_t * bundle;
} RC_ProcessRecord;

#define RC_CONTROL_RESULT_MIN_BYTES 0x00000004
typedef struct RC_ControlResult {
    int32_t error;
} RC_ControlResult;

#define RC_SECONDARY_SCENE_MIN_BYTES 0x0000000c
typedef struct RC_SecondaryScene {
    uint32_t width;
    uint32_t height;
    uint32_t bundleLength;
    const uint8_t * bundle;
} RC_SecondaryScene;

#define RC_PROCESS_EXIT_MIN_BYTES 0x00000010
typedef struct RC_ProcessExit {
    uint32_t pid;
    uint32_t generation;
    uint32_t waitStatus;
    uint32_t bundleLength;
    const uint8_t * bundle;
} RC_ProcessExit;

#define RC_DEVICE_STATE_MIN_BYTES 0x00000001
typedef struct RC_DeviceState {
    uint8_t connected;
} RC_DeviceState;

#define RC_IDLE_SLEEP_STATE_MIN_BYTES 0x00000001
typedef struct RC_IdleSleepState {
    uint8_t enabled;
} RC_IdleSleepState;

#ifdef __cplusplus
extern "C" {
#endif

uint64_t rc_get_uint(const uint8_t *data, size_t bytes);
void rc_put_uint(uint8_t *data, uint64_t value, size_t bytes);
size_t rc_size_ControlHeader(const RC_ControlHeader *value);
size_t rc_read_ControlHeader(const uint8_t *data, size_t length, RC_ControlHeader *value);
size_t rc_write_ControlHeader(uint8_t *data, size_t capacity, const RC_ControlHeader *value);
size_t rc_size_ControlFrame(const RC_ControlFrame *value);
size_t rc_read_ControlFrame(const uint8_t *data, size_t length, RC_ControlFrame *value);
size_t rc_write_ControlFrame(uint8_t *data, size_t capacity, const RC_ControlFrame *value);
size_t rc_size_ProcessRecord(const RC_ProcessRecord *value);
size_t rc_read_ProcessRecord(const uint8_t *data, size_t length, RC_ProcessRecord *value);
size_t rc_write_ProcessRecord(uint8_t *data, size_t capacity, const RC_ProcessRecord *value);
size_t rc_size_ControlResult(const RC_ControlResult *value);
size_t rc_read_ControlResult(const uint8_t *data, size_t length, RC_ControlResult *value);
size_t rc_write_ControlResult(uint8_t *data, size_t capacity, const RC_ControlResult *value);
size_t rc_size_SecondaryScene(const RC_SecondaryScene *value);
size_t rc_read_SecondaryScene(const uint8_t *data, size_t length, RC_SecondaryScene *value);
size_t rc_write_SecondaryScene(uint8_t *data, size_t capacity, const RC_SecondaryScene *value);
size_t rc_size_ProcessExit(const RC_ProcessExit *value);
size_t rc_read_ProcessExit(const uint8_t *data, size_t length, RC_ProcessExit *value);
size_t rc_write_ProcessExit(uint8_t *data, size_t capacity, const RC_ProcessExit *value);
size_t rc_size_DeviceState(const RC_DeviceState *value);
size_t rc_read_DeviceState(const uint8_t *data, size_t length, RC_DeviceState *value);
size_t rc_write_DeviceState(uint8_t *data, size_t capacity, const RC_DeviceState *value);
size_t rc_size_IdleSleepState(const RC_IdleSleepState *value);
size_t rc_read_IdleSleepState(const uint8_t *data, size_t length, RC_IdleSleepState *value);
size_t rc_write_IdleSleepState(uint8_t *data, size_t capacity, const RC_IdleSleepState *value);

#ifdef __cplusplus
}
#endif
