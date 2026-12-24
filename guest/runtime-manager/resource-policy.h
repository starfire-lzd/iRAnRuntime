// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>

/* proc_info(0x5250, pid, GET/SET, 0, &policy, sizeof policy).
 * SET replaces the complete policy; start_abstime must match GET's identity.
 * Times use CLOCK_MONOTONIC nanoseconds. Protection expires without another SET.
 * CPU minimum guarantees are unsupported (must be zero). cpu_max_percent is
 * 0 (unlimited) or 1..100 percent of one CPU, shared by all process threads.
 * Sampling allows a 100 ms burst; suspension uses pid_suspend.
 */
enum {
    RUNTIME_RESOURCE_CALL = 0x5250,
    RUNTIME_RESOURCE_GET = 0,
    RUNTIME_RESOURCE_SET = 1,
    RUNTIME_RESOURCE_VERSION = 1,
    RUNTIME_RESOURCE_MANAGED = 1u << 0,
    RUNTIME_RESOURCE_GPU_ALLOWED = 1u << 1,
};
struct runtime_resource_policy {
    uint32_t version;
    uint32_t flags;
    uint64_t start_abstime;
    int32_t memory_priority; /* 0..100; lower priorities are reclaimed first */
    uint32_t cpu_min_percent;
    uint32_t cpu_max_percent;
    uint32_t reserved;
    uint64_t protect_until_ns; /* at most 30 seconds from now; never blocks SIGKILL */
};
#ifdef __cplusplus
extern "C" {
#endif
/* Guest wrappers return 0 on success, -1 with errno on failure. */
int runtime_resource_get(int32_t pid, struct runtime_resource_policy *policy);
int runtime_resource_set(int32_t pid, const struct runtime_resource_policy *policy);
#ifdef __cplusplus
}
#endif
