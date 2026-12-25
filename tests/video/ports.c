// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../guest/runtime-services/video/service.h"
#include <assert.h>
#include <pthread.h>
#include <string.h>

static mach_port_t reply;

// Only replace Bootstrap. Delivery and send-once notifications use Darwin Mach.
kern_return_t bootstrap_check_in(mach_port_t bootstrap, const char *name, mach_port_t *port) {
    (void)bootstrap;
    static unsigned next;
    assert(next < VIDEO_PORT_COUNT && !strcmp(name, video_names[next]));
    assert(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, port));
    struct {
        mach_msg_header_t header;
        mach_msg_body_t body;
        mach_msg_port_descriptor_t callback;
        mach_msg_ool_descriptor_t memory;
        uint8_t payload[8192];
    } request = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS_COMPLEX | MACH_MSGH_BITS(MACH_MSG_TYPE_MAKE_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
            .msgh_remote_port = *port,
            .msgh_local_port = reply,
            .msgh_id = 100 + next++,
        },
        .body.msgh_descriptor_count = 2,
        .callback = {.name = reply, .disposition = MACH_MSG_TYPE_MAKE_SEND, .type = MACH_MSG_PORT_DESCRIPTOR},
        .memory = {.address = request.payload, .size = 256, .copy = MACH_MSG_VIRTUAL_COPY, .type = MACH_MSG_OOL_DESCRIPTOR},
        .payload = {1, 2, 3},
    };
    return mach_msg(&request.header, MACH_SEND_MSG, sizeof request, 0, MACH_PORT_NULL, 0, MACH_PORT_NULL);
}

static void *run(void *unused) {
    (void)unused;
    exit(video_run());
}

int main(void) {
    setenv("RUNTIME_TRACE_SERVICES", "1", 1);
    assert(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply));
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, run, NULL));
    for (int i = 0; i < VIDEO_PORT_COUNT; ++i) {
        struct { mach_msg_header_t header; mach_msg_max_trailer_t trailer; } notice;
        assert(!mach_msg(&notice.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof notice, reply, 3000, 0));
        assert(notice.header.msgh_id == MACH_NOTIFY_SEND_ONCE);
    }
    return 0;
}
