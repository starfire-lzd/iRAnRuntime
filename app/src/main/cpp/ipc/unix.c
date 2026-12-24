// SPDX-License-Identifier: GPL-3.0-or-later
#include "unix.h"
#include <errno.h>
#include <string.h>

int idroid_ipc_unix_address(const char *path, struct sockaddr_un *address,
                                         socklen_t *length) {
    if (!path || !*path || !address || !length) { errno = EINVAL; return -1; }
    const size_t size = strlen(path);
    if (size >= sizeof address->sun_path) { errno = ENAMETOOLONG; return -1; }
    memset(address, 0, sizeof *address);
    address->sun_family = AF_UNIX;
    memcpy(address->sun_path, path, size);
    if (path[0] == '@') address->sun_path[0] = 0;
    *length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + size + (path[0] != '@'));
    return 0;
}

int idroid_ipc_unix_bind(int fd, const char *path) {
    struct sockaddr_un address;
    socklen_t length;
    if (idroid_ipc_unix_address(path, &address, &length)) return -1;
    return bind(fd, (const struct sockaddr *)&address, length);
}

int idroid_ipc_unix_connect(int fd, const char *path) {
    struct sockaddr_un address;
    socklen_t length;
    if (idroid_ipc_unix_address(path, &address, &length)) return -1;
    return connect(fd, (const struct sockaddr *)&address, length);
}

int idroid_ipc_unix_listen(int fd, const char *path, int backlog) {
    if (idroid_ipc_unix_bind(fd, path)) return -1;
    return listen(fd, backlog);
}
