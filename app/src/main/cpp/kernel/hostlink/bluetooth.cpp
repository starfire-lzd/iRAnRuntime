// SPDX-License-Identifier: GPL-3.0-or-later

#include "hostlink.h"
#include "ipc/transport.h"
#include "hostlink/tcp.h"
#include "signals.h"
#include "log.h"
#include "hostlink/clock.h"

#include <cerrno>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace idroid::hostlink {

using idroid::ipc::transport::accept_link;
using idroid::ipc::transport::listen_unix;

const char* g_bluetooth_socket = nullptr;

namespace {

// ---- Bluetooth iAP2 transport stream ----

// Android's RFCOMM iAP2 service connects on a private Unix socket; explicit
// --panel-port probes can use g_port + 3. The guest's native iAP2
// transport opens /dev/idroid-bt; this forwards its byte stream both ways, preserving
// packet boundaries inside the bytes (the link layer frames itself). When either side
// closes, the other sees EOF, so a new RFCOMM connection starts a fresh device open.
void* bt_main(void* arg) {
  pthread_setname_np(pthread_self(), "bt-link");
  const int in = static_cast<int>(reinterpret_cast<intptr_t>(arg));
  const int ls_unix = g_bluetooth_socket ? listen_unix(g_bluetooth_socket) : -1;
  if (g_bluetooth_socket && ls_unix < 0)
    logf("ikernel: bluetooth link: cannot listen on %s: errno %d", g_bluetooth_socket, errno);
  if (ls_unix >= 0) logf("ikernel: bluetooth link on %s", g_bluetooth_socket);
  int ls_tcp = -1;
  uint64_t retry_at = 0;
  auto start_tcp = [&] {
    ls_tcp = listen_tcp(g_port + HL_IAP2_PORT_OFFSET, 1, "bluetooth", retry_at != 0);
    retry_at = ls_tcp < 0 && errno == EADDRINUSE ? now_ms() + 500 : 0;
    if (ls_tcp >= 0) logf("ikernel: bluetooth link on 127.0.0.1:%d", g_port + HL_IAP2_PORT_OFFSET);
  };
  if (g_port > 0) start_tcp();
  else if (!g_bluetooth_socket) logf("ikernel: bluetooth link: no socket configured");
  int client = -1;
  std::vector<uint8_t> to_host, to_guest;
  auto drop_client = [&] {
    if (client >= 0) close(client);
    client = -1;
    to_host.clear();
    to_guest.clear();
  };
  auto flush = [&] {
    while (!to_host.empty()) {
      ssize_t w = send(client, to_host.data(), to_host.size(), MSG_NOSIGNAL | MSG_DONTWAIT);
      if (w > 0) to_host.erase(to_host.begin(), to_host.begin() + w);
      else if (w < 0 && errno == EINTR) continue;
      else break;
    }
    while (!to_guest.empty()) {
      ssize_t w = send(in, to_guest.data(), to_guest.size(), MSG_NOSIGNAL | MSG_DONTWAIT);
      if (w > 0) to_guest.erase(to_guest.begin(), to_guest.begin() + w);
      else if (w < 0 && errno == EINTR) continue;
      else break;
    }
  };
  bool guest_open = true;
  while (guest_open) {
    flush();
    int timeout = -1;
    if (retry_at) {
      const uint64_t now = now_ms();
      if (now >= retry_at) { start_tcp(); continue; }
      timeout = static_cast<int>(retry_at - now);
    }
    pollfd fds[4] = {{in, static_cast<short>(POLLIN | (to_guest.empty() ? 0 : POLLOUT)), 0},
                     {ls_unix, POLLIN, 0}, {ls_tcp, POLLIN, 0},
                     {client, static_cast<short>(POLLIN | (to_host.empty() ? 0 : POLLOUT)), 0}};
    if (poll(fds, 4, timeout) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      uint8_t buf[8192];
      ssize_t r = recv(in, buf, sizeof buf, MSG_DONTWAIT);
      if (r > 0) {
        if (client >= 0) to_host.insert(to_host.end(), buf, buf + r);
        else logf("ikernel: bluetooth link: guest wrote %zd bytes without a peer", r);
      } else if (r == 0) {
        guest_open = false;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        guest_open = false;
      }
    }
    for (int i = 1; i <= 2; ++i) {
      if (!(fds[i].revents & POLLIN)) continue;
      int fd = accept_link(fds[i].fd, i == 1);
      if (fd >= 0) {
        drop_client();
        client = fd;
        fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK);
        logf("ikernel: bluetooth link: peer connected");
      }
    }
    if (client >= 0 && (fds[3].revents & (POLLIN | POLLHUP | POLLERR))) {
      uint8_t buf[8192];
      ssize_t r = recv(client, buf, sizeof buf, MSG_DONTWAIT);
      if (r > 0) {
        to_guest.insert(to_guest.end(), buf, buf + r);
      } else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        logf("ikernel: bluetooth link: peer disconnected");
        drop_client();
        guest_open = false;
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

int bt_open(bool cloexec) {
  int pair[2];
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) != 0) return -1;
  fcntl(pair[0], F_SETFL, fcntl(pair[0], F_GETFL) | O_NONBLOCK);
  if (!cloexec) fcntl(pair[1], F_SETFD, 0);
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int e = create_host_thread(&t, &attr, bt_main, reinterpret_cast<void*>(static_cast<intptr_t>(pair[0])));
  pthread_attr_destroy(&attr);
  if (e != 0) {
    close(pair[0]);
    close(pair[1]);
    errno = e;
    return -1;
  }
  return pair[1];
}

}  // namespace idroid::hostlink
