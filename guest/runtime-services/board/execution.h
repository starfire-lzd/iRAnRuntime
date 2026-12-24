// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../../runtime-manager/running-board.h"

typedef struct {
    pid_t target, owner;
    uint32_t generation;
    int token, operation;
} ExecutionGrant;

int runtime_execution_acquire(RBRecord app, pid_t owner, int operation, ExecutionGrant *result);
int runtime_execution_release(ExecutionGrant grant);
