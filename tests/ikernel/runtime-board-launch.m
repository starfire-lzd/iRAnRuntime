// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <xpc/xpc.h>
#import "../../guest/runtime-manager/running-board.h"

static RBRecord lease;
static int operation, leaseError;
static int queryError, registryError, sends, registryQueries;
static pid_t owner = 10, livePid = 20;
static unsigned hostVersion = 4;
static int hostState = RB_RUNNING;
static NSMutableArray *timeouts;
static dispatch_queue_t timeoutQueue;
static int testRBCall(int op, RBRecord *record, mach_port_t events) {
    if (op == RB_GRANT || op == RB_EXTENSION || op == RB_VIEW_SERVICE || op == RB_REVOKE || op == RB_AUDIO_GRANT) {
        operation = op;
        lease = *record;
        record->state = RB_RUNNING;
        return leaseError;
    }
    record->generation = 7;
    if (op == RB_CAN_LAUNCH) { ++registryQueries; return registryError; }
    if (op != RB_QUERY || queryError) return queryError ?: EINVAL;
    if (record->role == RB_HOST) {
        record->pid = 30;
        record->audit.val[5] = 30;
        record->audit.val[7] = hostVersion;
        record->state = hostState;
        return 0;
    }
    else record->pid = record->pid ? livePid : 10;
    record->state = record->pid == 10 ? RB_FOREGROUND : RB_RUNNING;
    return 0;
}
static kern_return_t testMachMsg(mach_msg_header_t *message, mach_msg_option_t option,
        mach_msg_size_t sendSize, mach_msg_size_t receiveSize, mach_port_name_t receiveName,
        mach_msg_timeout_t timeout, mach_port_name_t notify) {
    ++sends;
    return KERN_SUCCESS;
}
static void testDispatchAfter(dispatch_time_t when, dispatch_queue_t queue, dispatch_block_t block) {
    timeoutQueue = queue;
    [timeouts addObject:[block copy]];
}

@interface TestAuditToken : NSObject
+ (id)tokenFromXPCConnection:(xpc_connection_t)connection;
- (pid_t)pid;
@end
@implementation TestAuditToken
+ (id)tokenFromXPCConnection:(xpc_connection_t)connection { return [self new]; }
- (pid_t)pid { return owner; }
@end

static id requested;
@interface TestDecoder : NSObject
+ (id)coderWithMessage:(xpc_object_t)message;
- (id)decodeObjectOfClass:(Class)cls forKey:(NSString *)key;
@end
@implementation TestDecoder
+ (id)coderWithMessage:(xpc_object_t)message { return [self new]; }
- (id)decodeObjectOfClass:(Class)cls forKey:(NSString *)key { return requested; }
@end
@interface TestCompletion : NSObject
@end
@implementation TestCompletion
@end
@interface TestIdentifier : NSObject
+ (id)identifierWithClientPid:(pid_t)pid;
@end
@implementation TestIdentifier
+ (id)identifierWithClientPid:(pid_t)pid { return @(pid); }
@end
@interface TestDuration : NSObject
@property NSUInteger startPolicy, endPolicy;
@property double invalidationDuration, warningDuration;
@end
@implementation TestDuration
@end
@interface TestLegacy : NSObject
@property NSUInteger reason, flags;
@end
@implementation TestLegacy
@end
@interface TestDomain : NSObject
@property NSString *domain;
@property NSString *name;
@end
@implementation TestDomain
@end
static NSMutableArray *events;
@interface TestMonitor : NSObject
@property uint64_t identifier;
@property pid_t pid;
@end
@implementation TestMonitor
- (BOOL)matchesProcess:(id)handle { return self.pid == [handle pid]; }
- (pid_t)rbs_pid { return self.pid; }
@end
static NSSet *lastNamespaces;
@interface TestState : NSObject
@property(copy) NSSet *endowmentNamespaces;
@property uint8_t taskState;
@property id payload;
@end
@implementation TestState
+ (id)stateWithProcess:(id)process { return [self new]; }
+ (id)exitContextForNamespace:(unsigned)ns code:(uint64_t)code wait4Status:(int)status { return @(status); }
+ (id)messageForMethod:(SEL)selector varguments:(id)first, ... {
    TestState *message = [self new];
    if ([NSStringFromSelector(selector) isEqual:@"async_processDidExit:withContext:"]) {
        va_list args;
        va_start(args, first);
        message.payload = va_arg(args, id);
        va_end(args);
    } else if ([NSStringFromSelector(selector) isEqual:@"async_willExpireAssertionsSoon"]) {
        message.payload = @"soon";
    } else if ([NSStringFromSelector(selector) isEqual:@"async_assertionWillInvalidate:"]) {
        message.payload = @{@"warning": first};
    } else if ([NSStringFromSelector(selector) isEqual:@"async_assertionsDidInvalidate:withError:"]) {
        va_list args;
        va_start(args, first);
        NSError *error = va_arg(args, id);
        va_end(args);
        message.payload = @{@"invalidated": first, @"error": @(error.code)};
    } else {
        TestState *state = [first firstObject];
        message.payload = @(state.taskState);
        lastNamespaces = state.endowmentNamespaces;
    }
    return message;
}
- (void)sendToConnection:(xpc_connection_t)connection { [events addObject:self.payload]; }
- (void)sendToConnection:(xpc_connection_t)connection completion:(void (^)(id))handler {
    [self sendToConnection:connection]; handler(nil);
}
@end
static Class testClassFromString(NSString *name) {
    if ([name isEqual:@"RBSAcquisitionCompletionAttribute"]) return TestCompletion.class;
    if ([name isEqual:@"RBSAssertionIdentifier"]) return TestIdentifier.class;
    if ([name isEqual:@"RBSDurationAttribute"]) return TestDuration.class;
    if ([name isEqual:@"RBSLegacyAttribute"]) return TestLegacy.class;
    if ([name isEqual:@"RBSDomainAttribute"]) return TestDomain.class;
    if ([name isEqual:@"RBSProcessState"] || [name isEqual:@"RBSProcessExitContext"] ||
        [name isEqual:@"RBSXPCMessage"]) return TestState.class;
    if ([name isEqual:@"BSAuditToken"]) return TestAuditToken.class;
    if ([name isEqual:@"RBSXPCCoder"]) return TestDecoder.class;
    return NSClassFromString(name);
}
#include <dlfcn.h>
static int testProcessPath(int pid, void *buffer, uint32_t capacity) {
    return snprintf(buffer, capacity, "%s", pid == 99 ? "/usr/libexec/audiomxd" : "/Applications/Player.app/Player");
}
static int endpointError;
static RBRecord endpointRecord;
static mach_port_t endpointPort;
static unsigned endpointQueries;
static mach_port_t testCopyEndpointPort(xpc_object_t endpoint) {
    (void)endpoint;
    if (!MACH_PORT_VALID(endpointPort)) return endpointPort;
    mach_port_mod_refs(mach_task_self(), endpointPort, MACH_PORT_RIGHT_SEND, 1);
    return endpointPort;
}
static int testEndpointQuery(mach_port_t endpoint, RBRecord *record) {
    ++endpointQueries;
    if (endpoint != endpointPort) return EINVAL;
    *record = endpointRecord;
    return endpointError;
}
static void *testSymbol(void *library, const char *name) {
    (void)library;
    return !strcmp(name, "xpc_endpoint_copy_listener_port_4sim")
        ? (void *)testCopyEndpointPort : (void *)testProcessPath;
}
#define dlsym testSymbol
#define rb_endpoint_query testEndpointQuery
#define NSClassFromString testClassFromString
#define rb_call testRBCall
#define mach_msg testMachMsg
#define dispatch_after testDispatchAfter
#include "../../guest/runtime-services/board/execution.c"
#import "../../guest/runtime-services/board/service.m"
#undef dispatch_after
#undef mach_msg
#undef rb_call
#undef NSClassFromString
#undef dlsym
#undef rb_endpoint_query

@interface TestHandle : NSObject
@property pid_t pid;
@property id identity;
@property audit_token_t auditToken;
@end
@implementation TestHandle
@end
@interface TestTarget : NSObject
@property id process;
@end
@implementation TestTarget
- (BOOL)matchesProcess:(id)process { return process == self.process; }
@end
@interface TestDescriptor : NSObject
@property id target;
@property NSArray *attributes;
@end
@implementation TestDescriptor
- (BOOL)isEqual:(id)other {
    return [other isKindOfClass:TestDescriptor.class] && self.target == [other target] &&
        [self.attributes isEqual:[other attributes]];
}
- (NSUInteger)hash { return self.attributes.hash; }
@end

@interface TestIdentity : NSObject
@property NSString *embeddedApplicationIdentifier;
@end
@implementation TestIdentity
@end
@interface TestLaunch : NSObject
@property id context;
@property id identity;
@end
@implementation TestLaunch
@end

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "runtime-board-launch:%d failed %s\n", __LINE__, #condition); return 1; \
} } while (0)

int main(void) {
    @autoreleasepool {
        handles = [NSMutableDictionary dictionary];
        grants = [NSMutableDictionary dictionary];
        executionGrants = [NSMutableDictionary dictionary];
        expirationWarnings = [NSMutableSet set];
        savedEndowments = [NSMutableDictionary dictionary];
        launchReplies = [NSMutableDictionary dictionary];
        launchTimeouts = [NSMutableDictionary dictionary];
        boardQueue = dispatch_queue_create("board.launch.test", DISPATCH_QUEUE_SERIAL);
        timeouts = [NSMutableArray array];
        xpc_connection_t endpointListener = xpc_connection_create(NULL, NULL);
        xpc_connection_set_event_handler(endpointListener, ^(xpc_object_t event) { (void)event; });
        xpc_connection_resume(endpointListener);
        xpc_object_t endpoint = xpc_endpoint_create(endpointListener);
        CHECK(endpoint != NULL);
        CHECK([RBLaunchdProperties processIdentityForEndpoint:NULL] == nil);
        CHECK([RBLaunchdProperties processIdentityForEndpoint:xpc_dictionary_create(NULL, NULL, 0)] == nil);
        CHECK(endpointQueries == 0);
        CHECK(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &endpointPort));
        CHECK(!mach_port_insert_right(mach_task_self(), endpointPort, endpointPort, MACH_MSG_TYPE_MAKE_SEND));
        endpointRecord.pid = 45;
        endpointRecord.audit.val[5] = 45;
        endpointRecord.audit.val[7] = 3;
        TestHandle *endpointHandle = [TestHandle new];
        endpointHandle.pid = 45;
        endpointHandle.identity = @"resolved-endpoint";
        endpointHandle.auditToken = endpointRecord.audit;
        handles[@45] = endpointHandle;
        CHECK([[RBLaunchdProperties processIdentityForEndpoint:endpoint] isEqual:@"resolved-endpoint"]);
        mach_port_urefs_t refs;
        CHECK(!mach_port_get_refs(mach_task_self(), endpointPort, MACH_PORT_RIGHT_SEND, &refs) && refs == 1);
        endpointError = ENOENT;
        CHECK([RBLaunchdProperties processIdentityForEndpoint:endpoint] == nil);
        endpointError = 0;
        endpointRecord.audit.val[7]++;
        CHECK([RBLaunchdProperties processIdentityForEndpoint:endpoint] == nil);
        endpointRecord.audit.val[7]--;
        [handles removeObjectForKey:@45];
        CHECK([RBLaunchdProperties processIdentityForEndpoint:endpoint] == nil);
        CHECK(!mach_port_get_refs(mach_task_self(), endpointPort, MACH_PORT_RIGHT_SEND, &refs) && refs == 1);
        mach_port_deallocate(mach_task_self(), endpointPort);
        mach_port_mod_refs(mach_task_self(), endpointPort, MACH_PORT_RIGHT_RECEIVE, -1);
        endpointPort = MACH_PORT_NULL;
        xpc_connection_cancel(endpointListener);
        CHECK(registeredApplication(nil) == EINVAL);
        registryError = ENOENT;
        CHECK(registeredApplication(@"missing.application") == ENOENT);
        CHECK(sends == 0 && launchReplies.count == 0);
        registryError = 0;
        CHECK(registeredApplication(@"installed.application") == 0);

        TestIdentity *identity = [TestIdentity new];
        identity.embeddedApplicationIdentifier = @"installed.application";
        TestLaunch *launch = [TestLaunch new];
        launch.identity = identity;
        launch.context = launch;
        requested = launch;
        xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(message, "rbs_selector", "executeLaunchRequest:error:");
        TestHandle *caller = [TestHandle new];
        caller.pid = 99;
        handles[@99] = caller;
        owner = 99;
        int checked = registryQueries;
        handleRequest(NULL, message);
        CHECK(registryQueries == checked && sends == 0);
        owner = 10;
        handles[@10] = caller;
        registryError = ENOENT;
        handleRequest(NULL, message);
        CHECK(registryQueries == checked + 1 && sends == 0 && launchReplies.count == 0);
        owner = 30;
        handles[@30] = caller;
        handleRequest(NULL, message);
        CHECK(registryQueries == checked + 2 && sends == 0 && launchReplies.count == 0);
        registryError = 0;
        owner = 10;

        requestLaunch(NULL, NULL, nil, @"application.one");
        requestLaunch(NULL, NULL, nil, @"application.one");
        requestLaunch(NULL, NULL, nil, @"application.two");
        CHECK(sends == 2 && launchReplies.count == 2);
        CHECK(timeoutQueue == boardQueue);
        CHECK([launchReplies[@"application.one"] count] == 2);
        finishLaunch(@"application.one", nil, 0);
        CHECK(!launchReplies[@"application.one"] && launchReplies[@"application.two"]);
        requestLaunch(NULL, NULL, nil, @"application.one");
        ((dispatch_block_t)timeouts[0])();
        CHECK(launchReplies[@"application.one"]);
        ((dispatch_block_t)timeouts[1])();
        CHECK(!launchReplies[@"application.two"] && launchReplies[@"application.one"]);
        ((dispatch_block_t)timeouts[2])();
        CHECK(launchReplies.count == 0);

        TestHandle *handle = [TestHandle new];
        handle.pid = livePid;
        handles[@(livePid)] = handle;
        CHECK(liveApplication(handle));
        subscriptions = [NSMutableArray array];
        observedHandles = [NSMutableDictionary dictionary];
        generations = [NSMutableDictionary dictionary];
        events = [NSMutableArray array];
        changePort = 123;
        rememberProcess(handle, NO);
        TestMonitor *monitor = [TestMonitor new];
        monitor.identifier = 9;
        monitor.pid = livePid;
        requested = monitor;
        xpc_dictionary_set_string(message, "rbs_selector", "void_subscribeToProcessStateChangesWithConfiguration:error:");
        handleRequest(NULL, message);
        CHECK(events.count == 1 && [events.lastObject intValue] == 2);
        monitor.identifier = 10;
        handleRequest(NULL, message);
        [events removeAllObjects];
        RBRecord transition = {.pid = livePid, .generation = 6, .state = RB_EXITED};
        publishChange(transition);
        CHECK(!events.count && observedHandles[@(livePid)]);
        transition.generation = 7;
        transition.state = RB_SUSPENDED;
        publishChange(transition);
        CHECK(events.count == 1 && [events.lastObject intValue] == 3);
        xpc_dictionary_set_string(message, "rbs_selector", "async_unsubscribeFromProcessStateChangesWithIdentifier:");
        requested = @9;
        handleRequest(NULL, message);
        CHECK(![lastNamespaces containsObject:@"com.apple.frontboard.visibility"]);
        transition.state = RB_FOREGROUND;
        transition.visible = 1;
        publishChange(transition);
        CHECK(events.count == 2 && [events.lastObject intValue] == 4);
        CHECK([lastNamespaces containsObject:@"com.apple.frontboard.visibility"]);
        requested = @10;
        handleRequest(NULL, message);
        requested = monitor;
        xpc_dictionary_set_string(message, "rbs_selector", "subscribeToProcessDeath:error:");
        handleRequest(NULL, message);
        handleRequest(NULL, message);
        transition.state = RB_EXITED;
        transition.wait_status = 7 << 8;
        publishChange(transition);
        publishChange(transition);
        CHECK(events.count == 3 && [events.lastObject intValue] == (7 << 8));
        CHECK(!observedHandles.count && !generations.count && !subscriptions.firstObject.deaths.count);
        CHECK(!handles[@(livePid)]);
        handle = [TestHandle new];
        handle.identity = identity;
        handle.pid = livePid;
        handles[@(livePid)] = handle;
        TestTarget *target = [TestTarget new];
        target.process = handle;
        TestDescriptor *descriptor = [TestDescriptor new];
        descriptor.target = target;
        TestDomain *attribute = [TestDomain new];
        descriptor.attributes = @[attribute];
        attribute.domain = @"com.apple.frontboard";
        attribute.name = @"WorkspaceEndpointInjection";
        CHECK(!storeGrant(@10, @"launch", descriptor, livePid) && !operation);
        attribute.domain = @"com.apple.UIKit.KeyboardManagement.xpc";
        attribute.name = @"Arbiter";
        CHECK(storeGrant(@10, @"wrong-arbiter", descriptor, livePid) == EPERM);
        CHECK(!storeGrant(@30, @"arbiter", descriptor, livePid) && !operation);
        [grants removeObjectForKey:@30];
        attribute.domain = @"com.apple.frontboard";
        attribute.name = @"AfterLife-Subordinate";
        CHECK(!executionPolicy(@[attribute]));
        for (NSString *name in @[@"SuspendableRole-UIFocal", @"SuspendableRole-NonUI",
                                 @"SuspendableJetsamPriority-ForegroundSupport", @"SuspendableLPRunReason-Suspend"]) {
            attribute.name = name;
            CHECK(!executionPolicy(@[attribute]));
        }
        attribute.name = @"SuspendableUnimplemented";
        CHECK(executionPolicy(@[attribute]) == -ENOTSUP);
        attribute.domain = @"com.apple.common";
        attribute.name = @"FinishTaskUninterruptable";
        id replacement = nil;
        CHECK(acquireDescriptor(@(livePid), descriptor, YES, &replacement) == ETIMEDOUT);
        CHECK(!replacement && !operation);
        CHECK(!storeGrant(@10, @"task", descriptor, livePid) && operation == RB_GRANT);
        CHECK(lease.pid == livePid && lease.generation == 7 && lease.state == 10 && lease.wait_status > 0);
        int first = lease.wait_status;
        operation = 0;
        CHECK(!storeGrant(@10, @"task", descriptor, livePid) && !operation);
        TestDescriptor *duplicate = [TestDescriptor new];
        duplicate.target = descriptor.target;
        duplicate.attributes = descriptor.attributes;
        CHECK(!storeGrant(@10, @"task", duplicate, livePid) && !operation);
        duplicate.attributes = @[[TestCompletion new]];
        CHECK(storeGrant(@10, @"task", duplicate, livePid) == EINVAL && !operation);
        CHECK(executionGrants[@"task"] && grants[@10][@"task"] == descriptor);
        TestDomain *unknown = [TestDomain new];
        unknown.domain = @"test.unknown";
        unknown.name = @"Required";
        descriptor.attributes = @[attribute, unknown];
        CHECK(storeGrant(@10, @"unknown", descriptor, livePid) == ENOTSUP && !operation);
        descriptor.attributes = @[unknown, attribute];
        CHECK(storeGrant(@10, @"unknown", descriptor, livePid) == ENOTSUP && !operation);
        TestDuration *duration = [TestDuration new];
        duration.startPolicy = duration.endPolicy = 1;
        duration.invalidationDuration = duration.warningDuration = 6;
        TestLegacy *finish = [TestLegacy new];
        finish.reason = 4;
        finish.flags = 1;
        descriptor.attributes = @[finish, duration];
        CHECK(storeGrant(@10, @"timed", descriptor, livePid) == EINVAL && !operation);
        duration.warningDuration = 2;
        CHECK(!storeGrant(@10, @"timed", descriptor, livePid));
        CHECK(lease.demand.duration_ms == 6000 && lease.demand.warning_ms == 2000);
        if (!subscriptions) subscriptions = [NSMutableArray array];
        BoardSubscriptions *deadlinePeer = subscriptionsFor(endpointListener, YES);
        deadlinePeer.ownerPID = @10;
        BoardSubscriptions *otherPeer = subscriptionsFor(NULL, YES);
        otherPeer.ownerPID = @99;
        [events removeAllObjects];
        RBRecord due = {.pid = livePid, .generation = 6, .state = RB_TASK_EXPIRED, .wait_status = lease.wait_status};
        taskDeadline(due);
        CHECK(executionGrants[@"timed"] && !events.count);
        due.generation = 7;
        due.state = RB_TASK_EXPIRING;
        taskDeadline(due);
        CHECK(executionGrants[@"timed"] && events.count == 2);
        CHECK([events.firstObject isEqual:@"soon"]);
        CHECK([events.lastObject[@"warning"] isEqual:@"timed"]);
        taskDeadline(due);
        CHECK(events.count == 2);
        due.state = RB_TASK_EXPIRED;
        taskDeadline(due);
        CHECK(!executionGrants[@"timed"] && !grants[@10][@"timed"] && executionGrants[@"task"]);
        CHECK(events.count == 3 && [events.lastObject[@"invalidated"] isEqual:@[@"timed"]]);
        CHECK([events.lastObject[@"error"] intValue] == ETIMEDOUT);
        taskDeadline(due);
        CHECK(events.count == 3);
        descriptor.attributes = @[attribute];
        [subscriptions removeObject:deadlinePeer];
        [subscriptions removeObject:otherPeer];
        [events removeAllObjects];
        leaseError = EIO;
        CHECK(revokeExecution(@"task") == EIO && executionGrants[@"task"]);
        CHECK(storeGrant(@10, @"failed", descriptor, livePid) == EIO && !grants[@10][@"failed"]);
        leaseError = 0;
        CHECK(!revokeExecution(@"task") && operation == RB_REVOKE && lease.wait_status == first && lease.state == 10);
        TestLegacy *legacy = [TestLegacy new];
        legacy.reason = 4;
        CHECK(!executionPolicy(@[legacy]));
        legacy.flags = 1;
        CHECK(executionPolicy(@[legacy]) == RB_GRANT);
        owner = livePid;
        descriptor.attributes = @[legacy, [TestCompletion new]];
        requested = descriptor;
        xpc_dictionary_set_string(message, "rbs_selector", "acquireAssertionWithDescriptor:error:");
        handleRequest(NULL, message);
        CHECK(operation == RB_GRANT && executionGrants[@(livePid)] && lease.state == livePid);
        requested = @(livePid);
        xpc_dictionary_set_string(message, "rbs_selector", "async_invalidateAssertionWithIdentifier:");
        handleRequest(NULL, message);
        CHECK(operation == RB_REVOKE && executionGrants.count == 0);
        extensionHosts = [@{@72: @(livePid)} mutableCopy];
        for (NSNumber *reason in @[@9, @13]) {
            legacy.reason = reason.intValue;
            CHECK(!storeGrant(@(livePid), reason, descriptor, 72));
            CHECK(operation == (legacy.reason == 9 ? RB_VIEW_SERVICE : RB_EXTENSION));
            CHECK(lease.pid == livePid && lease.state == livePid && lease.generation == 7);
            CHECK(!revokeExecution(reason) && operation == RB_REVOKE);
            [grants[@(livePid)] removeObjectForKey:reason];
        }
        legacy.reason = 12;
        CHECK(storeGrant(@(livePid), @"call", descriptor, 72) == EPERM);
        TestDomain *view = [TestDomain new];
        view.domain = @"com.apple.uikit";
        view.name = @"ViewService-ExtensionSession";
        descriptor.attributes = @[view];
        CHECK(!storeGrant(@(livePid), @"view", descriptor, 72));
        CHECK(operation == RB_VIEW_SERVICE && lease.pid == livePid);
        CHECK(!revokeExecution(@"view") && operation == RB_REVOKE);
        [grants[@(livePid)] removeObjectForKey:@"view"];
        [extensionHosts removeAllObjects];
        legacy.reason = 4;
        TestDomain *playback = [TestDomain new];
        playback.domain = @"com.apple.mediaexperience";
        playback.name = @"MediaPlayback";
        descriptor.attributes = @[playback];
        requested = descriptor;
        xpc_dictionary_set_string(message, "rbs_selector", "acquireAssertionWithDescriptor:error:");
        operation = 0;
        handleRequest(NULL, message);
        CHECK(!operation && !executionGrants.count);
        owner = 99;
        descriptor.attributes = @[attribute];
        handleRequest(NULL, message);
        CHECK(!operation && !executionGrants.count);
        descriptor.attributes = @[playback];
        leaseError = EPERM;
        handleRequest(NULL, message);
        CHECK(!executionGrants.count && !grants[@99][@99]);
        leaseError = 0;
        operation = 0;
        handleRequest(NULL, message);
        CHECK(operation == RB_AUDIO_GRANT && lease.pid == livePid && lease.state == 99 && lease.generation == 7);
        CHECK(executionGrants.count == 1 && grants[@99][@99]);
        int audioToken = lease.wait_status;
        requested = @99;
        xpc_dictionary_set_string(message, "rbs_selector", "async_invalidateAssertionWithIdentifier:");
        owner = livePid;
        handleRequest(NULL, message);
        CHECK(executionGrants.count == 1);
        owner = 99;
        handleRequest(NULL, message);
        CHECK(operation == RB_REVOKE && lease.wait_status == audioToken && !executionGrants.count);
        CHECK(!storeGrant(@99, @"next", descriptor, livePid));
        int nextToken = lease.wait_status;
        operation = 0;
        handleRequest(NULL, message);
        CHECK(!operation && executionGrants.count == 1 && executionGrants[@"next"]);
        forgetProcess(@99);
        CHECK(operation == RB_REVOKE && lease.wait_status == nextToken && !executionGrants.count);
        legacy.reason = 1;
        CHECK(executionPolicy(@[legacy, attribute]) == -EINVAL);
        CHECK(executionPolicy(@[attribute, legacy]) == -EINVAL);
        descriptor.attributes = @[legacy];
        CHECK(!storeGrant(@10, @"audio", descriptor, livePid) && operation == RB_AUDIO_GRANT);
        CHECK(lease.wait_status != first && executionGrants.count == 1);
        grants[@(livePid)] = [NSMutableDictionary dictionary];
        savedEndowments[@(livePid)] = [@{@"endpoint": @"saved"} mutableCopy];
        owner = livePid;
        requestLaunch(NULL, NULL, nil, @"application.waiting");
        queryError = ESRCH;
        CHECK(!liveApplication(handle));
        CHECK(!handles[@(livePid)] && !grants[@(livePid)] && !savedEndowments[@(livePid)]);
        CHECK(!executionGrants.count && operation == RB_REVOKE);
        CHECK([grants[@10] count] == 0 && !launchReplies[@"application.waiting"]);
        queryError = 0;
        handles[@(livePid)] = handle;
        ++livePid;
        CHECK(!liveApplication(handle));
        CHECK(!handles[@(handle.pid)]);
        owner = 99;
        TestHandle *requester = [TestHandle new];
        requester.pid = owner;
        handles[@99] = requester;
        TestHandle *hostHandle = [TestHandle new];
        hostHandle.pid = 30;
        hostHandle.identity = @"scene-host";
        audit_token_t hostToken = {0};
        hostToken.val[5] = 30;
        hostToken.val[7] = hostVersion;
        hostHandle.auditToken = hostToken;
        observedHandles[@30] = hostHandle;
        generations[@30] = @7;
        target.process = hostHandle;
        attribute.domain = @"com.apple.common";
        attribute.name = @"BasicAngelIPC";
        descriptor.attributes = @[attribute];
        requested = descriptor;
        xpc_dictionary_set_string(message, "rbs_selector", "acquireAssertionWithDescriptor:error:");
        operation = 0;
        handleRequest(NULL, message);
        CHECK(grants[@99][@99] == descriptor && !operation && !executionGrants.count);
        requested = @99;
        xpc_dictionary_set_string(message, "rbs_selector", "void_invalidateAssertionWithIdentifier:error:");
        handleRequest(NULL, message);
        CHECK(!grants[@99][@99] && !operation);
        requested = descriptor;
        xpc_dictionary_set_string(message, "rbs_selector", "acquireAssertionWithDescriptor:error:");
        hostState = RB_EXITED;
        handleRequest(NULL, message);
        CHECK(!grants[@99][@99]);
        hostState = RB_RUNNING;
        ++hostVersion;
        handleRequest(NULL, message);
        CHECK(!grants[@99][@99]);
        --hostVersion;
        descriptor.attributes = @[attribute, [TestCompletion new]];
        handleRequest(NULL, message);
        CHECK(!grants[@99][@99]);
        descriptor.attributes = @[attribute];
        target.process = handle;
        handles[@99] = handle;
        handleRequest(NULL, message);
        CHECK(!grants[@99][@99]);
        handles[@99] = requester;
        target.process = hostHandle;
        handleRequest(NULL, message);
        CHECK(grants[@99][@99] == descriptor);
        RBRecord hostExit = {.pid = 30, .generation = 7, .state = RB_EXITED};
        publishChange(hostExit);
        CHECK(!grants[@99][@99] && !observedHandles[@30] && !generations[@30] && !operation);
        observedHandles[@30] = hostHandle;
        generations[@30] = @7;
        handleRequest(NULL, message);
        CHECK(grants[@99][@99] == descriptor);
        forgetProcess(@99);
        CHECK(!grants[@99] && !operation && !executionGrants.count);
        puts("PASS runtime board launch routing and process cleanup");
    }
    return 0;
}
