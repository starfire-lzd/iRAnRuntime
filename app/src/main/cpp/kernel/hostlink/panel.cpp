// SPDX-License-Identifier: GPL-3.0-or-later

#include "commpage.h"
#include "signals.h"
#include "hostlink.h"
#include "ipc/transport.h"
#include "hostlink/tcp.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/eventfd.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#ifdef __aarch64__
#include <arm_neon.h>
#endif
#include <ctime>
#include <vector>
#include <deque>

#include "hostlink/clock.h"
#include "log.h"
#include "panel_reader.h"
#include "path.h"
#include "shm.h"

namespace idroid::hostlink {

int g_port = kDefaultPort;
const char* g_panel_socket = nullptr;
const char* g_audio_socket = nullptr;
DeviceInfo boot_keyboards[kKeyboards], boot_mice[kMice], boot_gamepads[kGamepads];
int g_refresh_hz = 60;

void ensure_brightness_watch();

namespace {

// Whether there is a panel link at all: a TCP port or a Unix socket.
bool served() { return g_port > 0 || g_panel_socket; }

using idroid::ipc::transport::accept_link;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::socket_fd;

using idroid::ipc::transport::write_all;

constexpr uint32_t kFrameMagic = HL_FRAME_MAGIC;  // 'IDFB'
constexpr uint32_t kPowerMagic = HL_POWER_MAGIC;  // 'IDPW'
constexpr uint32_t kCursorImageMagic = HL_CURSOR_IMAGE_MAGIC;  // 'IDCB'
constexpr uint32_t kCursorPosMagic = HL_CURSOR_POS_MAGIC;  // 'IDCP'
constexpr uint32_t kTouchMagic = HL_TOUCH_MAGIC;  // 'IDTC'

constexpr uint32_t kTrackpadMagic = HL_TRACKPAD_MAGIC;  // 'IDTP'
constexpr uint32_t kPointerMagic = HL_POINTER_MAGIC;  // 'IDPT'
constexpr uint32_t kKeyMagic = HL_KEY_MAGIC;    // 'IDKY'
constexpr uint32_t kKeyboardKeyMagic = HL_KEYBOARD_KEY_MAGIC;  // 'IDKK'
constexpr uint32_t kKeyboardLedMagic = HL_KEYBOARD_LED_MAGIC;  // 'IDKL'
struct KeyboardOutput {
  int owner = -1;
  uint32_t mask = 0;
  bool pending = false;
};
KeyboardOutput g_keyboard_leds[kKeyboards];
constexpr uint32_t kWheelMagic = HL_WHEEL_MAGIC;  // 'IDCR'
constexpr uint32_t kTimeMagic = HL_TIME_MAGIC;   // 'IDTM'
constexpr uint32_t kTimeSampleMagic = HL_TORCH_STATUS_MAGIC;  // 'IDTS'
constexpr uint32_t kNoPicturesMagic = HL_NO_PICTURES_MAGIC;  // 'IDNP'
constexpr uint32_t kCursorOptInMagic = HL_CURSOR_OPT_IN_MAGIC;  // 'IDCU'
constexpr uint32_t kSensorRateMagic = HL_SENSOR_RATE_MAGIC;  // 'IDSR'
constexpr uint32_t kSensorMagic = HL_SENSOR_MAGIC;      // 'IDSN'
constexpr uint32_t kStylusAttrMagic = HL_STYLUS_ATTR_MAGIC;    // 'IDPA'
constexpr uint32_t kStylusMagic = HL_STYLUS_MAGIC;        // 'IDPN'
constexpr uint32_t kGamepadLightsMagic = HL_GAMEPAD_LIGHTS_MAGIC; // 'IDGL'
constexpr uint32_t kGamepadMotorMagic = HL_GAMEPAD_MOTOR_MAGIC;  // 'IDGV'
constexpr uint32_t kPadSensorMagic = HL_PAD_SENSOR_MAGIC;     // 'IDGS'
constexpr uint32_t kPadColorMagic = HL_PAD_COLOR_MAGIC;      // 'IDGC'
constexpr uint32_t kPadEnableMagic = HL_PAD_ENABLE_MAGIC;     // 'IDGE'
// Only the panel that supplied a controller can consume its feedback. Keep a
// transient separate from sustained levels so a subsequent level cannot erase it.
struct PadOutput {
  int owner = -1;
  uint32_t generation = 0;
  uint32_t lights = 0, motors = 0, sent = 0;
  uint8_t pulses[4] = {}, peaks[4] = {};
  bool send_lights = false, send_motors = false;
  int color = -1, motion = -1;  // pending settings; black and disabled are both valid
} g_outputs[kGamepads];

pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
pthread_cond_t g_cond = PTHREAD_COND_INITIALIZER;
uint32_t g_changes = 0;  // changed() calls (under g_lock)
uint32_t g_host_changes = 0;  // those of pictures the GPU's host shows itself (under g_lock)
std::atomic<bool (*)(Picture*)> g_scanout_lock{nullptr};
std::atomic<void (*)()> g_scanout_unlock{nullptr};
bool g_power = true;
uint32_t g_brightness = 0;  // slider + 1, zero until CoreBrightness publishes a position (this process)
// Guest set_properties runs in children. The framebuffer-owning guest often serves the
// panel; shm lets brightness() from any guest wake that process's IDPW path.
struct BrightnessShared {
  std::atomic<uint32_t> value{0};       // slider + 1; 0 = none yet
  std::atomic<uint32_t> generation{0};  // bumps on every distinct publish
};
BrightnessShared* g_brightness_shm = nullptr;
// The panel listener (serve_client) often runs in a guest that called start(), not in the
// first process where init_brightness() ran. Each process that serves IDPW needs its own
// watcher to copy shm into that process's g_brightness and wake its g_cond.
std::atomic<bool> g_brightness_watch_started{false};
uint32_t g_sensor_us[kSensors + 1] = {};  // by Sensor: how often iOS wants its samples, 0 none (under g_lock)
uint32_t g_cursor_img_seq = 0;  // under g_lock
uint32_t g_cursor_w = 0, g_cursor_h = 0;  // under g_lock
std::vector<uint8_t> g_cursor_rgba;  // under g_lock
uint32_t g_cursor_pos_seq = 0;  // under g_lock
uint32_t g_cursor_pos_hdr[3] = {};  // under g_lock
// A client of the panel link: the app that shows the panel, a tool beside it (tools/panel.py).
struct PanelClient {
  int fd;
  bool input_subscriber = false;
  bool motion_subscriber = false;
  bool text_guest = false;
  bool text_viewer = false;
  std::deque<std::vector<uint8_t>> messages;
  bool gone = false;  // its connection ended (under g_lock)
  bool sample_clock = false;  // a client on another clock asked for a time sample
  bool host_shown = true;  // it takes the pictures the GPU's host shows itself too (under g_lock)
  bool pictures = true;    // false for a display-link client using this socket only for controls
  bool wants_cursor = false;  // opted into 'IDCB'/'IDCP' via 'IDCU' (under g_lock)
};
std::vector<PanelClient*> g_clients;
struct Editor {
  PanelClient* owner = nullptr;
  uint32_t session = 0;
  std::vector<uint8_t> state;
};
Editor editors[2];  // main and secondary, under g_lock
constexpr uint32_t kTextMagic = HL_TEXT_MAGIC;  // IDTX
constexpr uint32_t kFocusMagic = HL_FOCUS_MAGIC; // IDIF

std::vector<uint8_t> output_message(uint32_t magic, uint32_t value = 0) {
  HL_PanelOutput output{magic, value, 0, 0};
  std::vector<uint8_t> bytes(HL_PANEL_OUTPUT_MIN_BYTES);
  hl_write_PanelOutput(bytes.data(), bytes.size(), &output);
  return bytes;
}

std::vector<uint8_t> foreground = output_message(HL_PANEL_FOREGROUND_MAGIC);

void publish_input(const std::vector<uint8_t>& message) {
  for (auto* peer : g_clients)
    if (peer->input_subscriber) peer->messages.push_back(message);
  pthread_cond_broadcast(&g_cond);
}

void publish_editor(PanelClient* owner, uint32_t display, uint32_t session,
                    const uint8_t* data, uint32_t length) {
  Editor& editor = editors[display];
  if (!session && editor.owner != owner) return;
  editor.owner = session ? owner : nullptr;
  editor.session = session;
  HL_PanelFocus focus{kFocusMagic, session, display, length, data};
  editor.state.resize(hl_size_PanelFocus(&focus));
  hl_write_PanelFocus(editor.state.data(), editor.state.size(), &focus);
  for (auto* peer : g_clients)
    if (peer->text_viewer && !peer->gone) peer->messages.push_back(editor.state);
}

std::atomic<InputSink> g_sink{nullptr};
std::atomic<bool> g_started{false};

// Reads the client's input until it closes the connection.
void* touch_main(void* arg) {
  pthread_setname_np(pthread_self(), "panel-touch");
  setpriority(PRIO_PROCESS, 0, -8);
  PanelClient* client = static_cast<PanelClient*>(arg);
  const int fd = client->fd;
  PanelReader reader;
  auto receive = [fd](uint8_t* p, size_t n) { return recv(fd, p, n, 0); };
  uint64_t at = 0;  // when the client's touches happened, as it last said
  float pen_pressure = 0.f, pen_altitude = 0.f, pen_azimuth = 0.f;
  while (const uint8_t* pkt = reader.next(receive)) {
    HL_PanelInput input{};
    if (!hl_read_PanelInput(pkt, HL_PANEL_INPUT_MIN_BYTES, &input)) break;
    uint32_t magic = input.magic, w[] = {input.a, input.b, input.c, input.d};
    DeviceInfo device;
    Input in{};
    in.source = fd;
    if (magic == kFocusMagic) {
      if (!client->text_guest || input.b >= 2 || input.c > 1024u * 1024 ||
          (!!input.a != !!input.c)) break;
      std::vector<uint8_t> wire(HL_PANEL_INPUT_MIN_BYTES + input.c);
      memcpy(wire.data(), pkt, HL_PANEL_INPUT_MIN_BYTES);
      if (input.c && !reader.payload(receive, wire.data() + HL_PANEL_INPUT_MIN_BYTES, input.c)) break;
      HL_PanelFocusInput focus{};
      if (!hl_read_PanelFocusInput(wire.data(), wire.size(), &focus)) break;
      pthread_mutex_lock(&g_lock);
      publish_editor(client, focus.display, focus.session, focus.data, focus.length);
      pthread_cond_broadcast(&g_cond);
      pthread_mutex_unlock(&g_lock);
      continue;
    } else if (magic == kTextMagic || magic == HL_PANEL_FOREGROUND_MAGIC) {
      if (input.a > (magic == kTextMagic ? 1024u * 1024 : 512u)) break;
      std::vector<uint8_t> data(HL_PANEL_INPUT_MIN_BYTES + input.a);
      memcpy(data.data(), pkt, HL_PANEL_INPUT_MIN_BYTES);
      if (!reader.payload(receive, data.data() + HL_PANEL_INPUT_MIN_BYTES, input.a)) break;
      if (magic == kTextMagic) {
        HL_PanelText text{};
        if (!hl_read_PanelText(data.data(), data.size(), &text)) break;
        if (!client->text_viewer || !text.session) break;
        HL_PanelTextOutput edit{magic, text.length, text.session, text.operation, text.text};
        std::vector<uint8_t> message(hl_size_PanelTextOutput(&edit));
        hl_write_PanelTextOutput(message.data(), message.size(), &edit);
        pthread_mutex_lock(&g_lock);
        for (auto& editor : editors) {
          if (editor.session == text.session && editor.owner) {
            editor.owner->messages.push_back(std::move(message));
            break;
          }
        }
        pthread_cond_broadcast(&g_cond);
        pthread_mutex_unlock(&g_lock);
      } else {
        HL_ForegroundInput update{};
        if (!hl_read_ForegroundInput(data.data(), data.size(), &update)) break;
        HL_PanelForeground state{magic, update.length, 0, 0, update.bundle};
        std::vector<uint8_t> message(hl_size_PanelForeground(&state));
        if (!hl_write_PanelForeground(message.data(), message.size(), &state)) break;
        pthread_mutex_lock(&g_lock);
        foreground = std::move(message);
        for (auto* peer : g_clients)
          if (peer->text_guest) peer->messages.push_back(foreground);
        publish_input(foreground);
        pthread_mutex_unlock(&g_lock);
      }
      continue;
    } else if (magic == kTouchMagic || magic == kTrackpadMagic) {
      in.kind = magic == kTouchMagic ? Input::kTouch : Input::kTrackpad;
      in.time_ns = at;
      if (in.kind == Input::kTouch) {
        HL_PanelTouch touch{};
        if (!hl_read_PanelTouch(pkt, HL_PANEL_TOUCH_MIN_BYTES, &touch)) break;
        in.a = touch.finger;
        in.b = touch.phase;
        in.x = touch.x;
        in.y = touch.y;
        pthread_mutex_lock(&g_lock);
        publish_input({pkt, pkt + HL_PANEL_TOUCH_MIN_BYTES});
        pthread_mutex_unlock(&g_lock);
      } else {
        in.a = w[0];
        in.b = w[1];
        memcpy(&in.x, &w[2], 4);
        memcpy(&in.y, &w[3], 4);
      }
      if (in.b != 1) ILOG(kFrames, "panel touch finger %u phase %u at %.4f %.4f sink %d",
                          in.a, in.b, in.x, in.y, g_sink.load() != nullptr);
    } else if (magic == kTimeSampleMagic) {
      pthread_mutex_lock(&g_lock);
      client->sample_clock = true;
      pthread_cond_broadcast(&g_cond);
      pthread_mutex_unlock(&g_lock);
      continue;
    } else if (magic == kPointerMagic) {
      in.kind = Input::kPointer;
      in.a = w[0];
      in.b = w[1];
      memcpy(&in.x, &w[2], 4);
      memcpy(&in.y, &w[3], 4);
      in.time_ns = at;
    } else if (magic == kTimeMagic) {
      memcpy(&at, &w[0], 8);
      continue;
    } else if (magic == kSensorMagic) {
      in.kind = Input::kSensor;
      HL_PanelMotionVector value{};
      if (!hl_read_PanelMotionVector(pkt, HL_PANEL_MOTION_VECTOR_MIN_BYTES, &value)) break;
      in.a = value.sensor;
      in.x = value.x; in.y = value.y; in.z = value.z;
      in.time_ns = at;
    } else if (magic == kDeviceMotionMagic) {
      in.kind = Input::kDeviceMotion;
      HL_PanelDeviceMotion value{};
      if (!hl_read_PanelDeviceMotion(pkt, HL_PANEL_DEVICE_MOTION_MIN_BYTES, &value)) break;
      const float motion[] = {value.x, value.y, value.z, value.w, value.rx, value.ry, value.rz, value.ax, value.ay, value.az};
      std::copy_n(motion, 10, in.motion);
      in.time_ns = at;
    } else if (magic == kMouseMagic) {  // 32-byte record: slot, buttons, 4 floats
      if (w[0] >= kMice || w[1] > 255) break;
      in.kind = Input::kMouse;
      in.time_ns = at;
      in.slot = w[0];
      in.a = w[1];
      memcpy(in.motion, pkt + 12, 16);
    } else if (magic == kGamepadMagic) {  // 32-byte record: slot and buttons, 6 floats
      in.slot = w[0] >> 24;
      if (in.slot >= kGamepads) break;
      in.kind = Input::kGamepad;
      in.time_ns = at;
      in.a = w[0] & 0xffffff;
      memcpy(in.motion, pkt + 8, 24);
    } else if (magic == kPadSensorMagic || magic == kPadTouchMagic) {  // 20 or 24 bytes
      in.slot = w[0] >> 24;
      if (in.slot >= kGamepads) break;
      in.kind = magic == kPadTouchMagic ? Input::kPadTouch : Input::kPadSensor;
      in.time_ns = at;
      in.a = w[0] & 0xffffff;
      memcpy(in.motion, pkt + 8, magic == kPadTouchMagic ? 16 : 12);
    } else if (magic == kKeyboardMagic || magic == kMouseDeviceMagic || magic == kGamepadDeviceMagic) {
      if (magic == kGamepadDeviceMagic) {
        in.a = w[0] >> 8;
        w[0] &= 0xff;
      }
      if (w[0] >= (magic == kKeyboardMagic ? kKeyboards : magic == kMouseDeviceMagic ? kMice : kGamepads)) break;
      device.vendor = w[1];
      device.product = w[2];
      device.flags = w[3];
      static_assert(kDeviceRecordSize == 20 + sizeof device.uuid + sizeof device.name);
      memcpy(device.uuid, pkt + 20, sizeof device.uuid);
      memcpy(device.name, pkt + 20 + sizeof device.uuid, sizeof device.name);
      device.uuid[sizeof device.uuid - 1] = device.name[sizeof device.name - 1] = 0;
      in.kind = magic == kKeyboardMagic ? Input::kKeyboard :
                magic == kMouseDeviceMagic ? Input::kMouseDevice : Input::kGamepadDevice;
      in.slot = w[0];
      in.device = &device;
    } else if (magic == kKeyboardKeyMagic) {
      if (w[0] >= kKeyboards || w[1] > 0xffff || w[2] > 0xffff || w[3] > 1) break;
      in.kind = Input::kKeyboardKey;
      in.slot = w[0];
      in.a = w[1] << 16 | w[2];
      in.b = w[3];
      in.time_ns = at;
    } else if (magic == kKeyMagic) {
      in.kind = Input::kKey;
      in.a = w[0] << 16 | (w[1] & 0xffff);
      in.b = w[2];
    } else if (magic == kStylusAttrMagic) {
      memcpy(&pen_pressure, &w[0], 4);
      memcpy(&pen_altitude, &w[1], 4);
      memcpy(&pen_azimuth, &w[2], 4);
      continue;
    } else if (magic == kStylusMagic) {
      in.kind = Input::kStylus;
      in.a = w[0];
      in.b = w[1];
      memcpy(&in.x, &w[2], 4);
      memcpy(&in.y, &w[3], 4);
      in.pressure = pen_pressure;
      in.altitude = pen_altitude;
      in.azimuth = pen_azimuth;
      in.time_ns = at;
    } else if (magic == kWheelMagic) {
      in.kind = Input::kWheel;
      memcpy(&in.y, &w[0], 4);
      memcpy(&in.x, &w[1], 4);
    } else if (magic == kNoPicturesMagic) {
      pthread_mutex_lock(&g_lock);
      client->motion_subscriber = w[0] == 2 && w[1] == 0 && w[2] == 2;
      client->host_shown = w[0] == 0;
      client->pictures = w[0] != 2;
      client->input_subscriber = w[0] == 2 && w[2] == 1;
      if (client->input_subscriber) client->messages.push_back(foreground);
      client->text_viewer = w[1] == 1 && !client->input_subscriber && !client->motion_subscriber;
      client->text_guest = w[0] == 2 && w[1] == 0 && w[2] == 3;
      if (client->text_viewer)
        for (const auto& editor : editors)
          if (editor.owner) client->messages.push_back(editor.state);
      pthread_cond_broadcast(&g_cond);
      pthread_mutex_unlock(&g_lock);
      continue;
    } else if (magic == kCursorOptInMagic) {
      pthread_mutex_lock(&g_lock);
      client->wants_cursor = w[0] != 0;
      pthread_cond_broadcast(&g_cond);
      pthread_mutex_unlock(&g_lock);
      continue;
    } else {
      break;
    }
    if (InputSink sink = g_sink.load()) sink(in);
  }
  Input ended{};
  ended.kind = Input::kDisconnected;
  ended.source = fd;
  if (InputSink sink = g_sink.load()) sink(ended);
  pthread_mutex_lock(&g_lock);
  client->gone = true;
  for (uint32_t display = 0; display < 2; ++display)
    if (editors[display].owner == client) publish_editor(client, display, 0, nullptr, 0);
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
  return nullptr;
}

// Reads the picture into `out` as RGBA. Returns a hash of it, or 0 if there is none.
uint64_t scan(std::vector<uint8_t>* out, uint32_t* width, uint32_t* height) {
  auto lock = g_scanout_lock.load();
  auto unlock = g_scanout_unlock.load();
  Picture p;
  if (!lock || !unlock || !lock(&p)) return 0;
  out->resize(static_cast<size_t>(p.width) * p.height * 4);
  uint8_t* d = out->data();
  constexpr uint64_t kPrime = 0x100000001b3ull;
  uint64_t h0 = 0xcbf29ce484222325ull ^ (static_cast<uint64_t>(p.width) << 32 | p.height);
  uint64_t h1 = 0x9e3779b97f4a7c15ull ^ h0;
  uint64_t h2 = 0xbf58476d1ce4e5b9ull ^ h1;
  uint64_t h3 = 0x94d049bb133111ebull ^ h2;
#ifdef __aarch64__
  const uint8x16_t kSwiz = {2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15};
  const uint8x16_t kAlpha = {0, 0, 0, 0xff, 0, 0, 0, 0xff, 0, 0, 0, 0xff, 0, 0, 0, 0xff};
#endif
  for (uint32_t y = 0; y < p.height; ++y) {
    const uint8_t* s = p.pixels + y * p.bytes_per_row;
    if (p.rgba16f) {
      for (uint32_t x = 0; x < p.width; ++x, s += 8, d += 4) {
        __fp16 ch[4];
        memcpy(ch, s, sizeof ch);
        for (int c = 0; c < 3; ++c) {
          float v = ch[c];
          d[c] = v > 0 ? (v >= 1 ? 255 : static_cast<uint8_t>(v * 255 + 0.5f)) : 0;
        }
        d[3] = 0xff;
        uint32_t px;
        memcpy(&px, d, 4);
        h0 = (h0 ^ px) * kPrime;
      }
      continue;
    }
    uint32_t x = 0;
#ifdef __aarch64__
    for (; x + 16 <= p.width; x += 16, s += 64, d += 64) {
      uint8x16_t v0 = vld1q_u8(s);
      uint8x16_t v1 = vld1q_u8(s + 16);
      uint8x16_t v2 = vld1q_u8(s + 32);
      uint8x16_t v3 = vld1q_u8(s + 48);
      vst1q_u8(d, vorrq_u8(vqtbl1q_u8(v0, kSwiz), kAlpha));
      vst1q_u8(d + 16, vorrq_u8(vqtbl1q_u8(v1, kSwiz), kAlpha));
      vst1q_u8(d + 32, vorrq_u8(vqtbl1q_u8(v2, kSwiz), kAlpha));
      vst1q_u8(d + 48, vorrq_u8(vqtbl1q_u8(v3, kSwiz), kAlpha));
      uint64x2_t q0 = veorq_u64(vreinterpretq_u64_u8(v0), vreinterpretq_u64_u8(v2));
      uint64x2_t q1 = veorq_u64(vreinterpretq_u64_u8(v1), vreinterpretq_u64_u8(v3));
      h0 = (h0 ^ vgetq_lane_u64(q0, 0)) * kPrime;
      h1 = (h1 ^ vgetq_lane_u64(q0, 1)) * kPrime;
      h2 = (h2 ^ vgetq_lane_u64(q1, 0)) * kPrime;
      h3 = (h3 ^ vgetq_lane_u64(q1, 1)) * kPrime;
    }
#endif
    for (; x < p.width; ++x, s += 4, d += 4) {
      uint32_t px;
      memcpy(&px, s, 4);
      h0 = (h0 ^ px) * kPrime;
      d[0] = s[2];
      d[1] = s[1];
      d[2] = s[0];
      d[3] = 0xff;
    }
  }
  unlock();
  *width = p.width;
  *height = p.height;
  uint64_t hash = h0 ^ (h1 * 0x9e3779b97f4a7c15ull) ^ (h2 * 0xbf58476d1ce4e5b9ull) ^ (h3 * 0x94d049bb133111ebull);
  return hash ? hash : 1;
}

// One client, on a thread of its own: it gets the picture as it is now, then every change of
// it. Each client's input goes to the one sink.
void* serve_client(void* arg) {
  PanelClient client{};
  client.fd = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  const int fd = client.fd;
  pthread_mutex_lock(&g_lock);
  g_clients.push_back(&client);
  uint32_t seen = g_changes - 1;  // the picture as it is counts as a change
  uint32_t seen_host = g_host_changes;
  auto changed_pad = [&]() {
    for (unsigned i = 0; i < kGamepads; ++i) {
      const auto& p = g_outputs[i];
      if (p.owner == fd && (p.send_lights || p.send_motors || p.color >= 0 || p.motion >= 0)) return i;
    }
    return kGamepads;
  };
  pthread_mutex_unlock(&g_lock);
  pthread_t reader;
  const int err = create_host_thread(&reader, nullptr, touch_main, &client);
  if (err != 0) {
    // 只有输入线程会报告对端断开。创建失败后不能等待它或 join 未初始化的句柄。
    logf("ikernel: panel link: cannot start input reader: errno %d", err);
    close(fd);
    return nullptr;
  }
  std::vector<uint8_t> out;
  uint64_t sent_hash = 0;
  ScanPacer pacer;
  int sent_power = -1;
  uint32_t sent_brightness = 0;
  auto changed_led = [&]() {
    for (unsigned i = 0; i < kKeyboards; ++i)
      if (g_keyboard_leds[i].owner == fd && g_keyboard_leds[i].pending) return i;
    return kKeyboards;
  };
  uint32_t sent_sensor_us[kSensors + 1] = {};
  bool motion_initial[kSensors + 1] = {};  // a new client samples nothing
  uint32_t sent_cursor_img = 0;
  uint32_t sent_cursor_pos = 0;
  auto sensor_changed = [&]() {
    for (int s = 1; s <= kSensors; ++s)
      if ((client.motion_subscriber && !motion_initial[s]) || sent_sensor_us[s] != g_sensor_us[s]) return s;
    return 0;
  };
  while (true) {
    uint32_t hdr[4] = {};
    std::vector<uint8_t> cursor_copy;
    bool gone = false;
    bool power_changed = false;
    int sensor = 0;
    bool cursor_img = false;
    bool cursor_pos_changed = false;
    int scan_cap_fps = kMaxFps;

    pthread_mutex_lock(&g_lock);
    while (true) {
      gone = client.gone;
      if (client.motion_subscriber) {
        sensor = sensor_changed();
        if (gone || sensor) break;
        pthread_cond_wait(&g_cond, &g_lock);
        continue;
      }
      if (client.input_subscriber || client.text_guest) {
        if (gone || !client.messages.empty()) break;
        pthread_cond_wait(&g_cond, &g_lock);
        continue;
      }
      power_changed = !gone && (sent_power != g_power || sent_brightness != g_brightness);
      sensor = (gone || power_changed) ? 0 : sensor_changed();
      cursor_img = !gone && !power_changed && !sensor && client.wants_cursor &&
                   g_cursor_img_seq != 0 && sent_cursor_img != g_cursor_img_seq;
      cursor_pos_changed = !gone && !power_changed && !sensor && !cursor_img &&
                           client.wants_cursor && sent_cursor_pos != g_cursor_pos_seq;
      if (gone || power_changed || client.sample_clock || !client.messages.empty() || sensor ||
          cursor_img || cursor_pos_changed ||
          changed_pad() != kGamepads || changed_led() != kKeyboards) break;

      if (g_changes == seen) {
        pthread_cond_wait(&g_cond, &g_lock);
        continue;
      }
      if (!client.pictures ||
          (!client.host_shown && g_changes - seen == g_host_changes - seen_host)) {
        seen = g_changes;
        seen_host = g_host_changes;
        continue;
      }
      const uint64_t now = now_us();
      const int cap_fps = g_refresh_hz > 0 && g_refresh_hz < kMaxFps ? g_refresh_hz : kMaxFps;
      const uint64_t rem_us = pacer.wait_us(now, cap_fps);
      if (rem_us > 0) {
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        const uint64_t rem_ns = rem_us * 1000ULL;
        until.tv_sec += static_cast<time_t>((until.tv_nsec + rem_ns) / 1000000000ULL);
        until.tv_nsec = static_cast<long>((until.tv_nsec + rem_ns) % 1000000000ULL);
        pthread_cond_timedwait(&g_cond, &g_lock, &until);
        continue;
      }
      scan_cap_fps = cap_fps;
      seen = g_changes;
      seen_host = g_host_changes;
      break;
    }
    if (!client.messages.empty()) {
      auto message = std::move(client.messages.front());
      client.messages.pop_front();
      pthread_mutex_unlock(&g_lock);
      if (!write_all(fd, message.data(), message.size())) break;
      continue;
    }
    if (power_changed) {
      sent_power = g_power;
      hdr[0] = kPowerMagic;
      hdr[1] = g_power;
      hdr[2] = static_cast<uint32_t>(g_refresh_hz);
      hdr[3] = sent_brightness = g_brightness;
    } else if (client.sample_clock) {
      client.sample_clock = false;
      timespec ts;
      clock_gettime(CLOCK_MONOTONIC, &ts);
      uint64_t ns = ts.tv_sec * 1000000000ull + ts.tv_nsec;
      hdr[0] = kTimeSampleMagic;
      memcpy(hdr + 1, &ns, sizeof ns);
    } else if (sensor) {
      motion_initial[sensor] = true;
      sent_sensor_us[sensor] = g_sensor_us[sensor];
      hdr[0] = kSensorRateMagic;
      hdr[1] = static_cast<uint32_t>(sensor);
      hdr[2] = g_sensor_us[sensor];
    } else if (cursor_img) {
      sent_cursor_img = g_cursor_img_seq;
      hdr[0] = kCursorImageMagic;
      hdr[1] = g_cursor_w;
      hdr[2] = g_cursor_h;
      hdr[3] = sent_cursor_img;
      cursor_copy = g_cursor_rgba;
    } else if (cursor_pos_changed) {
      sent_cursor_pos = g_cursor_pos_seq;
      hdr[0] = kCursorPosMagic;
      hdr[1] = g_cursor_pos_hdr[0];
      hdr[2] = g_cursor_pos_hdr[1];
      hdr[3] = g_cursor_pos_hdr[2];
    } else if (unsigned slot = changed_led(); slot < kKeyboards) {
      hdr[0] = kKeyboardLedMagic;
      hdr[1] = slot;
      hdr[2] = g_keyboard_leds[slot].mask;
      g_keyboard_leds[slot].pending = false;
    } else if (unsigned pad = changed_pad(); pad < kGamepads) {
      auto& p = g_outputs[pad];
      hdr[3] = p.generation << 8 | pad;
      if (p.motion >= 0) {
        hdr[0] = kPadEnableMagic;
        hdr[1] = p.motion;
        p.motion = -1;
      } else if (p.color >= 0) {
        hdr[0] = kPadColorMagic;
        hdr[1] = p.color;
        p.color = -1;
      } else if (p.send_motors) {
        hdr[0] = kGamepadMotorMagic;
        hdr[1] = p.motors;
        // A level can rise and fall while the socket is writing a frame.
        // Preserve those taps and simultaneous transients in separate IDGVs.
        p.send_motors = false;
        for (unsigned i = 0; i < 4; ++i) {
          if (!((p.sent | p.motors) & (255u << (i * 8)))) p.pulses[i] = std::max(p.pulses[i], p.peaks[i]);
          p.peaks[i] = 0;
          if (!p.pulses[i]) continue;
          if (hdr[2]) p.send_motors = true;
          else {
            hdr[2] = p.pulses[i] | i << 8;
            p.pulses[i] = 0;
          }
        }
        p.sent = p.motors;
      } else {
        hdr[0] = kGamepadLightsMagic;
        hdr[1] = p.lights;
        p.send_lights = false;
      }
    }
    pthread_mutex_unlock(&g_lock);
    if (gone) break;
    auto send_header = [&] {
      HL_PanelOutput output{hdr[0], hdr[1], hdr[2], hdr[3]};
      uint8_t bytes[HL_PANEL_OUTPUT_MIN_BYTES];
      return hl_write_PanelOutput(bytes, sizeof bytes, &output) && write_all(fd, bytes, sizeof bytes);
    };
    if (hdr[0] && hdr[0] != kCursorImageMagic) {
      if (!send_header()) break;
      continue;
    }
    if (cursor_img) {
      if (!send_header() ||
          (!cursor_copy.empty() && !write_all(fd, cursor_copy.data(), cursor_copy.size())))
        break;
      continue;
    }
    pacer.note_scan(now_us(), scan_cap_fps);
    uint32_t w = 0, h = 0;
    uint64_t hash = scan(&out, &w, &h);
    if (!hash || hash == sent_hash) continue;  // nothing to show, or the same picture again
    sent_hash = hash;
    hdr[0] = kFrameMagic;
    hdr[1] = w;
    hdr[2] = h;
    hdr[3] = seen;
    if (!send_header() || !write_all(fd, out.data(), out.size())) break;
  }
  shutdown(fd, SHUT_RDWR);
  pthread_join(reader, nullptr);
  pthread_mutex_lock(&g_lock);
  for (auto it = g_clients.begin(); it != g_clients.end(); ++it)
    if (*it == &client) { g_clients.erase(it); break; }
  pthread_mutex_unlock(&g_lock);
  close(fd);
  return nullptr;
}

void* listen_main(void*) {
  const int ls_unix = g_panel_socket ? listen_unix(g_panel_socket, 4) : -1;
  if (g_panel_socket && ls_unix < 0)
    logf("ikernel: panel link: cannot listen on %s: errno %d", g_panel_socket, errno);
  if (ls_unix >= 0) logf("ikernel: panel link on %s", g_panel_socket);
  const int ls_tcp = g_port > 0 ? listen_tcp(g_port, 4, "panel") : -1;
  if (ls_unix < 0 && ls_tcp < 0) return nullptr;
  while (true) {
    // Watcher startup is independent of g_started: a failed create must retry even
    // after the listener is up, or IDPW never carries a live brightness.
    ensure_brightness_watch();
    pollfd fds[2] = {{ls_unix, POLLIN, 0}, {ls_tcp, POLLIN, 0}};
    const int timeout = g_brightness_watch_started.load(std::memory_order_acquire) ? -1 : 1000;
    if (poll(fds, 2, timeout) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    for (int i = 0; i < 2; ++i) {
      if (!(fds[i].revents & POLLIN)) continue;
      int fd = socket_fd(accept_link(fds[i].fd, i == 0));
      if (fd < 0) {
        // Out of descriptors or memory: the connection waits rather than the loop spinning.
        if (errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM) usleep(100000);
        continue;
      }
      ensure_brightness_watch();
      pthread_t thread;
      const int err = create_host_thread(&thread, nullptr, serve_client,
                                         reinterpret_cast<void*>(static_cast<intptr_t>(fd)));
      if (err != 0) {
        logf("ikernel: panel link: cannot start client thread: errno %d", err);
        close(fd);
        continue;
      }
      pthread_detach(thread);
    }
  }
  if (ls_unix >= 0) close(ls_unix);
  if (ls_tcp >= 0) close(ls_tcp);
  return nullptr;
}

}  // namespace

void start() {
  if (!served() || g_started.exchange(true)) return;
  // changed() 每帧都可能调用。仅获得启动权的线程读写重试时间，避免失败时逐帧创建线程和刷日志。
  static uint64_t retry_at = 0;
  if (retry_at && now_ms() < retry_at) {
    g_started = false;
    return;
  }
  // Same process as serve_client: copy guest shm publishes into this process's g_brightness.
  ensure_brightness_watch();
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  const int err = create_host_thread(&t, &attr, listen_main, nullptr);
  pthread_attr_destroy(&attr);
  if (err != 0) {
    retry_at = now_ms() + 1000;
    g_started = false;
    logf("ikernel: panel link: cannot start listener: errno %d", err);
  }
}

void set_input_sink(InputSink sink) { g_sink.store(sink); }

// Framebuffer-owning guest: shm publishes → copy under g_lock → wake panel clients (IDPW).
void* brightness_watch(void*) {
  BrightnessShared* s = g_brightness_shm;
  if (!s) return nullptr;
  uint32_t seen = 0;
  while (true) {
    const uint32_t now = s->generation.load(std::memory_order_acquire);
    if (now == seen) {
      shm::wait(&s->generation, seen, -1);
      continue;
    }
    seen = now;
    const uint32_t value = s->value.load(std::memory_order_acquire);
    pthread_mutex_lock(&g_lock);
    if (g_brightness != value) {
      g_brightness = value;
      pthread_cond_broadcast(&g_cond);
      static int logged;
      if ((logged++ % 20) == 0)
        logf("ikernel: brightness: panel %.3f",
             value ? (value - 1) / 65536.f : -1.f);
    }
    pthread_mutex_unlock(&g_lock);
  }
}

void ensure_brightness_watch() {
  if (!g_brightness_shm || g_brightness_watch_started.load(std::memory_order_acquire)) return;
  static uint64_t retry_at = 0;
  if (retry_at && now_ms() < retry_at) return;
  if (g_brightness_watch_started.exchange(true)) return;
  pthread_t wt;
  const int err = create_host_thread(&wt, nullptr, brightness_watch, nullptr);
  if (err != 0) {
    retry_at = now_ms() + 1000;
    g_brightness_watch_started.store(false, std::memory_order_release);
    logf("ikernel: brightness: cannot start watcher: errno %d", err);
    return;
  }
  pthread_detach(wt);
}

void init_brightness() {
  if (g_brightness_shm) return;
  g_brightness_shm = new (shm::alloc(sizeof(BrightnessShared))) BrightnessShared();
  // Watcher starts with the panel listener (start): that is often a guest process.
}

void brightness(uint32_t slider) {
  const uint32_t value = slider + 1;
  BrightnessShared* s = g_brightness_shm;
  if (!s) {
    // Before init_brightness (should not happen on a normal boot path).
    pthread_mutex_lock(&g_lock);
    if (g_brightness != value) {
      g_brightness = value;
      pthread_cond_broadcast(&g_cond);
    }
    pthread_mutex_unlock(&g_lock);
    return;
  }
  const uint32_t prev = s->value.exchange(value, std::memory_order_acq_rel);
  if (prev == value) return;
  s->generation.fetch_add(1, std::memory_order_release);
  shm::futex_wake_all(&s->generation);
}

void power(bool on) {
  pthread_mutex_lock(&g_lock);
  g_power = on;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void keyboard_leds(unsigned slot, int source, uint32_t mask) {
  pthread_mutex_lock(&g_lock);
  auto& output = g_keyboard_leds[slot];
  if (output.owner != source || output.mask != mask) {
    bool pending = source >= 0 && (output.owner == source || mask != 0);
    output = {source, mask, pending};
    if (pending) pthread_cond_broadcast(&g_cond);
  }
  pthread_mutex_unlock(&g_lock);
}

void gamepad_owner(unsigned slot, int source, uint32_t generation) {
  pthread_mutex_lock(&g_lock);
  auto& p = g_outputs[slot];
  // The first panel inherits the player number assigned during boot, never a pulse.
  uint32_t lights = source < 0 ? 0 : p.lights;
  p = {source, generation, lights};
  if (lights) {
    p.send_lights = true;
    pthread_cond_broadcast(&g_cond);
  }
  pthread_mutex_unlock(&g_lock);
}

void gamepad_color(unsigned slot, uint32_t rgb) {
  pthread_mutex_lock(&g_lock);
  g_outputs[slot].color = rgb & 0xffffff;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void gamepad_motion(unsigned slot, bool enabled) {
  pthread_mutex_lock(&g_lock);
  g_outputs[slot].motion = enabled;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void gamepad_motor(unsigned slot, uint32_t report) {
  unsigned index = (report >> 8) & 255, amplitude = report & 255;
  if (index != 255 && index >= 4) return;
  pthread_mutex_lock(&g_lock);
  auto& p = g_outputs[slot];
  if (index == 255) {
    p.motors = 0;
    std::fill_n(p.pulses, 4, 0);
    std::fill_n(p.peaks, 4, 0);
  } else if (report & 0x10000) {
    p.pulses[index] = std::max<unsigned>(p.pulses[index], amplitude);
  } else {
    p.peaks[index] = std::max<unsigned>(p.peaks[index], amplitude);
    p.motors = (p.motors & ~(255u << index * 8)) | amplitude << index * 8;
  }
  p.send_motors = true;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void player_light(unsigned slot, uint32_t mask, uint32_t value) {
  pthread_mutex_lock(&g_lock);
  auto& p = g_outputs[slot];
  uint32_t lights = (p.lights & ~mask) | (value & mask);
  if (lights != p.lights) {
    p.lights = lights;
    p.send_lights = true;
    pthread_cond_broadcast(&g_cond);
  }
  pthread_mutex_unlock(&g_lock);
}

void sensor_interval(Sensor sensor, uint32_t us) {
  pthread_mutex_lock(&g_lock);
  g_sensor_us[sensor] = us;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void set_scanout(bool (*lock)(Picture*), void (*unlock)()) {
  g_scanout_lock.store(lock);
  g_scanout_unlock.store(unlock);
}

void changed(bool shown_by_host) {
  if (!served()) return;
  start();
  pthread_mutex_lock(&g_lock);
  ++g_changes;
  if (shown_by_host) ++g_host_changes;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void cursor_image(uint32_t width, uint32_t height, const uint8_t* rgba) {
  if (!served() || !width || !height || width > 1024 || height > 1024 || !rgba) return;
  start();
  const size_t bytes = static_cast<size_t>(width) * height * 4;
  pthread_mutex_lock(&g_lock);
  g_cursor_w = width;
  g_cursor_h = height;
  g_cursor_rgba.assign(rgba, rgba + bytes);
  ++g_cursor_img_seq;
  pthread_cond_broadcast(&g_cond);
  pthread_mutex_unlock(&g_lock);
}

void cursor_pos(int32_t x, int32_t y, uint32_t w, uint32_t h, uint32_t panel_w, uint32_t panel_h,
                bool visible) {
  if (!served()) return;
  start();
  auto clamp_i16 = [](int32_t v) -> uint32_t {
    if (v < -32768) v = -32768;
    if (v > 32767) v = 32767;
    return static_cast<uint16_t>(static_cast<int16_t>(v));
  };
  const uint32_t h0 = clamp_i16(x) | (clamp_i16(y) << 16);
  const uint32_t h1 = visible ? ((w & 0xFFFFu) | ((h & 0xFFFFu) << 16)) : 0u;
  const uint32_t h2 = (visible ? 0x80000000u : 0u) | (panel_w & 0xFFFFu) | ((panel_h & 0x7FFFu) << 16);
  pthread_mutex_lock(&g_lock);
  const bool same = g_cursor_pos_seq != 0 &&
                    g_cursor_pos_hdr[0] == h0 && g_cursor_pos_hdr[1] == h1 && g_cursor_pos_hdr[2] == h2;
  if (!same) {
    g_cursor_pos_hdr[0] = h0;
    g_cursor_pos_hdr[1] = h1;
    g_cursor_pos_hdr[2] = h2;
    ++g_cursor_pos_seq;
    pthread_cond_broadcast(&g_cond);
  }
  pthread_mutex_unlock(&g_lock);
}

}  // namespace idroid::hostlink
