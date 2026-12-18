// SPDX-License-Identifier: GPL-3.0-or-later
#include <mach/mach.h>
#include <mach/ndr.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern kern_return_t bootstrap_look_up(mach_port_t, const char *, mach_port_t *);

struct reply {
    mach_msg_header_t header;
    NDR_record_t ndr;
    kern_return_t status;
    float width, height, scale, rotation;
    unsigned flags[2];
    mach_msg_max_trailer_t trailer;
};

int main(void) {
    mach_port_t bootstrap = MACH_PORT_NULL, service = MACH_PORT_NULL, port = MACH_PORT_NULL;
    kern_return_t kr = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "bootstrap port: %#x\n", kr);
        return 1;
    }
    kr = bootstrap_look_up(bootstrap, "com.apple.backboard.display.services", &service);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "lookup: %#x\n", kr);
        return 1;
    }
    kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "reply port: %#x\n", kr);
        return 1;
    }
    struct reply message = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
            .msgh_remote_port = service,
            .msgh_local_port = port,
            .msgh_size = sizeof(mach_msg_header_t),
            .msgh_id = 6001013,
        },
    };
    kr = mach_msg(&message.header, MACH_SEND_MSG | MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                  sizeof(mach_msg_header_t), sizeof(message), port, 5000, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "screen query: %#x\n", kr);
        return 1;
    }
    const char *width = getenv("IOSRUNTIME_DISPLAY_WIDTH");
    const char *height = getenv("IOSRUNTIME_DISPLAY_HEIGHT");
    const char *scale = getenv("IOSRUNTIME_DISPLAY_SCALE");
    const char *home = getenv("HOME");
    if (!width || !height || !scale || !home ||
        strcmp(home, "/private/var/tmp/display-host-home")) {
        fprintf(stderr, "display metrics or guest HOME missing\n");
        return 1;
    }
    if (message.header.msgh_id != 6001113 || message.header.msgh_size != 60 ||
        message.status || message.width != strtof(width, NULL) ||
        message.height != strtof(height, NULL) || message.scale != strtof(scale, NULL) ||
        message.rotation || message.flags[0] || message.flags[1]) {
        fprintf(stderr, "unexpected reply: id=%d size=%u status=%d\n",
                message.header.msgh_id, message.header.msgh_size, message.status);
        return 1;
    }
    printf("BKS display probe: PASS %.0fx%.0f scale %.3f HOME=%s\n",
           message.width, message.height, message.scale, home);
    return 0;
}
