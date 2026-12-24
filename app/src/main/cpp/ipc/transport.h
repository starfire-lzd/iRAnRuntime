// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstddef>
#include <sys/types.h>

namespace idroid::ipc::transport {

// Descriptors remain owned by the caller; fork-sensitive callers guard them with
// their endpoint lock and close only their inherited copies in the child.
void close_fd(int& fd);
// Move a socket out of standard-stream slots, consuming the input fd.
int socket_fd(int fd);
bool peer_is_user(int fd, uid_t uid);
bool peer_is_self(int fd);
int listen_unix(const char* path, int backlog = 1);
int accept_link(int listener, bool unix_socket);
bool write_all(int fd, const void* data, size_t size);
bool read_all(int fd, void* data, size_t size);

}  // namespace idroid::ipc::transport
