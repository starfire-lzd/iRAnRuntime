// SPDX-License-Identifier: GPL-3.0-or-later
#include "tcp.h"
#include "ipc/transport.h"
#include "log.h"

#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#include <cerrno>
#include <cstdint>
#include <cstdlib>

namespace idroid::hostlink {

static in_addr_t panel_bind_addr(const char** label) {
  const char* env = getenv("IDROID_PANEL_BIND");
  if (env && *env) {
    in_addr a{};
    if (inet_pton(AF_INET, env, &a) == 1) {
      if (label) *label = env;
      return a.s_addr;
    }
  }
  if (label) *label = "127.0.0.1";
  return htonl(INADDR_LOOPBACK);
}

// The TCP listener on --panel-port (or, + 1, the speaker's), or -1.
int listen_tcp(int port, int backlog, const char* name, bool retry) {
  const char* bind_label = "127.0.0.1";
  sockaddr_in sa{};
  sa.sin_family = AF_INET;
  sa.sin_port = htons(static_cast<uint16_t>(port));
  sa.sin_addr.s_addr = panel_bind_addr(&bind_label);
  int ls = ipc::transport::socket_fd(socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0));
  int one = 1;
  if (ls >= 0) setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  if (ls < 0 || bind(ls, reinterpret_cast<sockaddr*>(&sa), sizeof sa) != 0 || listen(ls, backlog) != 0) {
    // Another process has the port (a second framebuffer client), or no network.
    const int error = errno;
    if (!retry || error != EADDRINUSE)
      logf("ikernel: %s link: cannot listen on %s:%d: errno %d", name, bind_label, port, error);
    if (ls >= 0) close(ls);
    errno = error;
    return -1;
  }
  logf("ikernel: %s link on %s:%d", name, bind_label, port);
  return ls;
}

}  // namespace idroid::hostlink
