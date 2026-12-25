// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import "../../guest/xpc/listener.h"
#import "../../guest/runtime-manager/running-board.h"
#include <assert.h>

@interface FakeListener : NSObject
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) RuntimeXpcCallbacks callbacks;
@property(nonatomic) void *peer;
@property(nonatomic) BOOL stopped;
@end
@implementation FakeListener
@end
static NSMutableArray<FakeListener *> *listeners;
static NSMutableArray<dispatch_block_t> *timeouts;
static unsigned opens, closes, boardLoads, extensionLoads;
static dispatch_queue_t timeoutQueue;

static RuntimeXpcListener *testListenerStart(const char *name, const char *label,
        const RuntimeXpcCallbacks *callbacks, void *context, int *error) {
    (void)context;
    assert(!strcmp(name, "com.apple.runningboard"));
    FakeListener *value = [FakeListener new];
    value.queue = dispatch_queue_create(label, DISPATCH_QUEUE_SERIAL);
    value.callbacks = *callbacks;
    [listeners addObject:value];
    opens++;
    *error = 0;
    return (__bridge void *)value;
}
static dispatch_queue_t testListenerQueue(RuntimeXpcListener *listener) {
    return ((__bridge FakeListener *)listener).queue;
}
static void testListenerStop(RuntimeXpcListener *listener) {
    FakeListener *value = (__bridge FakeListener *)listener;
    assert(!value.stopped);
    value.stopped = YES;
    dispatch_sync(value.queue, ^{
        if (value.peer) { value.callbacks.close(value.peer); value.peer = NULL; }
    });
    closes++;
}
static void *testDlopen(const char *path, int flags) {
    (void)flags;
    if (strstr(path, "RunningBoardServices.framework/")) boardLoads++;
    else if (strstr(path, "ExtensionFoundation.framework/")) extensionLoads++;
    else return NULL;
    return (void *)1;
}
static int testRBCall(int op, RBRecord *record, mach_port_t events) { (void)op; (void)record; (void)events; return 0; }
static kern_return_t testMachMsg(mach_msg_header_t *header, mach_msg_option_t options,
        mach_msg_size_t sendSize, mach_msg_size_t receiveSize, mach_port_name_t receiveName,
        mach_msg_timeout_t timeout, mach_port_name_t notify) {
    (void)header; (void)options; (void)sendSize; (void)receiveSize; (void)receiveName; (void)timeout; (void)notify;
    return KERN_SUCCESS;
}
static void testAfter(dispatch_time_t when, dispatch_queue_t queue, dispatch_block_t block) {
    (void)when; timeoutQueue = queue; [timeouts addObject:block];
}
@interface FakeAuditToken : NSObject
+ (id)tokenFromXPCConnection:(xpc_connection_t)peer;
- (pid_t)pid;
@end
@implementation FakeAuditToken
+ (id)tokenFromXPCConnection:(xpc_connection_t)peer { (void)peer; return [self new]; }
- (pid_t)pid { return 10; }
@end
@interface FakeDomainAttribute : NSObject
@property(nonatomic, copy) NSString *domain;
@property(nonatomic, copy) NSString *name;
@end
@implementation FakeDomainAttribute
@end

static Class testClassFromString(NSString *name) {
    if ([name isEqual:@"RBSDomainAttribute"]) return FakeDomainAttribute.class;
    return [name isEqual:@"BSAuditToken"] ? FakeAuditToken.class : NSClassFromString(name);
}
#define runtime_xpc_listener_start testListenerStart
#define runtime_xpc_listener_stop testListenerStop
#define runtime_xpc_listener_queue testListenerQueue
#define dlopen testDlopen
#define rb_endpoint_query(port, record) ENOENT
#define rb_call testRBCall
#define mach_msg testMachMsg
#define dispatch_after testAfter
#define NSClassFromString testClassFromString
#include "../../guest/runtime-services/board/execution.c"
#import "../../guest/runtime-services/board/service.m"
#undef runtime_xpc_listener_start
#undef runtime_xpc_listener_stop
#undef runtime_xpc_listener_queue
#undef dlopen
#undef rb_call
#undef mach_msg
#undef dispatch_after
#undef NSClassFromString

int main(void) {
    @autoreleasepool {
        FakeDomainAttribute *attribute = [FakeDomainAttribute new];
        attribute.domain = @"com.apple.browserenginekit";
        attribute.name = @"Foreground";
        assert(executionPolicy(@[attribute]) == 0);
        attribute.name = @"Background";
        assert(executionPolicy(@[attribute]) == RB_EXTENSION);
        attribute.name = @"Suspended";
        assert(executionPolicy(@[attribute]) == 0);
        attribute.domain = @"com.apple.extensionkit";
        attribute.name = @"HandleMessage";
        assert(executionPolicy(@[attribute]) == RB_EXTENSION);

        listeners = [NSMutableArray array];
        timeouts = [NSMutableArray array];
        assert(runtime_board_start() == 0 && opens == 1);
        assert(runtime_board_start() == 0 && opens == 1);
        FakeListener *first = listeners.firstObject;
        __block __weak id peer;
        dispatch_sync(boardQueue, ^{
            first.peer = first.callbacks.open(NULL, NULL);
            peer = (__bridge id)first.peer;
            requestLaunch(NULL, NULL, nil, @"same.application");
            handles[@10] = [NSObject new];
            void *other = first.callbacks.open(NULL, NULL);
            first.callbacks.close(first.peer);
            first.peer = other;
            peer = (__bridge id)other;
            assert(handles[@10] && peerReferences[@10].unsignedIntegerValue == 1);
            assert(!launchReplies.count);
            requestLaunch(NULL, NULL, nil, @"same.application");
        });
        assert(peer && launchReplies.count == 1 && timeoutQueue == boardQueue);
        runtime_board_stop();
        assert(closes == 1 && !peer && !handles && !launchReplies && !launchTimeouts && !boardQueue);
        runtime_board_stop();
        assert(closes == 1);
        assert(runtime_board_start() == 0 && opens == 2 && boardLoads == 1 && extensionLoads == 1);
        FakeListener *second = listeners.lastObject;
        assert(first != second && first.queue != second.queue);
        dispatch_sync(boardQueue, ^{
            requestLaunch(NULL, NULL, nil, @"same.application");
            ((dispatch_block_t)timeouts.firstObject)();
            assert(launchReplies.count == 1);
            ((dispatch_block_t)timeouts.lastObject)();
            assert(launchReplies.count == 0);
        });
        runtime_board_stop();
        assert(closes == 2 && !savedEndowments && !grants);
        puts("PASS RuntimeBoard module stop and listener reconstruction");
    }
    return 0;
}
