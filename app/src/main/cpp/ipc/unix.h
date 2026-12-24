// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stddef.h>
#include <sys/socket.h>
#include <sys/un.h>

#ifdef __cplusplus
extern "C" {
#endif

// A leading '@' names a Linux abstract socket. Other names are filesystem paths.
// The caller owns the descriptor; these functions never close it or unlink a path.
int idroid_ipc_unix_address(const char *path, struct sockaddr_un *address, socklen_t *length);
int idroid_ipc_unix_bind(int fd, const char *path);
int idroid_ipc_unix_connect(int fd, const char *path);
int idroid_ipc_unix_listen(int fd, const char *path, int backlog);

#ifdef __cplusplus
}
#endif
