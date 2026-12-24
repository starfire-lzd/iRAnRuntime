// SPDX-License-Identifier: GPL-3.0-or-later
#include "descriptor.h"
#include <errno.h>
#include <string.h>
#include <unistd.h>

// The caller owns the control buffer and the descriptors attached for sending.
int idroid_ipc_fds_attach(struct msghdr *message, void *control,
                                      size_t capacity, const int *fds, size_t count) {
    if (!count) {
        message->msg_control = NULL;
        message->msg_controllen = 0;
        return 0;
    }
    size_t bytes = count * sizeof(int);
    if (capacity < CMSG_SPACE(bytes)) {
        errno = EMSGSIZE;
        return -1;
    }
    memset(control, 0, CMSG_SPACE(bytes));
    message->msg_control = control;
    message->msg_controllen = CMSG_SPACE(bytes);
    struct cmsghdr *header = CMSG_FIRSTHDR(message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(bytes);
    memcpy(CMSG_DATA(header), fds, bytes);
    return 0;
}

// Returns the received count; transfers up to capacity descriptors and closes the rest.
// Consume each received message only once, including on truncated or rejected packets.
size_t idroid_ipc_fds_take(struct msghdr *message, int *fds, size_t capacity) {
    size_t count = 0;
    for (struct cmsghdr *header = CMSG_FIRSTHDR(message); header;
         header = CMSG_NXTHDR(message, header)) {
        if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS) continue;
        size_t bytes = header->cmsg_len - CMSG_LEN(0);
        for (size_t offset = 0; offset + sizeof(int) <= bytes; offset += sizeof(int)) {
            int fd;
            memcpy(&fd, (const unsigned char *)CMSG_DATA(header) + offset, sizeof fd);
            if (count < capacity) fds[count] = fd;
            else close(fd);
            ++count;
        }
    }
    return count;
}

void idroid_ipc_fds_close(struct msghdr *message) {
    (void)idroid_ipc_fds_take(message, NULL, 0);
}

// Borrows the sole descriptor without changing ownership of the received message.
int idroid_ipc_fds_single(struct msghdr *message, int *fd) {
    struct cmsghdr *header = CMSG_FIRSTHDR(message);
    if (!header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS ||
        header->cmsg_len != CMSG_LEN(sizeof(int)) || CMSG_NXTHDR(message, header))
        return 0;
    memcpy(fd, CMSG_DATA(header), sizeof *fd);
    return 1;
}
