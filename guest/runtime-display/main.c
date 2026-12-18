// SPDX-License-Identifier: GPL-3.0-or-later
#include <mach/mach.h>
#include <mach/mig_errors.h>
#include <mach/ndr.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern kern_return_t bootstrap_check_in(mach_port_t, const char *, mach_port_t *);

static const char service_name[] = "com.apple.backboard.display.services";
enum { GET_MAIN_SCREEN_INFO = 6001013 };

typedef struct {
    float width;
    float height;
    float scale;
    float rotation;
} Screen;

// Wire layout used by BackBoardServices __BKSDisplayGetMainScreenInfo on 24B156.
// GSSetMainScreenInfo converts pixels to points using the reported scale.
typedef struct {
    mach_msg_header_t header;
    NDR_record_t ndr;
    kern_return_t status;
    Screen screen;
    uint32_t flags[2];
} Reply;

_Static_assert(offsetof(Reply, status) == 32 && offsetof(Reply, screen) == 36 &&
               offsetof(Reply, flags) == 52 && sizeof(Reply) == 60,
               "BKS main screen info reply layout");

static float dimension(const char *name, float fallback) {
    const char *value = getenv(name);
    if (!value)
        return fallback;
    char *end;
    float number = strtof(value, &end);
    if (end == value || *end || !isfinite(number) || number <= 0) {
        fprintf(stderr, "runtime-display: invalid %s\n", name);
        exit(2);
    }
    return number;
}

static void respond(mach_msg_header_t *request, Screen screen) {
    if (MACH_PORT_VALID(request->msgh_remote_port) &&
        MACH_MSGH_BITS_REMOTE(request->msgh_bits) == MACH_MSG_TYPE_MOVE_SEND_ONCE) {
        Reply reply = {
            .header = {
                .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
                .msgh_size = sizeof(Reply),
                .msgh_remote_port = request->msgh_remote_port,
                .msgh_id = (mach_msg_id_t)((uint32_t)request->msgh_id + 100),
            },
            .ndr = NDR_record,
        };
        if (request->msgh_id != GET_MAIN_SCREEN_INFO)
            reply.status = MIG_BAD_ID;
        else if (request->msgh_size != sizeof(*request) ||
                 (request->msgh_bits & MACH_MSGH_BITS_COMPLEX))
            reply.status = MIG_BAD_ARGUMENTS;
        else
            reply.screen = screen;
        if (reply.status)
            reply.header.msgh_size = offsetof(Reply, screen);
        kern_return_t result = mach_msg(&reply.header, MACH_SEND_MSG,
                                       reply.header.msgh_size, 0, MACH_PORT_NULL,
                                       MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (result == MACH_MSG_SUCCESS)
            request->msgh_remote_port = MACH_PORT_NULL;
        fprintf(stderr, "runtime-display: request=%d reply=%d result=%#x\n",
                request->msgh_id, reply.status, result);
    }
    mach_msg_destroy(request);
}

int main(int argc, char **argv) {
    if (argc != 2 || strcmp(argv[1], service_name) != 0) {
        fprintf(stderr, "usage: runtime-display %s\n", service_name);
        return 2;
    }
    Screen screen = {
        .width = dimension("IOSRUNTIME_DISPLAY_WIDTH", 1170),
        .height = dimension("IOSRUNTIME_DISPLAY_HEIGHT", 2532),
        .scale = dimension("IOSRUNTIME_DISPLAY_SCALE", 3),
    };
    mach_port_t bootstrap = MACH_PORT_NULL;
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t result = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap);
    if (result == KERN_SUCCESS)
        result = bootstrap_check_in(bootstrap, service_name, &port);
    if (result != KERN_SUCCESS) {
        fprintf(stderr, "runtime-display: bootstrap_check_in: %#x\n", result);
        return 1;
    }

    fprintf(stderr, "runtime-display: %s %.0fx%.0f scale %.2f\n",
            service_name, screen.width, screen.height, screen.scale);
    union {
        mach_msg_header_t header;
        uint8_t bytes[1024];
    } request;
    for (;;) {
        result = mach_msg(&request.header, MACH_RCV_MSG, 0, sizeof(request),
                          port, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (result == MACH_MSG_SUCCESS)
            respond(&request.header, screen);
        else if (result != MACH_RCV_TOO_LARGE && result != MACH_RCV_INTERRUPTED) {
            fprintf(stderr, "runtime-display: mach receive: %#x\n", result);
            return 1;
        }
    }
}
