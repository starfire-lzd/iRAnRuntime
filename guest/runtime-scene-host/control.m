// SPDX-License-Identifier: GPL-3.0-or-later
#import "control.h"
#import "../runtime-manager/running-board.h"
#import "../ipc/unix.h"
#include <sys/socket.h>
#import "control-protocol.h"

// Only the writer queue touches the live session. Asynchronous completions retain
// their original identity even if a replacement connection reuses the same fd.
static dispatch_queue_t writer;
static dispatch_queue_t catalogWorker;
static NSObject *session;
static int connection = -1;
static NSData *secondary;
static NSString *secondaryBundle;
static BOOL preventIdleSleep, sceneIdleTimerDisabled;

static void sendFrame(uint32_t op, uint32_t request, NSData *payload) {
    RC_ControlFrame frame = {RC_CONTROL_MAGIC, op, request, (uint32_t)payload.length, payload.bytes};
    NSMutableData *bytes = [NSMutableData dataWithLength:rc_size_ControlFrame(&frame)];
    if (!rc_write_ControlFrame(bytes.mutableBytes, bytes.length, &frame) ||
        !runtime_write_all(connection, bytes.bytes, bytes.length))
        shutdown(connection, SHUT_RDWR);
}

static void sendIdleSleep(void) {
    if (!session) return;
    RC_IdleSleepState state = {(preventIdleSleep || sceneIdleTimerDisabled) ? 1 : 0};
    uint8_t bytes[RC_IDLE_SLEEP_STATE_MIN_BYTES];
    size_t length = rc_write_IdleSleepState(bytes, sizeof bytes, &state);
    sendFrame(RC_CONTROL_IDLE_SLEEP, 0, [NSData dataWithBytes:bytes length:length]);
}

void setSceneIdleTimerDisabled(BOOL disabled) {
    if (!writer) return;
    dispatch_async(writer, ^{
        if (sceneIdleTimerDisabled == disabled) return;
        sceneIdleTimerDisabled = disabled;
        sendIdleSleep();
    });
}

static void sendSnapshot(void) {
    if (!session) return;
    NSMutableData *records = [NSMutableData data];
    BOOL visible = NO;
    RBRecord app = {.role = RB_APP};
    for (;;) {
        int error = rb_call(RB_NEXT_APP, &app, MACH_PORT_NULL);
        if (error == ENOENT) break;
        if (error) {
            NSLog(@"RuntimeBoard enumeration failed %d", error);
            shutdown(connection, SHUT_RDWR);
            return;
        }
        if (secondaryBundle && !strcmp(app.bundle, secondaryBundle.UTF8String)) visible = YES;
        RC_ProcessRecord record = {app.pid, app.generation, app.state,
            (uint32_t)strlen(app.bundle), (const uint8_t *)app.bundle};
        uint8_t bytes[RC_PROCESS_RECORD_MIN_BYTES + RB_LAUNCH_PAYLOAD_MAX];
        size_t count = rc_write_ProcessRecord(bytes, sizeof bytes, &record);
        [records appendBytes:bytes length:count];
    }
    if (secondaryBundle && !visible) {
        secondaryBundle = nil;
        secondary = nil;
    }
    sendFrame(RC_CONTROL_SNAPSHOT, 0, records);
    sendFrame(RC_CONTROL_DISPLAY, 0, secondary ?: [NSData data]);
}

static BOOL receiveRequest(int fd, NSObject *owner, SceneOperation operation) {
    uint8_t bytes[RC_CONTROL_HEADER_MIN_BYTES + RC_SECONDARY_SCENE_MIN_BYTES + RB_LAUNCH_PAYLOAD_MAX];
    RC_ControlHeader header;
    if (!runtime_read_all(fd, bytes, RC_CONTROL_HEADER_MIN_BYTES) ||
        !rc_read_ControlHeader(bytes, RC_CONTROL_HEADER_MIN_BYTES, &header) ||
        (header.op != RC_CONTROL_LAUNCH && header.op != RC_CONTROL_TERMINATE && header.op != RC_CONTROL_SECONDARY &&
         header.op != RC_CONTROL_DEVICE && header.op != RC_CONTROL_SHUTDOWN && header.op != RC_CONTROL_CATALOG &&
         header.op != RC_CONTROL_CLOSE_PRIMARY && header.op != RC_CONTROL_REMOVE_TASK) ||
        !header.requestId || (!header.length && header.op != RC_CONTROL_SHUTDOWN && header.op != RC_CONTROL_CATALOG) ||
        (header.op == RC_CONTROL_SHUTDOWN && header.length) ||
        header.length > sizeof bytes - RC_CONTROL_HEADER_MIN_BYTES ||
        !runtime_read_all(fd, bytes + RC_CONTROL_HEADER_MIN_BYTES, header.length)) return NO;
    RC_ControlFrame frame;
    if (!rc_read_ControlFrame(bytes, RC_CONTROL_HEADER_MIN_BYTES + header.length, &frame)) return NO;
    if (frame.op == RC_CONTROL_CATALOG) {
        if (frame.length >= sizeof(((RBRecord *)0)->bundle)) return NO;
        NSString *bundle = [[NSString alloc] initWithBytes:frame.payload length:frame.length encoding:NSUTF8StringEncoding];
        if (!bundle) return NO;
        uint32_t request = frame.requestId;
        dispatch_async(catalogWorker, ^{
            RBRecord record = {.role = RB_HOST};
            memcpy(record.bundle, bundle.UTF8String, [bundle lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
            int error = rb_call(RB_SYNC_CATALOG, &record, MACH_PORT_NULL);
            dispatch_async(writer, ^{
                if (session != owner) return;
                RC_ControlResult result = {error};
                uint8_t output[RC_CONTROL_RESULT_MIN_BYTES];
                size_t length = rc_write_ControlResult(output, sizeof output, &result);
                sendFrame(RC_CONTROL_RESULT, request, [NSData dataWithBytes:output length:length]);
            });
        });
        return YES;
    }
    NSString *op, *bundle;
    NSData *display = nil;
    NSString *target = nil;
    if (frame.op == RC_CONTROL_SHUTDOWN) {
        op = @"shutdown";
        bundle = @"";
    } else if (frame.op == RC_CONTROL_DEVICE) {
        RC_DeviceState state;
        if (frame.length != RC_DEVICE_STATE_MIN_BYTES ||
            !rc_read_DeviceState(frame.payload, frame.length, &state)) return NO;
        op = @"device-state";
        bundle = state.connected ? @"1" : @"0";
    } else if (frame.op == RC_CONTROL_SECONDARY) {
        RC_SecondaryScene scene;
        if (!rc_read_SecondaryScene(frame.payload, frame.length, &scene)) return NO;
        target = [[NSString alloc] initWithBytes:scene.bundle length:scene.bundleLength encoding:NSUTF8StringEncoding];
        if (!target) return NO;
        display = [NSData dataWithBytes:frame.payload length:frame.length];
        op = @"set-secondary";
        bundle = [NSString stringWithFormat:@"%u,%u,%@", scene.width, scene.height, target];
    } else {
        if (frame.length >= RB_LAUNCH_PAYLOAD_MAX) return NO;
        bundle = [[NSString alloc] initWithBytes:frame.payload length:frame.length encoding:NSUTF8StringEncoding];
        if (!bundle) return NO;
        op = frame.op == RC_CONTROL_LAUNCH ? @"launch-app" :
            frame.op == RC_CONTROL_REMOVE_TASK ? @"remove-task" :
            frame.op == RC_CONTROL_CLOSE_PRIMARY ? @"close-primary" : @"terminate-app";
    }
    uint32_t request = frame.requestId;
    dispatch_async(dispatch_get_main_queue(), ^{
        operation(op, bundle, ^(int error) {
            dispatch_async(writer, ^{
                if (!error && display) {
                    secondaryBundle = target.length ? target : nil;
                    secondary = target.length ? display : nil;
                }
                if (session != owner) {
                    if (!error && display) sendSnapshot();
                    return;
                }
                RC_ControlResult result = {error};
                uint8_t output[RC_CONTROL_RESULT_MIN_BYTES];
                size_t length = rc_write_ControlResult(output, sizeof output, &result);
                sendFrame(RC_CONTROL_RESULT, request, [NSData dataWithBytes:output length:length]);
                if (!error) sendSnapshot();
            });
        });
    });
    return YES;
}

void startSceneControl(SceneOperation operation, SceneTermination terminate) {
    catalogWorker = dispatch_queue_create("scene.control.catalog", DISPATCH_QUEUE_SERIAL);
    writer = dispatch_queue_create("scene.control.writer", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    dispatch_async(workers, ^{
        mach_port_t events;
        if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &events)) return;
        RBRecord record = {.role = RB_HOST};
        int error = rb_call(RB_WATCH_APPS, &record, events);
        if (error) NSLog(@"RuntimeBoard watch failed %d", error);
        else dispatch_async(writer, ^{ sendSnapshot(); });
        while (!error && !rb_receive(events, RB_CHANGE, &record, 0)) @autoreleasepool {
            RBRecord changed = record;
            if (changed.role == RB_HOST && changed.state == RB_IDLE_SLEEP_CHANGED) {
                dispatch_async(writer, ^{
                    preventIdleSleep = changed.wait_status != 0;
                    sendIdleSleep();
                });
                continue;
            }
            if (changed.state == RB_TERMINATING) {
                dispatch_async(dispatch_get_main_queue(), ^{ terminate(changed.pid, changed.generation); });
            } else if (changed.state == RB_EXITED) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    operation(@"process-exited", [NSString stringWithFormat:@"%d,%u",
                            changed.pid, changed.generation], ^(int status) { (void)status; });
                });
            }
            dispatch_async(writer, ^{
                if (session && changed.state == RB_EXITED) {
                    RC_ProcessExit exitRecord = {changed.pid, changed.generation, changed.wait_status,
                        (uint32_t)strlen(changed.bundle), (const uint8_t *)changed.bundle};
                    uint8_t data[RC_PROCESS_EXIT_MIN_BYTES + RB_LAUNCH_PAYLOAD_MAX];
                    size_t length = rc_write_ProcessExit(data, sizeof data, &exitRecord);
                    sendFrame(RC_CONTROL_EXIT, 0, [NSData dataWithBytes:data length:length]);
                }
                sendSnapshot();
            });
        }
        mach_port_mod_refs(mach_task_self(), events, MACH_PORT_RIGHT_RECEIVE, -1);
    });
    dispatch_async(workers, ^{
        for (;;) @autoreleasepool {
            int fd = runtime_connect_unix("/private/var/tmp/runtime-control.sock");
            if (fd >= 0) {
                NSObject *owner = [NSObject new];
                dispatch_sync(writer, ^{
                    session = owner;
                    connection = fd;
                    sendIdleSleep();
                    sendSnapshot();
                });
                while (YES) @autoreleasepool {
                    if (!receiveRequest(fd, owner, operation)) break;
                }
                dispatch_sync(writer, ^{
                    session = nil;
                    connection = -1;
                    close(fd);
                });
            }
            usleep(500000);
        }
    });
}
