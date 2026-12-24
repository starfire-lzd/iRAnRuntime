// SPDX-License-Identifier: GPL-3.0-or-later
#include "transport.h"
#include "unix.h"

#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>

namespace idroid::ipc::transport {

void close_fd(int& fd) {
  if (fd >= 0) close(fd);
  fd = -1;
}

// Local peers are checked against the caller's expected operating-system user.
bool peer_is_user(int fd, uid_t uid) {
  ucred peer{};
  socklen_t len = sizeof peer;
  return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &len) == 0 && peer.uid == uid;
}

bool peer_is_self(int fd) { return peer_is_user(fd, getuid()); }

bool write_all(int fd, const void* p, size_t n) {
  const uint8_t* b = static_cast<const uint8_t*>(p);
  while (n) {
    ssize_t w = send(fd, b, n, MSG_NOSIGNAL);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return false;
    b += w;
    n -= static_cast<size_t>(w);
  }
  return true;
}

bool read_all(int fd, void* p, size_t n) {
  uint8_t* b = static_cast<uint8_t*>(p);
  while (n) {
    ssize_t r = recv(fd, b, n, 0);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return false;
    b += r;
    n -= static_cast<size_t>(r);
  }
  return true;
}

int socket_fd(int fd) {
  if (fd < 0 || fd > STDERR_FILENO) return fd;
  // Callers with closed standard streams may still write to fd 1 or 2.
  // Keep the socket out of those slots so that its binary stream is intact.
  int moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
  int error = errno;
  close(fd);
  if (moved < 0) errno = error;
  return moved;
}

// A connection to one of a link's listeners: a TCP client's has no delay, and a Unix
// socket's must share the process user. -1: none, or not one to serve.
int accept_link(int ls, bool unix_socket) {
  int fd = accept4(ls, nullptr, nullptr, SOCK_CLOEXEC);
  if (fd < 0) return -1;
  if (unix_socket) {
    if (!peer_is_self(fd)) {
      close(fd);
      errno = EPERM;
      return -1;
    }
  } else {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  }
  return fd;
}

// Binds a Unix stream listener, replacing a stale filesystem socket under a lock.
int listen_unix(const char* path, int backlog) {
  sockaddr_un addr{};
  socklen_t address_size;
  if (idroid_ipc_unix_address(path, &addr, &address_size)) return -1;
  auto bound = [&](int fd) { return idroid_ipc_unix_bind(fd, path) == 0; };
  if (path[0] == '@') {
    int fd = socket_fd(socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0));
    if (fd < 0) return -1;
    if (idroid_ipc_unix_listen(fd, path, backlog)) {
      const int error = errno;
      close(fd);
      errno = error;
      return -1;
    }
    return fd;
  }
  // A socket left by a dead process is in the way; anything else at the path (a
  // file, a socket that answers) stays. A socket that answers gets a second to stop.
  struct stat st;
  auto stale = [&]() {
    if (lstat(path, &st) != 0 || !S_ISSOCK(st.st_mode)) return false;
    // Nonblocking: a listener whose backlog is full answers EAGAIN, and is not stale.
    for (int tries = 0; tries < 20; ++tries) {
      int probe = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
      if (probe < 0) return false;
      const int r = idroid_ipc_unix_connect(probe, path);
      const int err = errno;
      close(probe);
      if (r != 0 && err != EAGAIN && err != EINPROGRESS) return err == ECONNREFUSED;
      usleep(50000);
    }
    return false;
  };
  // The socket it found stale is the one it removes: same device and inode.
  auto still_there = [&]() {
    struct stat now;
    return lstat(path, &now) == 0 && now.st_dev == st.st_dev && now.st_ino == st.st_ino;
  };
  // Processes starting on the same path take turns from the stale check to listen(), so
  // neither removes the socket the other has just made. The lock file stays beside it.
  char lock_path[sizeof addr.sun_path + 8];
  snprintf(lock_path, sizeof lock_path, "%s.lock", path);
  const int lock = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (lock < 0 || flock(lock, LOCK_EX) != 0) {
    const int error = errno;
    if (lock >= 0) close(lock);
    errno = error;
    return -1;
  }
  int fd = socket_fd(socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0));
  bool ok = fd >= 0 && bound(fd);
  if (fd >= 0 && !ok && errno == EADDRINUSE && stale() && still_there() && unlink(path) == 0) ok = bound(fd);
  ok = ok && listen(fd, backlog) == 0;
  const int listen_errno = errno;
  close(lock);  // closing it unlocks
  if (!ok) {
    if (fd >= 0) close(fd);
    errno = listen_errno;
    return -1;
  }
  return fd;
}

}  // namespace idroid::ipc::transport
