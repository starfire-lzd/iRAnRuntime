// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdbool.h>

void runtime_device_watch(void (*changed)(bool connected));
