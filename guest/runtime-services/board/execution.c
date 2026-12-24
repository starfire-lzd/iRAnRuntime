// SPDX-License-Identifier: GPL-3.0-or-later
#include "execution.h"
#include <stdatomic.h>
#include <limits.h>

// Location and native RBS requests run on separate service queues in RuntimeServices.
static atomic_uint nextToken;

int runtime_execution_release(ExecutionGrant grant) {
    RBRecord app = {.role = grant.operation == RB_IDLE_GRANT ? RB_HOST : RB_APP, .pid = grant.target, .generation = grant.generation,
                    .state = grant.owner, .wait_status = grant.token};
    int error = rb_call(RB_REVOKE, &app, 0);
    return error == ESRCH || error == ESTALE || error == ENOENT ? 0 : error;
}

int runtime_execution_acquire(RBRecord app, pid_t owner, int operation, ExecutionGrant *result) {
    unsigned token = atomic_load(&nextToken);
    do {
        if (token >= INT_MAX) return EOVERFLOW;
    } while (!atomic_compare_exchange_weak(&nextToken, &token, token + 1));
    ExecutionGrant grant = {app.pid, owner, app.generation, (int)token + 1, operation};
    app.state = owner;
    app.wait_status = grant.token;
    int error = rb_call(operation, &app, 0);
    if (error) {
        // A lost reply can leave a live grant in PID 1.
        if (error == ETIMEDOUT || error == EIO) runtime_execution_release(grant);
        return error;
    }
    *result = grant;
    return 0;
}
