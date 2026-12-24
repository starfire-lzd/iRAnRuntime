// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../../app/src/main/cpp/kernel/hostlink/protocol.h"
#include "../ipc/unix.h"
#include <arpa/inet.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// The socket queue owns the connection; UIKit state and callbacks belong to main.
static NSString *runtimePanelForeground;
static BOOL runtimePanelStarted;

static void runtimePanelMain(dispatch_block_t block) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static void runtimePanelStart(void (^touch)(uint32_t, uint32_t, float, float),
                              dispatch_block_t disconnected) {
    if (runtimePanelStarted) return;
    const char *value = getenv("IOSRUNTIME_PANEL_PORT");
    int port = value ? atoi(value) : 0;
    runtimePanelStarted = YES;
    dispatch_queue_t queue = dispatch_queue_create("dev.iosruntime.panel-touch", DISPATCH_QUEUE_SERIAL);
    dispatch_async(queue, ^{
        for (;;) {
            int fd;
            if (port > 0) {
                fd = socket(AF_INET, SOCK_STREAM, 0);
                int noSignal = 1;
                if (fd >= 0) setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof noSignal);
                struct sockaddr_in address = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
                address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
                    close(fd);
                    fd = -1;
                }
            } else fd = runtime_connect_unix("/private/var/tmp/hl-panel");
            if (fd >= 0) {
                HL_PanelControl control = { .magic = HL_NO_PICTURES_MAGIC, .version = 2, .reserved0 = 1 };
                uint8_t subscription[HL_PANEL_CONTROL_MIN_BYTES];
                hl_write_PanelControl(subscription, sizeof subscription, &control);
                if (runtime_write_all(fd, subscription, sizeof subscription)) {
                    uint8_t header[HL_PANEL_OUTPUT_MIN_BYTES];
                    while (runtime_read_all(fd, header, sizeof header)) {
                        HL_PanelOutput output;
                        if (!hl_read_PanelOutput(header, sizeof header, &output)) break;
                        if (output.magic == HL_TOUCH_MAGIC) {
                            uint8_t packet[HL_PANEL_TOUCH_MIN_BYTES];
                            memcpy(packet, header, sizeof header);
                            if (!runtime_read_all(fd, packet + sizeof header, sizeof packet - sizeof header)) break;
                            HL_PanelTouch event;
                            if (!hl_read_PanelTouch(packet, sizeof packet, &event)) break;
                            if (event.finger < 5 && event.phase <= 3)
                                runtimePanelMain(^{ touch(event.phase, event.finger, event.x, event.y); });
                        } else if (output.magic == HL_PANEL_FOREGROUND_MAGIC) {
                            NSMutableData *data = [NSMutableData dataWithBytes:header length:sizeof header];
                            [data increaseLengthBy:output.width];
                            if (!runtime_read_all(fd, (uint8_t *)data.mutableBytes + sizeof header, output.width)) break;
                            HL_PanelForeground foreground;
                            if (!hl_read_PanelForeground(data.bytes, data.length, &foreground)) break;
                            NSString *bundle = [[NSString alloc] initWithBytes:foreground.bundle length:foreground.length encoding:NSUTF8StringEncoding];
                            runtimePanelMain(^{
                                if (![runtimePanelForeground isEqualToString:bundle]) disconnected();
                                runtimePanelForeground = bundle;
                            });
                        } else if (output.magic == HL_FRAME_MAGIC || output.magic == HL_CURSOR_IMAGE_MAGIC || output.magic == HL_TEXT_MAGIC) {
                            size_t remaining = output.magic == HL_TEXT_MAGIC ? output.width : (size_t)output.width * output.height * 4;
                            uint8_t discard[4096];
                            while (remaining) {
                                size_t count = MIN(remaining, sizeof discard);
                                if (!runtime_read_all(fd, discard, count)) break;
                                remaining -= count;
                            }
                            if (remaining) break;
                        }
                    }
                }
            }
            if (fd >= 0) close(fd);
            runtimePanelMain(^{ runtimePanelForeground = nil; disconnected(); });
            // Only retry disconnected transport; input delivery never polls.
            usleep(250000);
        }
    });
}
