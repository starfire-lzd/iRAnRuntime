// SPDX-License-Identifier: GPL-3.0-or-later

#include "hostlink.h"
#include "ipc/transport.h"
#include "signals.h"
#include "log.h"
#include "torch.h"
#include "pidfd.h"
#include "shm.h"

#include <atomic>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <poll.h>
#include <pthread.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

namespace idroid::hostlink {

using idroid::ipc::transport::close_fd;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::peer_is_user;
using idroid::ipc::transport::write_all;

namespace {

// ---- the torch ----

std::mutex g_torch_fds_lock;
int g_torch_listener = -1;
int g_torch_client = -1;
int g_torch_wake = -1;
int g_torch_owner_pidfd = -1;
uint32_t g_torch_watch_start_gen = 0;
std::atomic<bool> g_torch_stop{false};

// Wakes torch_main whenever any guest process writes a new request to /dev/idroid-torch.
void* torch_cmd_watch(void* arg) {
  const int wake = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  auto* gen = torch::cmd_generation();
  uint32_t seen = g_torch_watch_start_gen;
  if (torch::desired(nullptr, nullptr, nullptr)) {
    const uint64_t one = 1;
    if (write(wake, &one, sizeof one) < 0 && errno == EBADF) return nullptr;
  }
  while (!g_torch_stop.load(std::memory_order_acquire)) {
    const uint32_t now = gen->load(std::memory_order_acquire);
    if (now != seen) {
      seen = now;
      const uint64_t one = 1;
      ssize_t w = write(wake, &one, sizeof one);
      if (w < 0 && errno == EBADF) break;
      continue;
    }
    shm::wait(gen, seen, -1);
  }
  return nullptr;
}

void* torch_main(void*) {
  TorchSession s;
  s.ls = g_torch_listener;
  s.wake = g_torch_wake;
  s.uid = static_cast<uint32_t>(getuid());
  s.self_host_pid = static_cast<int32_t>(getpid());
  s.send_desired();

  while (true) {
    const int polled_client = s.client;
    const int polled_owner_pidfd = s.owner_pidfd;
    const int32_t polled_owner_pid = s.watched_pid;
    pollfd fds[4] = {{s.ls, POLLIN, 0},
                     {s.wake, POLLIN, 0},
                     {polled_client, POLLIN, 0},
                     {polled_owner_pidfd, POLLIN, 0}};
    if (poll(fds, 4, -1) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (!s.handle_poll(fds[0].revents, fds[1].revents, fds[2].revents, fds[3].revents,
                       polled_client, polled_owner_pidfd, polled_owner_pid)) {
      break;
    }
  }
  s.shutdown();
  g_torch_stop.store(true, std::memory_order_release);
  torch::wake_cmd_watchers();
  std::lock_guard<std::mutex> hold(g_torch_fds_lock);
  close(s.ls);
  close(s.wake);
  g_torch_listener = g_torch_wake = -1;
  return nullptr;
}

}  // namespace

bool serve_torch(const char* path) {
  int fd = listen_unix(path);
  if (fd < 0) {
    logf("ikernel: torch link: cannot listen on %s: errno %d", path, errno);
    return false;
  }
  int wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (wake < 0) {
    logf("ikernel: torch link: cannot create eventfd: errno %d", errno);
    close(fd);
    unlink(path);
    return false;
  }
  g_torch_stop.store(false, std::memory_order_release);
  g_torch_watch_start_gen = torch::cmd_generation()->load(std::memory_order_acquire);
  g_torch_listener = fd;
  g_torch_wake = wake;
  pthread_t wt;
  int err = create_host_thread(&wt, nullptr, torch_cmd_watch, reinterpret_cast<void*>(static_cast<intptr_t>(wake)));
  if (err != 0) {
    logf("ikernel: torch link: cannot start watcher: errno %d", err);
    close(wake);
    close(fd);
    g_torch_listener = g_torch_wake = -1;
    unlink(path);
    return false;
  }
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  err = create_host_thread(&t, &attr, torch_main, nullptr);
  pthread_attr_destroy(&attr);
  if (err != 0) {
    logf("ikernel: torch link: cannot start listener: errno %d", err);
    g_torch_stop.store(true, std::memory_order_release);
    torch::wake_cmd_watchers();
    pthread_join(wt, nullptr);
    close(wake);
    close(fd);
    g_torch_listener = g_torch_wake = -1;
    unlink(path);
    return false;
  }
  torch::set_bridge_enabled();
  pthread_detach(wt);
  return true;
}

void TorchSession::clear_owner_watch() {
  if (owner_pidfd >= 0) {
    std::lock_guard<std::mutex> hold(g_torch_fds_lock);
    close(owner_pidfd);
    if (g_torch_owner_pidfd == owner_pidfd) g_torch_owner_pidfd = -1;
    owner_pidfd = -1;
  }
  watched_pid = 0;
}

// Tracks the owning guest process via pidfd so SIGKILL turns the LED off even before the
// parent reaps the child. Returns false if the owner has already died and been released.
bool TorchSession::sync_owner_watch(uint32_t op, int32_t owner_pid) {
  if (op != torch::kRequestOn || owner_pid <= 0 || owner_pid == self_host_pid) {
    clear_owner_watch();
    return true;
  }
  if (owner_pid == watched_pid && owner_pidfd >= 0) return true;
  clear_owner_watch();
  if (allow_pidfd) {
    std::lock_guard<std::mutex> hold(g_torch_fds_lock);
    int pfd = pidfd::open(owner_pid);
    if (pfd >= 0) {
      owner_pidfd = pfd;
      if (ls >= 0 && ls == g_torch_listener) g_torch_owner_pidfd = pfd;
      watched_pid = owner_pid;
      return true;
    }
    if (errno == ENOSYS) allow_pidfd = false;
  }
  // Without pidfds, the regular reaper releases the owner. Also catch an
  // already reaped owner when resyncing the link.
  if (kill(owner_pid, 0) < 0 && errno == ESRCH) {
    torch::release_process(owner_pid);
    return false;
  }
  return true;
}

void TorchSession::drop_client() {
  if (client < 0) return;
  {
    std::lock_guard<std::mutex> hold(g_torch_fds_lock);
    close(client);
    if (g_torch_client == client) g_torch_client = -1;
    client = -1;
  }
  have = 0;
  torch::report_disconnect();
}

// Forwards only undelivered guest command generations (gen != sent_cmd_gen) so a
// reconnect never replays an already-applied OFF or ON over later Android torch changes.
void TorchSession::send_desired() {
  for (int tries = 0; tries < 4; ++tries) {
    uint32_t op = torch::kRequestOff;
    float level = 0.0f;
    uint32_t gen = 0;
    int32_t owner_pid = 0;
    if (!torch::desired(&op, &level, &gen, &owner_pid)) {
      clear_owner_watch();
      return;
    }
    if (!sync_owner_watch(op, owner_pid)) continue;
    if (client < 0 || gen == sent_cmd_gen) return;
    HL_TorchRequest request{torch::kRequestMagic, op, op == torch::kRequestOn ? level : 0.0f};
    uint8_t bytes[HL_TORCH_REQUEST_MIN_BYTES];
    if (!hl_write_TorchRequest(bytes, sizeof bytes, &request) || !write_all(client, bytes, sizeof bytes)) {
      drop_client();
      return;
    }
    sent_cmd_gen = gen;
    return;
  }
}

bool TorchSession::handle_poll(short ls_revents, short wake_revents, short client_revents,
                               short owner_revents, int polled_client, int polled_owner_pidfd,
                               int32_t polled_owner_pid) {
  static_assert(sizeof(rec) == HL_TORCH_STATUS_MIN_BYTES);
  // Handle owner death first using the PID captured for this poll() call, before any
  // command wake or accept event can call send_desired() and replace watched_pid.
  if (polled_owner_pidfd >= 0 && (owner_revents & (POLLIN | POLLHUP | POLLERR))) {
    clear_owner_watch();
    torch::release_process(polled_owner_pid);
    send_desired();
  }
  if (ls >= 0 && (ls_revents & POLLIN)) {
    int fd = -1;
    {
      std::lock_guard<std::mutex> hold(g_torch_fds_lock);
      fd = accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
      if (fd < 0) {
        if (errno != EINTR && errno != EAGAIN) return false;
      } else {
        if (peer_is_user(fd, uid)) {
          timeval tv{2, 0};
          setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
          if (client >= 0) close(client);
          client = fd;
          if (ls == g_torch_listener) g_torch_client = fd;
          have = 0;
        } else {
          close(fd);
          fd = -1;
        }
      }
    }
    if (fd >= 0) send_desired();
  }
  if (wake >= 0 && (wake_revents & POLLIN)) {
    uint64_t val = 0;
    while (read(wake, &val, sizeof val) > 0) {}
    send_desired();
  }
  if (polled_client >= 0 && client == polled_client &&
      (client_revents & (POLLIN | POLLHUP | POLLERR))) {
    while (client >= 0) {
      ssize_t r = recv(client, rec + have, sizeof rec - have, MSG_DONTWAIT);
      if (r == 0) {
        drop_client();
        break;
      }
      if (r < 0) {
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) break;
        drop_client();
        break;
      }
      have += static_cast<size_t>(r);
      if (have < sizeof rec) continue;
      have = 0;
      HL_TorchStatus wire{};
      if (!hl_read_TorchStatus(rec, sizeof rec, &wire)) {
        drop_client();
        break;
      }
      torch::Status st{wire.magic, wire.flags, wire.maxStrength, wire.level};
      if (!torch::valid_status(st)) {
        drop_client();
        break;
      }
      torch::report_status(st);
    }
  }
  return true;
}

void TorchSession::shutdown() {
  clear_owner_watch();
  drop_client();
}

void torch_before_fork() { g_torch_fds_lock.lock(); }

void torch_after_fork(bool child) {
  if (child) {
    close_fd(g_torch_client);
    close_fd(g_torch_listener);
    close_fd(g_torch_wake);
    close_fd(g_torch_owner_pidfd);
  }
  g_torch_fds_lock.unlock();
}

}  // namespace idroid::hostlink
