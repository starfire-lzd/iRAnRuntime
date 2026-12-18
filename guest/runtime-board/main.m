// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <xpc/xpc.h>
#import <unistd.h>
#import "../runtime-manager/running-board.h"

// RunningBoardServices and BaseBoard interfaces on 24B156.
@interface NSObject (BoardInterfaces)
+ (id)tokenFromXPCConnection:(xpc_connection_t)connection;
- (pid_t)pid;
+ (id)identifierWithPid:(pid_t)pid;
+ (id)identityForEmbeddedApplicationIdentifier:(NSString *)bundle auid:(uid_t)uid;
+ (id)identityForExecutablePath:(NSString *)path pid:(pid_t)pid auid:(uid_t)uid;
+ (id)instanceWithIdentifier:(id)identifier identity:(id)identity;
- (id)initWithInstance:(id)instance auditToken:(id)token bundleData:(id)bundle
           manageFlags:(unsigned char)flags beforeTranslocationBundlePath:(NSString *)before
        executablePath:(NSString *)path cache:(BOOL)cache;
+ (id)handleForKey:(uint64_t)key fetchIfNeeded:(BOOL)fetch;
- (void)fullEncode:(id)coder forKey:(NSString *)key;
- (void)setHandle:(id)handle;
- (void)setAssertionIdentifiersByOldIdentifier:(NSDictionary *)ids;
- (void)setAssertionErrorsByOldIdentifier:(NSDictionary *)errors;
+ (id)coderWithMessage:(xpc_object_t)message;
- (void)_finishCoding;
- (void)encodeObject:(id)value forKey:(NSString *)key;
- (void)encodeCollection:(id)value forKey:(NSString *)key;
- (id)decodeObjectOfClass:(Class)cls forKey:(NSString *)key;
+ (id)untrackedRunningStateforProcess:(id)process;
- (BOOL)matchesProcess:(id)process;
+ (id)currentProcess;
+ (id)predicateMatchingIdentifier:(id)identifier;
+ (id)handleForPredicate:(id)predicate error:(NSError **)error;
+ (NSArray *)statesForPredicate:(id)predicate withDescriptor:(id)descriptor error:(NSError **)error;
- (id)process;
- (id)context;
- (id)identity;
- (void)setValues:(uint64_t)values;
- (audit_token_t)realToken;
+ (id)sharedInstance;
- (id)captureStateForSubsystem:(id)subsystem error:(NSError **)error;
@end

static id processHandle(xpc_connection_t connection) {
    id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:connection];
    pid_t pid = [token pid];
    int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
    char path[4096] = {0};
    if (pid <= 0 || !pathForPID || pathForPID(pid, path, sizeof path) < 0 || !path[0])
        return nil;
    NSString *executable = @(path);
    id identity = [NSClassFromString(@"RBSProcessIdentity")
        identityForExecutablePath:executable pid:pid auid:[token realToken].val[0]];
    NSString *directory = executable.stringByDeletingLastPathComponent;
    RBRecord app = {.role = RB_APP};
    if ([directory.pathExtension isEqual:@"app"] && !rb_call(RB_QUERY, &app, 0) && app.pid == pid) {
        NSURL *url = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"Info.plist"]];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
        NSString *bundle = info[@"CFBundleIdentifier"];
        if (bundle.length && [info[@"CFBundleExecutable"] isEqual:executable.lastPathComponent])
            identity = [NSClassFromString(@"RBSProcessIdentity")
                identityForEmbeddedApplicationIdentifier:bundle auid:[token realToken].val[0]];
        NSLog(@"RuntimeBoard app identity %@ path %@", identity, executable);
    }
    id key = [NSClassFromString(@"RBSProcessIdentifier") identifierWithPid:pid];
    id instance = [NSClassFromString(@"RBSProcessInstance") instanceWithIdentifier:key identity:identity];
    return [[NSClassFromString(@"RBSProcessHandle") alloc]
        initWithInstance:instance auditToken:token bundleData:nil manageFlags:0
        beforeTranslocationBundlePath:nil executablePath:executable cache:YES];
}

static NSMutableDictionary<NSNumber *, id> *handles;
static void handleRequest(xpc_connection_t peer, xpc_object_t message) {
    const char *selector = xpc_dictionary_get_string(message, "rbs_selector");
    if (!selector) return;
    id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
    NSNumber *pid = @([token pid]);
    NSString *op = @(selector);
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    id value = nil;
    int error = 0;
    if ([op isEqual:@"handshakeWithRequest:"]) {
        id handle = processHandle(peer);
        if (handle && [handle pid] == pid.intValue) {
            handles[pid] = handle;
            value = [NSClassFromString(@"RBSHandshakeResponse") new];
            [value setHandle:handle];
            [value setAssertionErrorsByOldIdentifier:@{}];
            [value setAssertionIdentifiersByOldIdentifier:@{}];
        } else error = ESRCH;
    } else if (!handles[pid]) {
        error = ENOTCONN;
    } else if ([op isEqual:@"lookupHandleForKey:error:"]) {
        uint64_t key = (uint64_t)xpc_dictionary_get_int64(message, "rbs_argument_0");
        id handle = [NSClassFromString(@"RBSProcessHandle") handleForKey:key fetchIfNeeded:NO];
        if (handle && handles[@([handle pid])] == handle)
            value = handle;
        else error = ESRCH;
    } else if ([op isEqual:@"statesForPredicate:descriptor:error:"] ||
               [op isEqual:@"lookupHandleForPredicate:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id predicate = [decoder decodeObjectOfClass:NSClassFromString(@"RBSProcessPredicate") forKey:@"rbs_argument_0"];
        NSMutableArray *states = [NSMutableArray array];
        for (id handle in handles.allValues) {
            if (![predicate matchesProcess:handle]) continue;
            if ([op hasPrefix:@"lookup"]) {
                value = handle;
                break;
            }
            [states addObject:[NSClassFromString(@"RBSProcessState") untrackedRunningStateforProcess:handle]];
        }
        if ([op hasPrefix:@"states"]) value = states;
    } else if ([op isEqual:@"executeLaunchRequest:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id request = [decoder decodeObjectOfClass:NSClassFromString(@"RBSLaunchRequest") forKey:@"rbs_argument_0"];
        RBRecord host = {.role = RB_HOST}, app = {.role = RB_APP};
        if (rb_call(RB_QUERY, &host, 0) || host.pid != pid.intValue ||
            rb_call(RB_QUERY, &app, 0) || app.state != RB_FOREGROUND) {
            error = EPERM;
        } else {
            id handle = handles[@(app.pid)];
            if ([[(NSObject *)handle identity] isEqual:[(NSObject *)[request context] identity]]) {
                value = handle;
            } else error = ESRCH;
        }
    } else {
        error = ENOTSUP;
    }
    dprintf(2, "RuntimeBoardXPC pid=%d op=%s result=%d type=%s\n", pid.intValue,
            selector, error, value ? object_getClassName(value) : "-");
    if (!reply) return;
    @autoreleasepool {
        id encoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:reply];
        // RunningBoardServices decodes NSError from this reply key on 24B156.
        if (error)
            [encoder encodeObject:[NSError errorWithDomain:NSPOSIXErrorDomain code:error userInfo:nil] forKey:@"__RBSXPCError__"];
        else if ([value isKindOfClass:NSClassFromString(@"RBSProcessHandle")])
            [value fullEncode:encoder forKey:@"return-value"];
        else if ([value isKindOfClass:NSArray.class])
            [encoder encodeCollection:value forKey:@"return-value"];
        else if (value)
            [encoder encodeObject:value forKey:@"return-value"];
        [encoder _finishCoding];
    }
    xpc_connection_send_message(peer, reply);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (!dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW))
            return 2;
        if (argc == 2 && !strcmp(argv[1], "--client")) {
            id handle = [NSClassFromString(@"RBSProcessHandle") currentProcess];
            dprintf(1, "RuntimeBoard client pid=%d handle=%d\n", getpid(), [handle pid]);
            if ([handle pid] != getpid()) return 1;
            id key = [NSClassFromString(@"RBSProcessIdentifier") identifierWithPid:getpid()];
            id predicate = [NSClassFromString(@"RBSProcessPredicate") predicateMatchingIdentifier:key];
            NSError *error = nil;
            id descriptor = [NSClassFromString(@"RBSProcessStateDescriptor") new];
            [descriptor setValues:UINT64_MAX];
            NSArray *states = [NSClassFromString(@"RBSProcessState") statesForPredicate:predicate
                withDescriptor:descriptor error:&error];
            if (error || states.count != 1 || [[states.firstObject process] pid] != getpid())
                return 1;
            id match = [NSClassFromString(@"RBSProcessHandle") handleForPredicate:predicate error:&error];
            if (error || [match pid] != getpid()) return 1;
            id absent = [NSClassFromString(@"RBSProcessIdentifier") identifierWithPid:99999];
            id missing = [NSClassFromString(@"RBSProcessPredicate") predicateMatchingIdentifier:absent];
            id other = [NSClassFromString(@"RBSProcessHandle") handleForPredicate:missing error:&error];
            if (other || error) return 1;
            id connection = [NSClassFromString(@"RBSConnection") sharedInstance];
            id captured = [connection captureStateForSubsystem:@"RuntimeBoard test" error:&error];
            if (captured || ![error.domain isEqual:NSPOSIXErrorDomain] || error.code != ENOTSUP)
                return 1;
            dprintf(1, "PASS RuntimeBoard native client pid=%d\n", getpid());
            return 0;
        }
        handles = [NSMutableDictionary dictionary];
        xpc_connection_t (*create)(const char *,dispatch_queue_t,uint64_t) =
            dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
        if (!create) return 2;
        dispatch_queue_t queue = dispatch_get_main_queue();
        __attribute__((objc_precise_lifetime)) xpc_connection_t listener =
            create("com.apple.runningboard", queue, XPC_CONNECTION_MACH_SERVICE_LISTENER);
        if (!listener) return 2;
        xpc_connection_set_event_handler(listener, ^(xpc_object_t connection) {
            if (xpc_get_type(connection) != XPC_TYPE_CONNECTION) return;
            xpc_connection_t peer = (xpc_connection_t)connection;
            xpc_connection_set_target_queue(peer, queue);
            xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
                @autoreleasepool {
                    if (xpc_get_type(event) == XPC_TYPE_DICTIONARY)
                        handleRequest(peer, event);
                    else if (event == XPC_ERROR_CONNECTION_INVALID) {
                        id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
                        [handles removeObjectForKey:@([token pid])];
                    }
                }
            });
            xpc_connection_activate(peer);
        });
        xpc_connection_activate(listener);
        dispatch_main();
    }
}
