// SPDX-License-Identifier: GPL-3.0-or-later

#include "hostlink.h"
#include "ipc/transport.h"
#include "ipc/unix.h"
#include "hostlink/tcp.h"
#include "signals.h"
#include "log.h"
#include "hostlink/clock.h"

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <pthread.h>
#include <string>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

namespace idroid::hostlink {

using idroid::ipc::transport::accept_link;
using idroid::ipc::transport::close_fd;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::peer_is_self;

namespace {

static pid_t g_audio_owner = 0;  // the process that opened the speaker (audiomxd)
// ---- the speaker ----

constexpr uint32_t kAudioMagic = HL_AUDIO_MAGIC;  // 'IDAU'

// What the guest's driver writes to `in` (one record per write), out to the socket's
// client. Ends when the guest has closed the device.
void* audio_main(void* arg) {
  pthread_setname_np(pthread_self(), "audio-link");
  setpriority(PRIO_PROCESS, 0, -8);
  const int in = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  const int ls_unix = g_audio_socket ? listen_unix(g_audio_socket) : -1;
  if (g_audio_socket && ls_unix < 0)
    logf("ikernel: audio link: cannot listen on %s: errno %d", g_audio_socket, errno);
  if (ls_unix >= 0) logf("ikernel: audio link on %s", g_audio_socket);
  // A previous speaker may still own the optional TCP port when its replacement opens.
  int ls_tcp = -1;
  uint64_t retry_at = 0;
  auto start_tcp = [&] {
    ls_tcp = listen_tcp(g_port + HL_AUDIO_PORT_OFFSET, 1, "audio", retry_at != 0);
    retry_at = ls_tcp < 0 && errno == EADDRINUSE ? now_ms() + 500 : 0;
  };
  if (g_port > 0) start_tcp();
  HL_AudioHeader format{};      // the driver's first record; format.magic == 0: not seen yet
  size_t may_lag = 0;           // bytes a client may be behind before it loses cycles (200 ms)
  int client = -1;
  std::vector<uint8_t> out;     // what the client's socket has not taken yet
  std::vector<uint8_t> record(1 << 16);
  auto drop_client = [&] {
    if (client >= 0) close(client);
    client = -1;
    out.clear();
  };
  // Queue the header as soon as both sides are ready. accept and a short
  // sound's only PCM record can arrive in the same poll result.
  auto queue_format = [&] {
    if (client < 0 || !format.magic) return;
    uint8_t bytes[HL_AUDIO_HEADER_MIN_BYTES];
    if (hl_write_AudioHeader(bytes, sizeof bytes, &format))
      out.insert(out.end(), bytes, bytes + sizeof bytes);
  };
  while (true) {
    while (client >= 0 && !out.empty()) {
      ssize_t w = send(client, out.data(), out.size(), MSG_NOSIGNAL | MSG_DONTWAIT);
      if (w > 0) {
        out.erase(out.begin(), out.begin() + w);
      } else if (w < 0 && errno == EINTR) {
        continue;
      } else {
        if (!(w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))) drop_client();
        break;
      }
    }
    // Keep serving the private socket and consuming guest records and EOF while busy.
    int timeout = -1;
    if (retry_at) {
      const uint64_t now = now_ms();
      if (now >= retry_at) {
        start_tcp();
        continue;
      }
      timeout = static_cast<int>(retry_at - now);
    }
    pollfd fds[4] = {{in, POLLIN, 0},
                     {ls_unix, POLLIN, 0},
                     {ls_tcp, POLLIN, 0},
                     {client, static_cast<short>(POLLIN | (out.empty() ? 0 : POLLOUT)), 0}};
    if (poll(fds, 4, timeout) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (fds[3].revents & (POLLIN | POLLHUP | POLLERR)) {
      // A client sends nothing: this is its end of the connection closing.
      uint8_t byte;
      ssize_t r = recv(client, &byte, 1, MSG_DONTWAIT);
      if (r == 0 || (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) drop_client();
    }
    for (int i = 1; i <= 2; ++i) {
      if (!(fds[i].revents & POLLIN)) continue;
      int fd = accept_link(fds[i].fd, i == 1);
      if (fd >= 0) {  // the newcomer is the client
        drop_client();
        client = fd;
        queue_format();
      }
    }
    if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      ssize_t r = recv(in, record.data(), record.size(), MSG_DONTWAIT);
      if (r == 0) break;  // closed by the guest
      if (r < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
        break;
      }
      if (!format.magic) {
        if (r != HL_AUDIO_HEADER_MIN_BYTES || !hl_read_AudioHeader(record.data(), r, &format) ||
            format.magic != kAudioMagic || !format.rate || !format.channels || !format.bits) {
          logf("ikernel: audio link: the device's first write is not a format");
          break;
        }
        queue_format();
        may_lag = static_cast<size_t>(format.rate) * format.channels * (format.bits / 8) / 5;
        logf("ikernel: speaker: %u Hz, %u channels, %u bits", format.rate, format.channels, format.bits);
      } else if (client >= 0 && out.size() <= may_lag) {
        out.insert(out.end(), record.data(), record.data() + r);
      }
    }
  }
  drop_client();
  if (ls_unix >= 0) close(ls_unix);
  if (ls_tcp >= 0) close(ls_tcp);
  close(in);
  return nullptr;
}

}  // namespace

int audio_open(bool cloexec) {
  g_audio_owner = getpid();  // the speaker's server: it, and no other, reports the volume
  // Records, so that a write is taken whole or not at all.
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair) != 0) return -1;
  fcntl(pair[1], F_SETFL, fcntl(pair[1], F_GETFL) | O_NONBLOCK);
  if (!cloexec) fcntl(pair[1], F_SETFD, 0);
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int e = create_host_thread(&t, &attr, audio_main, reinterpret_cast<void*>(static_cast<intptr_t>(pair[0])));
  pthread_attr_destroy(&attr);
  if (e != 0) {
    close(pair[0]);
    close(pair[1]);
    errno = e;
    return -1;
  }
  return pair[1];
}

// ---- the speaker's volume ----

const char* g_volume_socket = nullptr;  // beside the root: the app connects there

std::mutex g_volume_fds_lock;
int g_volume_listener = -1;     // the link's listener, closed in forked children
bool g_volume_opening = false;  // the check and the bind are apart

void volume_before_fork() { g_volume_fds_lock.lock(); }

void volume_after_fork(bool child) {
  if (child && g_volume_listener >= 0) {
    close_fd(g_volume_listener);
  }
  g_volume_fds_lock.unlock();
}

// The guest's records, to the app that plays the sound: nothing comes back.
void* volume_main(void* arg) {
  const int in = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  int ls = -1;
  if (g_volume_socket) {
    ls = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (ls >= 0) {
      std::lock_guard<std::mutex> hold(g_volume_fds_lock);
      g_volume_listener = ls;
    }
    // A socket an earlier boot left is replaced only if nothing answers at it.
    auto bind_here = [&]() {
      if (idroid_ipc_unix_bind(ls, g_volume_socket) == 0) return listen(ls, 1) == 0;
      if (errno != EADDRINUSE) return false;
      // One process at a time: the check and the unlink would race otherwise.
      std::string lock_path = std::string(g_volume_socket) + ".lock";
      int lf = open(lock_path.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
      if (lf >= 0) flock(lf, LOCK_EX);
      bool taken = idroid_ipc_unix_bind(ls, g_volume_socket) == 0;
      if (!taken && errno == EADDRINUSE) {
        struct stat st{};
        if (lstat(g_volume_socket, &st) == 0 && S_ISSOCK(st.st_mode)) {
          int probe = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
          bool alive = probe >= 0 && idroid_ipc_unix_connect(probe, g_volume_socket) == 0;
          if (probe >= 0) close(probe);
          if (!alive) {  // a leftover, not a listener that serves the app
            unlink(g_volume_socket);
            taken = idroid_ipc_unix_bind(ls, g_volume_socket) == 0;
          }
        }
      }
      if (taken) taken = listen(ls, 1) == 0;  // under the lock: another process waits for it
      if (lf >= 0) {
        flock(lf, LOCK_UN);
        close(lf);
      }
      return taken;
    };
    if (ls < 0 || !bind_here()) {
      logf("ikernel: volume link: cannot listen on %s: errno %d", g_volume_socket, errno);
      std::lock_guard<std::mutex> hold(g_volume_fds_lock);
      if (g_volume_listener == ls) g_volume_listener = -1;
      if (ls >= 0) close(ls);
      ls = -1;
    } else {
      std::lock_guard<std::mutex> hold(g_volume_fds_lock);
      g_volume_opening = false;
      logf("ikernel: volume link on %s", g_volume_socket);
    }
  }
  if (ls < 0) {
    std::lock_guard<std::mutex> hold(g_volume_fds_lock);
    g_volume_opening = false;  // no socket at all: the name is free again
  }
  int client = -1;
  int polled_client = -1;
  uint8_t record[8];
  uint8_t last[HL_VOLUME_MIN_BYTES];  // latest encoded level, for a client that comes
  bool have_last = false;
  uint8_t pending[HL_VOLUME_MIN_BYTES];  // what the app's socket could not take yet
  bool have_pending = false;
  uint8_t inrec[HL_VOLUME_MIN_BYTES];  // from the app, kept while it is partial
  int have_in = 0;
  while (true) {
    polled_client = client;
    pollfd fds[3] = {{in, POLLIN, 0}, {ls, POLLIN, 0},
                     {client, static_cast<short>(POLLIN | POLLHUP | POLLERR | (have_pending ? POLLOUT : 0)), 0}};
    if (poll(fds, 3, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (ls >= 0 && (fds[1].revents & POLLIN)) {
      int fd = accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
      if (fd >= 0) {
        // The app's user and no other: the socket is in the app's own directory.
        if (!peer_is_self(fd)) {
          close(fd);
        } else {
          if (client >= 0) close(client);
          client = fd;
          have_pending = false;  // what the last client could not take is not this one's
          have_in = 0;
          fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
          // What iOS has now: a link that comes back must not wait for a change. Marked as
          // the replay, for the app to drop it if the phone's volume is the newer one.
          if (have_last) {
            HL_Volume previous{};
            if (hl_read_Volume(last, sizeof last, &previous)) {
              HL_VolumeReplay value{kVolumeReplayMagic, previous.level};
              uint8_t replay[HL_VOLUME_REPLAY_MIN_BYTES];
              if (hl_write_VolumeReplay(replay, sizeof replay, &value))
                send(client, replay, sizeof replay, MSG_DONTWAIT | MSG_NOSIGNAL);
            }
          }
        }
      }
    }
    if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      ssize_t n = read(in, record, sizeof record);
      if (n == 0) break;  // the driver closed the device: nothing left to relay
      if (n < 0 && errno != EAGAIN && errno != EINTR) continue;
      if (n == static_cast<ssize_t>(sizeof record)) {
        uint32_t magic;
        memcpy(&magic, record, 4);
        uint8_t bytes[HL_VOLUME_MIN_BYTES];
        bool encoded = false;
        if (magic == kVolumeMagic) {
          float level;
          memcpy(&level, record + 4, sizeof level);
          HL_Volume value{kVolumeMagic, level};
          encoded = hl_write_Volume(bytes, sizeof bytes, &value) != 0;
          if (encoded) {
            memcpy(last, bytes, sizeof last);
            have_last = true;
          }
        }
        // Never wait on the app: a record it cannot take now is the app's to miss, not the
        // driver's to stall on.
        if (encoded) {
          if (send(client, bytes, sizeof bytes, MSG_DONTWAIT | MSG_NOSIGNAL) < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
              memcpy(pending, bytes, sizeof pending);  // sent when the socket takes it
              have_pending = true;
            } else {
              close(client);
              client = -1;
            }
          } else {
            have_pending = false;  // this one is newer than what waited
          }
        }
      }
    }
    if (client >= 0 && client == polled_client && (fds[2].revents & POLLIN)) {
      ssize_t n = recv(client, inrec + have_in, sizeof inrec - have_in, MSG_DONTWAIT);
      if (n > 0) {
        have_in += static_cast<int>(n);
        if (have_in == static_cast<int>(sizeof inrec)) {
          HL_Volume value{};
          // A volume the phone set goes to the guest, which applies it to iOS's own.
          if (hl_read_Volume(inrec, sizeof inrec, &value)) {
            uint8_t device_record[8];
            memcpy(device_record, &kVolumeMagic, sizeof kVolumeMagic);
            memcpy(device_record + 4, &value.level, sizeof value.level);
            send(in, device_record, sizeof device_record, MSG_DONTWAIT | MSG_NOSIGNAL);
            // The guest applies it: what a link that comes back is told is this, not the
            // level from before the phone set its own.
            memcpy(last, inrec, sizeof last);
            have_last = true;
          }
          have_in = 0;
        }
      } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        close(client);
        client = -1;
        have_in = 0;
      }
    }
    if (client >= 0 && client == polled_client && have_pending && (fds[2].revents & POLLOUT)) {
      if (send(client, pending, sizeof pending, MSG_DONTWAIT | MSG_NOSIGNAL) >= 0) have_pending = false;
    }
    if (client >= 0 && client == polled_client && (fds[2].revents & (POLLHUP | POLLERR))) {
      close(client);  // the client the poll looked at, not one taken since
      client = -1;
    }
  }
  if (client >= 0) close(client);
  {
    std::lock_guard<std::mutex> hold(g_volume_fds_lock);
    if (g_volume_listener == ls) g_volume_listener = -1;
    if (ls >= 0) close(ls);
  }
  close(in);
  return nullptr;
}

int volume_open(bool cloexec) {
  // The volume is the speaker's, and only the process that serves the speaker reports it: an
  // identity by what a process holds, not by a path a guest could put a file at.
  if (g_audio_owner == 0 || getpid() != g_audio_owner) {
    errno = EPERM;
    return -1;
  }
  {
    std::lock_guard<std::mutex> hold(g_volume_fds_lock);
    if (g_volume_listener >= 0 || g_volume_opening) {  // a second open would take the socket
      errno = EBUSY;
      return -1;
    }
    g_volume_opening = true;
  }
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, pair) != 0) {
    std::lock_guard<std::mutex> hold(g_volume_fds_lock);
    g_volume_opening = false;
    return -1;
  }
  fcntl(pair[1], F_SETFL, fcntl(pair[1], F_GETFL) | O_NONBLOCK);
  if (!cloexec) fcntl(pair[1], F_SETFD, 0);
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int e = create_host_thread(&t, &attr, volume_main, reinterpret_cast<void*>(static_cast<intptr_t>(pair[0])));
  pthread_attr_destroy(&attr);
  if (e != 0) {
    close(pair[0]);
    close(pair[1]);
    {
      std::lock_guard<std::mutex> hold(g_volume_fds_lock);
      g_volume_opening = false;
    }
    errno = e;
    return -1;
  }
  return pair[1];
}

}  // namespace idroid::hostlink
