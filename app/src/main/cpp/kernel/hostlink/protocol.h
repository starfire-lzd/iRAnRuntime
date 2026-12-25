// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>
#include <stddef.h>

#define HL_BLUETOOTH_MAGIC 0x50424449
#define HL_EDIT_COMMIT 0x00000001
#define HL_EDIT_COMPOSE 0x00000002
#define HL_EDIT_FINISH 0x00000003
#define HL_EDIT_DELETE 0x00000004
#define HL_EDIT_SELECT 0x00000005
#define HL_EDIT_RETURN 0x00000006
#define HL_FRAME_MAGIC 0x42464449
#define HL_POWER_MAGIC 0x57504449
#define HL_CURSOR_IMAGE_MAGIC 0x42434449
#define HL_CURSOR_POS_MAGIC 0x50434449
#define HL_TOUCH_MAGIC 0x43544449
#define HL_TRACKPAD_MAGIC 0x50544449
#define HL_POINTER_MAGIC 0x54504449
#define HL_KEY_MAGIC 0x594b4449
#define HL_KEYBOARD_KEY_MAGIC 0x4b4b4449
#define HL_KEYBOARD_LED_MAGIC 0x4c4b4449
#define HL_WHEEL_MAGIC 0x52434449
#define HL_TIME_MAGIC 0x4d544449
#define HL_TIME_SAMPLE_MAGIC 0x53544449
#define HL_NO_PICTURES_MAGIC 0x504e4449
#define HL_CURSOR_OPT_IN_MAGIC 0x55434449
#define HL_SENSOR_RATE_MAGIC 0x52534449
#define HL_SENSOR_MAGIC 0x4e534449
#define HL_STYLUS_ATTR_MAGIC 0x41504449
#define HL_STYLUS_MAGIC 0x4e504449
#define HL_GAMEPAD_LIGHTS_MAGIC 0x4c474449
#define HL_GAMEPAD_MOTOR_MAGIC 0x56474449
#define HL_PAD_SENSOR_MAGIC 0x53474449
#define HL_PAD_COLOR_MAGIC 0x43474449
#define HL_PAD_ENABLE_MAGIC 0x45474449
#define HL_TEXT_MAGIC 0x58544449
#define HL_FOCUS_MAGIC 0x46494449
#define HL_BATTERY_MAGIC 0x54424449
#define HL_LOCATION_MAGIC 0x434c4449
#define HL_AUDIO_MAGIC 0x55414449
#define HL_DEVICE_MOTION_MAGIC 0x4d444449
#define HL_KEYBOARD_MAGIC 0x424b4449
#define HL_GAMEPAD_MAGIC 0x50474449
#define HL_GAMEPAD_DEVICE_MAGIC 0x44474449
#define HL_MOUSE_DEVICE_MAGIC 0x444d4449
#define HL_MOUSE_MAGIC 0x524d4449
#define HL_PAD_TOUCH_MAGIC 0x54474449
#define HL_VOLUME_MAGIC 0x4c564449
#define HL_VOLUME_REPLAY_MAGIC 0x52564449
#define HL_WIFI_REPORT_MAGIC 0x46574449
#define HL_WIFI_SCAN_MAGIC 0x53574449
#define HL_WIFI_TIMED_SCAN_MAGIC 0x54574449
#define HL_WIFI_COMMAND_MAGIC 0x43574449
#define HL_WIFI_DISCOVERY_MAGIC 0x44574449
#define HL_WIFI_P2P_MAGIC 0x50574449
#define HL_WIFI_JOIN_RESULT_MAGIC 0x4a574449
#define HL_WIFI_NETWORK_MAGIC 0x4e574449
#define HL_TORCH_REQUEST_MAGIC 0x52544449
#define HL_TORCH_STATUS_MAGIC 0x53544449
#define HL_PANEL_INPUT_BYTES 0x00000014
#define HL_PANEL_OUTPUT_BYTES 0x00000010
#define HL_AUDIO_HEADER_BYTES 0x00000010
#define HL_AUDIO_PORT_OFFSET 0x00000001
#define HL_WIFI_PORT_OFFSET 0x00000002
#define HL_IAP2_PORT_OFFSET 0x00000003
#define HL_PANEL_FOREGROUND_MAGIC 0x47464449
#define HL_BLUETOOTH_PEER_MIN_BYTES 0x0000000c
typedef struct HL_BluetoothPeer {
    uint32_t magic;
    uint64_t address;
} HL_BluetoothPeer;

#define HL_BATTERY_REPORT_MIN_BYTES 0x00000028
typedef struct HL_BatteryReport {
    uint32_t magic;
    int32_t percent;
    int32_t status;
    int32_t plugged;
    int32_t present;
    int32_t temperature;
    int32_t voltage;
    int32_t current;
    int32_t charge;
    int32_t cycles;
} HL_BatteryReport;

#define HL_LOCATION_REPORT_MIN_BYTES 0x00000030
typedef struct HL_LocationReport {
    uint32_t magic;
    double latitude;
    double longitude;
    float altitude;
    float horizontalAccuracy;
    float verticalAccuracy;
    float speed;
    float course;
    uint64_t bootTimeNanos;
} HL_LocationReport;

#define HL_TORCH_REQUEST_MIN_BYTES 0x0000000c
typedef struct HL_TorchRequest {
    uint32_t magic;
    uint32_t operation;
    float level;
} HL_TorchRequest;

#define HL_TORCH_STATUS_MIN_BYTES 0x00000010
typedef struct HL_TorchStatus {
    uint32_t magic;
    uint32_t flags;
    uint32_t maxStrength;
    float level;
} HL_TorchStatus;

#define HL_VOLUME_MIN_BYTES 0x00000008
typedef struct HL_Volume {
    uint32_t magic;
    float level;
} HL_Volume;

#define HL_VOLUME_REPLAY_MIN_BYTES 0x00000008
typedef struct HL_VolumeReplay {
    uint32_t magic;
    float level;
} HL_VolumeReplay;

#define HL_PANEL_INPUT_MIN_BYTES 0x00000014
typedef struct HL_PanelInput {
    uint32_t magic;
    uint32_t a;
    uint32_t b;
    uint32_t c;
    uint32_t d;
} HL_PanelInput;

#define HL_FOREGROUND_INPUT_MIN_BYTES 0x00000014
typedef struct HL_ForegroundInput {
    uint32_t magic;
    uint32_t length;
    uint32_t reserved0;
    uint32_t reserved1;
    uint32_t reserved2;
    const uint8_t * bundle;
} HL_ForegroundInput;

#define HL_PANEL_OUTPUT_MIN_BYTES 0x00000010
typedef struct HL_PanelOutput {
    uint32_t magic;
    uint32_t width;
    uint32_t height;
    uint32_t sequence;
} HL_PanelOutput;

#define HL_PANEL_FRAME_MIN_BYTES 0x00000010
typedef struct HL_PanelFrame {
    uint32_t magic;
    uint32_t width;
    uint32_t height;
    uint32_t sequence;
    const uint8_t * pixels;
} HL_PanelFrame;

#define HL_PANEL_CONTROL_MIN_BYTES 0x00000014
typedef struct HL_PanelControl {
    uint32_t magic;
    uint32_t version;
    uint32_t enabled;
    uint32_t reserved0;
    uint32_t reserved1;
} HL_PanelControl;

#define HL_PANEL_TOUCH_MIN_BYTES 0x00000014
typedef struct HL_PanelTouch {
    uint32_t magic;
    uint32_t finger;
    uint32_t phase;
    float x;
    float y;
} HL_PanelTouch;

#define HL_PANEL_TEXT_MIN_BYTES 0x00000014
typedef struct HL_PanelText {
    uint32_t magic;
    uint32_t length;
    uint32_t session;
    uint32_t operation;
    uint32_t reserved2;
    const uint8_t * text;
} HL_PanelText;

#define HL_AUDIO_HEADER_MIN_BYTES 0x00000010
typedef struct HL_AudioHeader {
    uint32_t magic;
    uint32_t rate;
    uint32_t channels;
    uint32_t bits;
} HL_AudioHeader;

#define HL_PANEL_POWER_MIN_BYTES 0x00000010
typedef struct HL_PanelPower {
    uint32_t magic;
    uint32_t powered;
    uint32_t frameRate;
    uint32_t brightness;
} HL_PanelPower;

#define HL_PANEL_FOCUS_MIN_BYTES 0x00000010
typedef struct HL_PanelFocus {
    uint32_t magic;
    uint32_t session;
    uint32_t display;
    uint32_t length;
    const uint8_t * data;
} HL_PanelFocus;

#define HL_PANEL_SENSOR_RATE_MIN_BYTES 0x00000010
typedef struct HL_PanelSensorRate {
    uint32_t magic;
    uint32_t sensor;
    uint32_t interval;
    uint32_t reserved0;
} HL_PanelSensorRate;

#define HL_PANEL_FOREGROUND_MIN_BYTES 0x00000010
typedef struct HL_PanelForeground {
    uint32_t magic;
    uint32_t length;
    uint32_t reserved0;
    uint32_t reserved1;
    const uint8_t * bundle;
} HL_PanelForeground;

#define HL_PANEL_TEXT_OUTPUT_MIN_BYTES 0x00000010
typedef struct HL_PanelTextOutput {
    uint32_t magic;
    uint32_t length;
    uint32_t session;
    uint32_t operation;
    const uint8_t * text;
} HL_PanelTextOutput;

#define HL_PANEL_FOCUS_INPUT_MIN_BYTES 0x00000014
typedef struct HL_PanelFocusInput {
    uint32_t magic;
    uint32_t session;
    uint32_t display;
    uint32_t length;
    uint32_t reserved2;
    const uint8_t * data;
} HL_PanelFocusInput;

#define HL_PANEL_MOTION_VECTOR_MIN_BYTES 0x00000014
typedef struct HL_PanelMotionVector {
    uint32_t magic;
    uint32_t sensor;
    float x;
    float y;
    float z;
} HL_PanelMotionVector;

#define HL_PANEL_DEVICE_MOTION_MIN_BYTES 0x00000030
typedef struct HL_PanelDeviceMotion {
    uint32_t magic;
    float x;
    float y;
    float z;
    float w;
    float rx;
    float ry;
    float rz;
    float ax;
    float ay;
    float az;
    uint32_t reserved0;
} HL_PanelDeviceMotion;

#define HL_EDITOR_STATE_MIN_BYTES 0x00000020
typedef struct HL_EditorState {
    uint32_t flags;
    uint32_t keyboardType;
    uint32_t returnKeyType;
    uint32_t selectionStart;
    uint32_t selectionEnd;
    uint32_t markedStart;
    uint32_t markedEnd;
    uint32_t length;
    const uint8_t * text;
} HL_EditorState;

#define HL_EDITOR_RANGE_MIN_BYTES 0x00000008
typedef struct HL_EditorRange {
    uint32_t first;
    uint32_t second;
} HL_EditorRange;

#define HL_WIFI_REPORT_MIN_BYTES 0x00000058
typedef struct HL_WifiReport {
    uint32_t magic;
    uint32_t powered;
    uint32_t associated;
    int32_t rssi;
    uint32_t frequency;
    uint32_t linkSpeed;
    uint32_t ipv4;
    uint32_t mask;
    uint32_t gateway;
    uint32_t ssidLength;
    const uint8_t * ssid;
    const uint8_t * bssid;
    uint8_t security;
    uint8_t reserved;
    uint32_t interfaceFlags;
    uint32_t p2pFlags;
} HL_WifiReport;

#define HL_WIFI_NETWORK_MIN_BYTES 0x00000068
typedef struct HL_WifiNetwork {
    uint32_t magic;
    uint32_t powered;
    uint32_t associated;
    int32_t rssi;
    uint32_t frequency;
    uint32_t linkSpeed;
    uint32_t ipv4;
    uint32_t mask;
    uint32_t gateway;
    uint32_t ssidLength;
    const uint8_t * ssid;
    const uint8_t * bssid;
    uint8_t security;
    uint8_t reserved;
    uint32_t interfaceFlags;
    uint32_t p2pFlags;
    uint32_t defaultIpv4;
    uint32_t defaultMask;
    uint32_t defaultGateway;
    uint32_t defaultFlags;
} HL_WifiNetwork;

#define HL_WIFI_COMMAND_MIN_BYTES 0x0000007c
typedef struct HL_WifiCommand {
    uint32_t magic;
    uint32_t sequence;
    uint32_t operation;
    uint32_t argument;
    uint8_t ssidLength;
    uint8_t security;
    const uint8_t * bssid;
    uint8_t passphraseLength;
    const uint8_t * reserved;
    const uint8_t * ssid;
    const uint8_t * passphrase;
} HL_WifiCommand;

#define HL_WIFI_SCAN_HEADER_MIN_BYTES 0x0000000c
typedef struct HL_WifiScanHeader {
    uint32_t magic;
    uint32_t sequence;
    uint32_t count;
} HL_WifiScanHeader;

#define HL_WIFI_TIMED_SCAN_HEADER_MIN_BYTES 0x0000000c
typedef struct HL_WifiTimedScanHeader {
    uint32_t magic;
    uint32_t sequence;
    uint32_t count;
} HL_WifiTimedScanHeader;

#define HL_WIFI_LEGACY_SCAN_ENTRY_MIN_BYTES 0x00000234
typedef struct HL_WifiLegacyScanEntry {
    int32_t rssi;
    uint32_t frequency;
    uint16_t capability;
    uint8_t security;
    uint8_t ssidLength;
    const uint8_t * ssid;
    const uint8_t * bssid;
    uint16_t ieLength;
    const uint8_t * ies;
} HL_WifiLegacyScanEntry;

#define HL_WIFI_SCAN_ENTRY_MIN_BYTES 0x00000244
typedef struct HL_WifiScanEntry {
    int32_t rssi;
    uint32_t frequency;
    uint16_t capability;
    uint8_t security;
    uint8_t ssidLength;
    const uint8_t * ssid;
    const uint8_t * bssid;
    uint16_t ieLength;
    const uint8_t * ies;
    uint64_t observedMicros;
    uint64_t sampledBootNanos;
} HL_WifiScanEntry;

#define HL_WIFI_DISCOVERY_HEADER_MIN_BYTES 0x0000000c
typedef struct HL_WifiDiscoveryHeader {
    uint32_t magic;
    uint32_t sequence;
    uint32_t count;
} HL_WifiDiscoveryHeader;

#define HL_WIFI_DISCOVERY_ENTRY_MIN_BYTES 0x000000f8
typedef struct HL_WifiDiscoveryEntry {
    const uint8_t * host;
    const uint8_t * name;
    const uint8_t * type;
    uint32_t ipv4;
    uint16_t port;
    uint16_t reserved;
} HL_WifiDiscoveryEntry;

#define HL_WIFI_P2P_MIN_BYTES 0x00000090
typedef struct HL_WifiP2p {
    uint32_t magic;
    uint32_t flags;
    uint32_t ssidLength;
    const uint8_t * ssid;
    const uint8_t * passphrase;
    const uint8_t * ownerMac;
    const uint8_t * clientMac;
    uint32_t frequency;
    uint32_t peerCount;
    const uint8_t * interfaceName;
} HL_WifiP2p;

#define HL_WIFI_JOIN_RESULT_MIN_BYTES 0x0000000c
typedef struct HL_WifiJoinResult {
    uint32_t magic;
    uint32_t sequence;
    uint32_t result;
} HL_WifiJoinResult;

#ifdef __cplusplus
extern "C" {
#endif

uint64_t hl_get_uint(const uint8_t *data, size_t bytes);
void hl_put_uint(uint8_t *data, uint64_t value, size_t bytes);
size_t hl_size_BluetoothPeer(const HL_BluetoothPeer *value);
size_t hl_read_BluetoothPeer(const uint8_t *data, size_t length, HL_BluetoothPeer *value);
size_t hl_write_BluetoothPeer(uint8_t *data, size_t capacity, const HL_BluetoothPeer *value);
size_t hl_size_BatteryReport(const HL_BatteryReport *value);
size_t hl_read_BatteryReport(const uint8_t *data, size_t length, HL_BatteryReport *value);
size_t hl_write_BatteryReport(uint8_t *data, size_t capacity, const HL_BatteryReport *value);
size_t hl_size_LocationReport(const HL_LocationReport *value);
size_t hl_read_LocationReport(const uint8_t *data, size_t length, HL_LocationReport *value);
size_t hl_write_LocationReport(uint8_t *data, size_t capacity, const HL_LocationReport *value);
size_t hl_size_TorchRequest(const HL_TorchRequest *value);
size_t hl_read_TorchRequest(const uint8_t *data, size_t length, HL_TorchRequest *value);
size_t hl_write_TorchRequest(uint8_t *data, size_t capacity, const HL_TorchRequest *value);
size_t hl_size_TorchStatus(const HL_TorchStatus *value);
size_t hl_read_TorchStatus(const uint8_t *data, size_t length, HL_TorchStatus *value);
size_t hl_write_TorchStatus(uint8_t *data, size_t capacity, const HL_TorchStatus *value);
size_t hl_size_Volume(const HL_Volume *value);
size_t hl_read_Volume(const uint8_t *data, size_t length, HL_Volume *value);
size_t hl_write_Volume(uint8_t *data, size_t capacity, const HL_Volume *value);
size_t hl_size_VolumeReplay(const HL_VolumeReplay *value);
size_t hl_read_VolumeReplay(const uint8_t *data, size_t length, HL_VolumeReplay *value);
size_t hl_write_VolumeReplay(uint8_t *data, size_t capacity, const HL_VolumeReplay *value);
size_t hl_size_PanelInput(const HL_PanelInput *value);
size_t hl_read_PanelInput(const uint8_t *data, size_t length, HL_PanelInput *value);
size_t hl_write_PanelInput(uint8_t *data, size_t capacity, const HL_PanelInput *value);
size_t hl_size_ForegroundInput(const HL_ForegroundInput *value);
size_t hl_read_ForegroundInput(const uint8_t *data, size_t length, HL_ForegroundInput *value);
size_t hl_write_ForegroundInput(uint8_t *data, size_t capacity, const HL_ForegroundInput *value);
size_t hl_size_PanelOutput(const HL_PanelOutput *value);
size_t hl_read_PanelOutput(const uint8_t *data, size_t length, HL_PanelOutput *value);
size_t hl_write_PanelOutput(uint8_t *data, size_t capacity, const HL_PanelOutput *value);
size_t hl_size_PanelFrame(const HL_PanelFrame *value);
size_t hl_read_PanelFrame(const uint8_t *data, size_t length, HL_PanelFrame *value);
size_t hl_write_PanelFrame(uint8_t *data, size_t capacity, const HL_PanelFrame *value);
size_t hl_size_PanelControl(const HL_PanelControl *value);
size_t hl_read_PanelControl(const uint8_t *data, size_t length, HL_PanelControl *value);
size_t hl_write_PanelControl(uint8_t *data, size_t capacity, const HL_PanelControl *value);
size_t hl_size_PanelTouch(const HL_PanelTouch *value);
size_t hl_read_PanelTouch(const uint8_t *data, size_t length, HL_PanelTouch *value);
size_t hl_write_PanelTouch(uint8_t *data, size_t capacity, const HL_PanelTouch *value);
size_t hl_size_PanelText(const HL_PanelText *value);
size_t hl_read_PanelText(const uint8_t *data, size_t length, HL_PanelText *value);
size_t hl_write_PanelText(uint8_t *data, size_t capacity, const HL_PanelText *value);
size_t hl_size_AudioHeader(const HL_AudioHeader *value);
size_t hl_read_AudioHeader(const uint8_t *data, size_t length, HL_AudioHeader *value);
size_t hl_write_AudioHeader(uint8_t *data, size_t capacity, const HL_AudioHeader *value);
size_t hl_size_PanelPower(const HL_PanelPower *value);
size_t hl_read_PanelPower(const uint8_t *data, size_t length, HL_PanelPower *value);
size_t hl_write_PanelPower(uint8_t *data, size_t capacity, const HL_PanelPower *value);
size_t hl_size_PanelFocus(const HL_PanelFocus *value);
size_t hl_read_PanelFocus(const uint8_t *data, size_t length, HL_PanelFocus *value);
size_t hl_write_PanelFocus(uint8_t *data, size_t capacity, const HL_PanelFocus *value);
size_t hl_size_PanelSensorRate(const HL_PanelSensorRate *value);
size_t hl_read_PanelSensorRate(const uint8_t *data, size_t length, HL_PanelSensorRate *value);
size_t hl_write_PanelSensorRate(uint8_t *data, size_t capacity, const HL_PanelSensorRate *value);
size_t hl_size_PanelForeground(const HL_PanelForeground *value);
size_t hl_read_PanelForeground(const uint8_t *data, size_t length, HL_PanelForeground *value);
size_t hl_write_PanelForeground(uint8_t *data, size_t capacity, const HL_PanelForeground *value);
size_t hl_size_PanelTextOutput(const HL_PanelTextOutput *value);
size_t hl_read_PanelTextOutput(const uint8_t *data, size_t length, HL_PanelTextOutput *value);
size_t hl_write_PanelTextOutput(uint8_t *data, size_t capacity, const HL_PanelTextOutput *value);
size_t hl_size_PanelFocusInput(const HL_PanelFocusInput *value);
size_t hl_read_PanelFocusInput(const uint8_t *data, size_t length, HL_PanelFocusInput *value);
size_t hl_write_PanelFocusInput(uint8_t *data, size_t capacity, const HL_PanelFocusInput *value);
size_t hl_size_PanelMotionVector(const HL_PanelMotionVector *value);
size_t hl_read_PanelMotionVector(const uint8_t *data, size_t length, HL_PanelMotionVector *value);
size_t hl_write_PanelMotionVector(uint8_t *data, size_t capacity, const HL_PanelMotionVector *value);
size_t hl_size_PanelDeviceMotion(const HL_PanelDeviceMotion *value);
size_t hl_read_PanelDeviceMotion(const uint8_t *data, size_t length, HL_PanelDeviceMotion *value);
size_t hl_write_PanelDeviceMotion(uint8_t *data, size_t capacity, const HL_PanelDeviceMotion *value);
size_t hl_size_EditorState(const HL_EditorState *value);
size_t hl_read_EditorState(const uint8_t *data, size_t length, HL_EditorState *value);
size_t hl_write_EditorState(uint8_t *data, size_t capacity, const HL_EditorState *value);
size_t hl_size_EditorRange(const HL_EditorRange *value);
size_t hl_read_EditorRange(const uint8_t *data, size_t length, HL_EditorRange *value);
size_t hl_write_EditorRange(uint8_t *data, size_t capacity, const HL_EditorRange *value);
size_t hl_size_WifiReport(const HL_WifiReport *value);
size_t hl_read_WifiReport(const uint8_t *data, size_t length, HL_WifiReport *value);
size_t hl_write_WifiReport(uint8_t *data, size_t capacity, const HL_WifiReport *value);
size_t hl_size_WifiNetwork(const HL_WifiNetwork *value);
size_t hl_read_WifiNetwork(const uint8_t *data, size_t length, HL_WifiNetwork *value);
size_t hl_write_WifiNetwork(uint8_t *data, size_t capacity, const HL_WifiNetwork *value);
size_t hl_size_WifiCommand(const HL_WifiCommand *value);
size_t hl_read_WifiCommand(const uint8_t *data, size_t length, HL_WifiCommand *value);
size_t hl_write_WifiCommand(uint8_t *data, size_t capacity, const HL_WifiCommand *value);
size_t hl_size_WifiScanHeader(const HL_WifiScanHeader *value);
size_t hl_read_WifiScanHeader(const uint8_t *data, size_t length, HL_WifiScanHeader *value);
size_t hl_write_WifiScanHeader(uint8_t *data, size_t capacity, const HL_WifiScanHeader *value);
size_t hl_size_WifiTimedScanHeader(const HL_WifiTimedScanHeader *value);
size_t hl_read_WifiTimedScanHeader(const uint8_t *data, size_t length, HL_WifiTimedScanHeader *value);
size_t hl_write_WifiTimedScanHeader(uint8_t *data, size_t capacity, const HL_WifiTimedScanHeader *value);
size_t hl_size_WifiLegacyScanEntry(const HL_WifiLegacyScanEntry *value);
size_t hl_read_WifiLegacyScanEntry(const uint8_t *data, size_t length, HL_WifiLegacyScanEntry *value);
size_t hl_write_WifiLegacyScanEntry(uint8_t *data, size_t capacity, const HL_WifiLegacyScanEntry *value);
size_t hl_size_WifiScanEntry(const HL_WifiScanEntry *value);
size_t hl_read_WifiScanEntry(const uint8_t *data, size_t length, HL_WifiScanEntry *value);
size_t hl_write_WifiScanEntry(uint8_t *data, size_t capacity, const HL_WifiScanEntry *value);
size_t hl_size_WifiDiscoveryHeader(const HL_WifiDiscoveryHeader *value);
size_t hl_read_WifiDiscoveryHeader(const uint8_t *data, size_t length, HL_WifiDiscoveryHeader *value);
size_t hl_write_WifiDiscoveryHeader(uint8_t *data, size_t capacity, const HL_WifiDiscoveryHeader *value);
size_t hl_size_WifiDiscoveryEntry(const HL_WifiDiscoveryEntry *value);
size_t hl_read_WifiDiscoveryEntry(const uint8_t *data, size_t length, HL_WifiDiscoveryEntry *value);
size_t hl_write_WifiDiscoveryEntry(uint8_t *data, size_t capacity, const HL_WifiDiscoveryEntry *value);
size_t hl_size_WifiP2p(const HL_WifiP2p *value);
size_t hl_read_WifiP2p(const uint8_t *data, size_t length, HL_WifiP2p *value);
size_t hl_write_WifiP2p(uint8_t *data, size_t capacity, const HL_WifiP2p *value);
size_t hl_size_WifiJoinResult(const HL_WifiJoinResult *value);
size_t hl_read_WifiJoinResult(const uint8_t *data, size_t length, HL_WifiJoinResult *value);
size_t hl_write_WifiJoinResult(uint8_t *data, size_t capacity, const HL_WifiJoinResult *value);

#ifdef __cplusplus
}
#endif
