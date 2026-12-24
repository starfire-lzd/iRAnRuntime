// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

int runtime_connect_unix(const char *path);
// Returns 1 only when every byte was transferred; EOF and errors return 0.
int runtime_read_all(int fd, void *buffer, size_t length);
int runtime_write_all(int fd, const void *buffer, size_t length);

#ifdef __cplusplus
}
#endif
