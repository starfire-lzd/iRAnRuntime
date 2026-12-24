// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <stddef.h>
#include <sys/socket.h>

#ifdef __cplusplus
extern "C" {
#endif

// The caller owns the control buffer and the descriptors attached for sending.
int idroid_ipc_fds_attach(struct msghdr *message, void *control,
                          size_t capacity, const int *fds, size_t count);
// Returns the received count, transfers up to capacity descriptors and closes the rest.
// Consume each received message only once, including on truncated or rejected packets.
size_t idroid_ipc_fds_take(struct msghdr *message, int *fds, size_t capacity);
void idroid_ipc_fds_close(struct msghdr *message);
// Borrows the sole descriptor without changing ownership of the received message.
int idroid_ipc_fds_single(struct msghdr *message, int *fd);

#ifdef __cplusplus
}
#endif
