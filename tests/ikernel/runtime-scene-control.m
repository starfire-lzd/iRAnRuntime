// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-manager/running-board.h"
static int test_rb_call(int op, RBRecord *record, mach_port_t events) {
    (void)record; (void)events;
    return op == RB_NEXT_APP ? ENOENT : 0;
}
#define rb_call test_rb_call
#import "../../guest/runtime-scene-host/control.m"
#undef rb_call
#include <assert.h>

static void testRequest(uint32_t command, NSData *payload, NSString *expectedOp, NSString *expectedBundle) {
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    struct timeval timeout = {.tv_sec = 2};
    setsockopt(sockets[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    NSObject *owner = [NSObject new];
    session = owner;
    connection = sockets[0];
    RC_ControlFrame request = {RC_CONTROL_MAGIC, command, 23, (uint32_t)payload.length, payload.bytes};
    NSMutableData *packet = [NSMutableData dataWithLength:rc_size_ControlFrame(&request)];
    assert(rc_write_ControlFrame(packet.mutableBytes, packet.length, &request));
    assert(runtime_write_all(sockets[1], packet.bytes, packet.length));
    __block BOOL called = NO;
    BOOL valid = receiveRequest(sockets[0], owner, ^(NSString *op, NSString *bundle, void (^completion)(int)) {
        assert([op isEqualToString:expectedOp]);
        assert([bundle isEqualToString:expectedBundle]);
        called = YES;
        completion(0);
    });
    assert(valid == (expectedOp != nil));
    if (valid) {
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1];
        while (!called && deadline.timeIntervalSinceNow > 0)
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        assert(called);
        dispatch_sync(writer, ^{});
        uint8_t bytes[RC_CONTROL_HEADER_MIN_BYTES];
        RC_ControlHeader header;
        assert(runtime_read_all(sockets[1], bytes, sizeof bytes));
        assert(rc_read_ControlHeader(bytes, sizeof bytes, &header));
        assert(header.op == RC_CONTROL_RESULT && header.requestId == 23);
        assert(header.length == RC_CONTROL_RESULT_MIN_BYTES);
        uint8_t resultBytes[RC_CONTROL_RESULT_MIN_BYTES];
        RC_ControlResult result;
        assert(runtime_read_all(sockets[1], resultBytes, sizeof resultBytes));
        assert(rc_read_ControlResult(resultBytes, sizeof resultBytes, &result) && result.error == 0);
        assert(runtime_read_all(sockets[1], bytes, sizeof bytes));
        assert(rc_read_ControlHeader(bytes, sizeof bytes, &header));
        assert(header.op == RC_CONTROL_SNAPSHOT && header.length == 0);
    }
    session = nil;
    connection = -1;
    close(sockets[0]);
    close(sockets[1]);
}

static void testIdleSources(void) {
    int sockets[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    session = [NSObject new];
    connection = sockets[0];
    setSceneIdleTimerDisabled(YES);
    dispatch_sync(writer, ^{ preventIdleSleep = YES; });
    setSceneIdleTimerDisabled(NO);
    dispatch_sync(writer, ^{ preventIdleSleep = NO; sendIdleSleep(); });
    for (int i = 0; i < 3; ++i) {
        uint8_t bytes[RC_CONTROL_HEADER_MIN_BYTES + RC_IDLE_SLEEP_STATE_MIN_BYTES];
        assert(recv(sockets[1], bytes, sizeof bytes, MSG_DONTWAIT) == sizeof bytes);
        RC_ControlFrame frame;
        RC_IdleSleepState state;
        assert(rc_read_ControlFrame(bytes, sizeof bytes, &frame));
        assert(frame.op == RC_CONTROL_IDLE_SLEEP && frame.requestId == 0);
        assert(rc_read_IdleSleepState(frame.payload, frame.length, &state));
        assert(state.enabled == (i != 2));
    }
    close(sockets[0]);
    close(sockets[1]);
    session = nil;
    connection = -1;
}

int main(void) {
    @autoreleasepool {
        writer = dispatch_queue_create("scene.control.test", DISPATCH_QUEUE_SERIAL);
        testIdleSources();
        testRequest(RC_CONTROL_LAUNCH, [@"first.app" dataUsingEncoding:NSUTF8StringEncoding], @"launch-app", @"first.app");
        testRequest(RC_CONTROL_LAUNCH, [@"second.app" dataUsingEncoding:NSUTF8StringEncoding], @"launch-app", @"second.app");
        uint8_t connected = 1, disconnected = 0, invalid = 2;
        testRequest(RC_CONTROL_DEVICE, [NSData dataWithBytes:&connected length:1], @"device-state", @"1");
        testRequest(RC_CONTROL_DEVICE, [NSData dataWithBytes:&disconnected length:1], @"device-state", @"0");
        testRequest(RC_CONTROL_DEVICE, [NSData dataWithBytes:&invalid length:1], nil, nil);
        testRequest(RC_CONTROL_REMOVE_TASK, [@"second.app" dataUsingEncoding:NSUTF8StringEncoding], @"remove-task", @"second.app");
        testRequest(RC_CONTROL_CLOSE_PRIMARY, [@"first.app" dataUsingEncoding:NSUTF8StringEncoding], @"close-primary", @"first.app");
        testRequest(RC_CONTROL_SHUTDOWN, [NSData data], @"shutdown", @"");
    }
    return 0;
}
