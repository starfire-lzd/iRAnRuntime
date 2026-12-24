// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdbool.h>

bool runtime_builtin_handles(const char *name);
int runtime_builtin_start(const char *name);
void runtime_builtin_stop(const char *name);
void runtime_builtins_stop(void);
bool runtime_builtins_stopped(void);

void runtime_services_start(void);
void runtime_services_device(bool connected);
