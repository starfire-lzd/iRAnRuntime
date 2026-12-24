// SPDX-License-Identifier: GPL-3.0-or-later
#include "device.h"
#include "../runtime-manager/running-board.h"
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>

void runtime_device_watch(void (*changed)(bool)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        mach_port_t events;
        RBRecord snapshot = {0};
        if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &events) ||
            rb_call(RB_WATCH_DEVICE, &snapshot, events)) {
            fputs("RuntimeServices device subscription failed\n", stderr);
            exit(EXIT_FAILURE);
        }
        do {
            fprintf(stderr, "RuntimeServices device connected=%d\n", snapshot.state);
            changed(snapshot.state != 0);
        } while (!rb_receive(events, RB_CHANGE, &snapshot, 0));
        mach_port_mod_refs(mach_task_self(), events, MACH_PORT_RIGHT_RECEIVE, -1);
        exit(EXIT_FAILURE);
    });
}
