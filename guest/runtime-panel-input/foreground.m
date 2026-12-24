// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import "../ipc/unix.h"
#import "../../app/src/main/cpp/kernel/hostlink/protocol.h"
#import "foreground.h"

void publishForeground(NSString *bundle) {
    static dispatch_queue_t updates;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ updates = dispatch_queue_create("scene.foreground", DISPATCH_QUEUE_SERIAL); });
    dispatch_async(updates, ^{
        NSData *name = [bundle dataUsingEncoding:NSUTF8StringEncoding];
        HL_ForegroundInput input = {HL_PANEL_FOREGROUND_MAGIC, (uint32_t)name.length, 0, 0, 0, name.bytes};
        uint8_t bytes[HL_FOREGROUND_INPUT_MIN_BYTES + 512];
        size_t size = hl_write_ForegroundInput(bytes, sizeof bytes, &input);
        if (!size) return;
        int fd = runtime_connect_unix("/private/var/tmp/hl-panel");
        if (fd < 0) return;
        runtime_write_all(fd, bytes, size);
        close(fd);
    });
}
