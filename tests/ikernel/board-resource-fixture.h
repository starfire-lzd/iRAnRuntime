// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../../guest/runtime-manager/resource-policy.h"

static struct runtime_resource_policy last_policy;
static int prefetches, prefetch_error;
int runtime_prefetch(pid_t pid) { (void)pid; ++prefetches; return prefetch_error; }
int runtime_background_mode(pid_t pid, const char *mode) { (void)pid; (void)mode; return 0; }
int runtime_resource_get(int32_t pid, struct runtime_resource_policy *policy) {
    *policy = (struct runtime_resource_policy){.start_abstime = (uint64_t)pid, .version = 1};
    return 0;
}
int runtime_resource_set(int32_t pid, const struct runtime_resource_policy *policy) {
    assert(policy->start_abstime == (uint64_t)pid);
    last_policy = *policy;
    return 0;
}
