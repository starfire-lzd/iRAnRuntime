// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <mach/mach.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

extern kern_return_t bootstrap_check_in(mach_port_t, const char *, mach_port_t *);

static const char *const video_names[] = {
    "com.apple.coremedia.videocodecd.compressionsession",
    "com.apple.coremedia.videocodecd.decompressionsession.xpc",
    "com.apple.coremedia.videocodecd.decompressionsession",
};
enum { VIDEO_PORT_COUNT = sizeof(video_names) / sizeof(video_names[0]) };

static void video_trace(const char *name, const mach_msg_header_t *message) {
    const uint8_t *cursor = (const uint8_t *)(message + 1);
    const uint8_t *end = (const uint8_t *)message + message->msgh_size;
    fprintf(stderr, "RuntimeVideo %s id=%d size=%u bits=%#x reply=%u\n",
            name, message->msgh_id, message->msgh_size, message->msgh_bits, message->msgh_remote_port);
    if (message->msgh_bits & MACH_MSGH_BITS_COMPLEX) {
        if (end - cursor < (ptrdiff_t)sizeof(mach_msg_body_t)) return;
        unsigned count = ((const mach_msg_body_t *)cursor)->msgh_descriptor_count;
        cursor += sizeof(mach_msg_body_t);
        for (unsigned i = 0; i < count; ++i) {
            if (end - cursor < (ptrdiff_t)sizeof(mach_msg_type_descriptor_t)) return;
            unsigned type = ((const mach_msg_type_descriptor_t *)cursor)->type;
            if (type == MACH_MSG_PORT_DESCRIPTOR) {
                const mach_msg_port_descriptor_t *port = (const void *)cursor;
                fprintf(stderr, "RuntimeVideo desc=%u port=%u disposition=%u\n", i, port->name, port->disposition);
                cursor += sizeof(*port);
            } else if (type == MACH_MSG_OOL_DESCRIPTOR || type == MACH_MSG_OOL_VOLATILE_DESCRIPTOR) {
                const mach_msg_ool_descriptor_t *data = (const void *)cursor;
                if (end - cursor < (ptrdiff_t)sizeof(*data)) return;
                fprintf(stderr, "RuntimeVideo desc=%u ool=%u copy=%u\n", i, data->size, data->copy);
                cursor += sizeof(*data);
            } else if (type == MACH_MSG_OOL_PORTS_DESCRIPTOR) {
                const mach_msg_ool_ports_descriptor_t *ports = (const void *)cursor;
                if (end - cursor < (ptrdiff_t)sizeof(*ports)) return;
                fprintf(stderr, "RuntimeVideo desc=%u ports=%u disposition=%u\n", i, ports->count, ports->disposition);
                cursor += sizeof(*ports);
            } else {
                fprintf(stderr, "RuntimeVideo desc=%u type=%u\n", i, type);
                return;
            }
        }
    }
    fprintf(stderr, "RuntimeVideo inline=%td prefix=", end - cursor);
    for (int i = 0; i < 64 && cursor < end; ++i) fprintf(stderr, "%02x", *cursor++);
    fputc('\n', stderr);
}

static int video_run(void) {
    mach_port_t bootstrap, set, ports[VIDEO_PORT_COUNT];
    kern_return_t status = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap);
    if (!status) status = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_PORT_SET, &set);
    for (unsigned i = 0; !status && i < VIDEO_PORT_COUNT; ++i) {
        status = bootstrap_check_in(bootstrap, video_names[i], &ports[i]);
        if (!status) status = mach_port_move_member(mach_task_self(), ports[i], set);
        fprintf(stderr, "RuntimeVideo pid=%d check-in %s status=%#x\n", getpid(), video_names[i], status);
    }
    if (status) return 1;
    const int trace = getenv("RUNTIME_TRACE_SERVICES") != NULL;
    mach_msg_size_t capacity = 4096;
    mach_msg_header_t *message = malloc(capacity);
    while (message) {
        status = mach_msg(message, MACH_RCV_MSG | MACH_RCV_LARGE, 0, capacity, set,
                          MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
        if (status == MACH_RCV_INTERRUPTED) continue;
        if (status == MACH_RCV_TOO_LARGE) {
            capacity = message->msgh_size + MAX_TRAILER_SIZE;
            free(message);
            message = malloc(capacity);
            continue;
        }
        if (status) break;
        for (unsigned i = 0; i < VIDEO_PORT_COUNT; ++i) {
            if (message->msgh_local_port != ports[i]) continue;
            if (trace) video_trace(video_names[i], message);
            break;
        }
        // Release the reply right and transferred descriptors for unknown requests.
        mach_msg_destroy(message);
    }
    free(message);
    fprintf(stderr, "RuntimeVideo receive status=%#x\n", status);
    return 1;
}
