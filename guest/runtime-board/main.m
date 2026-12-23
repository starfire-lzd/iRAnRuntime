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
- (id)target;
- (NSArray *)attributes;
+ (id)identifierWithClientPid:(pid_t)pid;
- (id)sourceEnvironment;
- (id)endowmentNamespace;
- (id)encodedEndowment;
- (id)endowment;
- (id)key;
- (id)environment;
- (id)_initWithNamespace:(id)name environment:(id)environment encodedEndowment:(id)data;
- (void)setEndowmentInfos:(NSSet *)infos;
- (void)setEndowmentNamespaces:(NSSet *)names;
- (id)process;
- (id)context;
- (id)explanation;
+ (id)targetWithProcessIdentity:(id)identity;
+ (id)descriptorWithIdentifier:(id)identifier target:(id)target explanation:(id)explanation attributes:(NSArray *)attributes;
- (id)identity;
- (NSString *)embeddedApplicationIdentifier;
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
    RBRecord app = {.role = RB_APP, .pid = pid};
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
// The requester owns each assertion, even when its target is a child process.
static NSMutableDictionary<NSNumber *, NSMutableDictionary *> *grants;
static NSMutableDictionary<NSNumber *, NSMutableDictionary *> *savedEndowments;

// Resolve inheritance against live grants so invalidating a source also
// removes its endowments from descendant environments.
static NSSet *endowmentsForProcess(NSNumber *pid) {
    NSMutableSet *infos = [NSMutableSet set];
    NSMutableArray *descriptors = [NSMutableArray array];
    for (NSDictionary *owned in grants.allValues)
        for (NSObject *descriptor in owned.allValues)
            if ([[descriptor target] matchesProcess:handles[pid]])
                [descriptors addObject:descriptor];
    // Each pass resolves one more generation, starting with direct grants.
    for (NSUInteger depth = 0; depth < descriptors.count; ++depth) {
        NSArray *sources = infos.allObjects;
        for (id descriptor in descriptors) {
            for (id grant in [descriptor attributes]) {
                if (![grant respondsToSelector:@selector(endowmentNamespace)]) continue;
                id sourceEnvironment = [grant isKindOfClass:NSClassFromString(@"RBSHereditaryGrant")]
                    ? [grant sourceEnvironment] : nil;
                id name = [grant endowmentNamespace];
                id environment = [[descriptor target] environment];
                if (!sourceEnvironment) {
                    if (depth != 0) continue;
                    id info = [[NSClassFromString(@"RBSProcessEndowmentInfo") alloc]
                        _initWithNamespace:name environment:environment encodedEndowment:[grant encodedEndowment]];
                    if (info) [infos addObject:info];
                    continue;
                }
                for (id source in sources) {
                    if (![[source environment] isEqual:sourceEnvironment] ||
                        ![[source endowmentNamespace] isEqual:name]) continue;
                    id info = [[NSClassFromString(@"RBSProcessEndowmentInfo") alloc]
                        _initWithNamespace:name environment:environment
                        encodedEndowment:[grant encodedEndowment] ?: [source encodedEndowment]];
                    if (info) [infos addObject:info];
                }
            }
        }
        if (infos.count == sources.count) break;
    }
    return infos;
}

static void sendResponse(xpc_connection_t peer, xpc_object_t reply, id value, int error, id launchContext) {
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
        if (!error && value && [[launchContext attributes] count]) {
            id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
            NSNumber *owner = @([token pid]);
            id key = [NSClassFromString(@"RBSAssertionIdentifier") identifierWithClientPid:owner.intValue];
            id target = [NSClassFromString(@"RBSTarget") targetWithProcessIdentity:[(NSObject *)launchContext identity]];
            id descriptor = [NSClassFromString(@"RBSAssertionDescriptor") descriptorWithIdentifier:key
                target:target explanation:[launchContext explanation] attributes:[launchContext attributes]];
            if (descriptor && handles[owner]) {
                if (!grants[owner]) grants[owner] = [NSMutableDictionary dictionary];
                grants[owner][key] = descriptor;
                [encoder encodeObject:key forKey:@"assertion-identifier"];
            }
        }
        [encoder _finishCoding];
    }
    xpc_connection_send_message(peer, reply);
}

// The child handshakes on this same queue. Complete the launch only once its
// actual process handle is available, without blocking incoming XPC messages.
static NSMutableArray *launchReplies;
static NSString *alternateBundle;

static void finishLaunch(id handle, int error) {
    NSArray *callbacks = [launchReplies copy];
    launchReplies = nil;
    for (void (^callback)(id, int) in callbacks) callback(handle, error);
}

static void requestLaunch(xpc_connection_t peer, xpc_object_t reply, id launchContext) {
    const char *bundle = alternateBundle.UTF8String;
    size_t length = strlen(bundle) + 1;
    if (length >= RB_LAUNCH_PAYLOAD_MAX) {
        sendResponse(peer, reply, nil, EINVAL, nil);
        return;
    }
    if (!launchReplies) launchReplies = [NSMutableArray array];
    [launchReplies addObject:[^(id handle, int error) {
        sendResponse(peer, reply, handle, error, launchContext);
    } copy]];
    if (launchReplies.count > 1) return;

    struct { mach_msg_header_t header; char bundle[RB_LAUNCH_PAYLOAD_MAX]; } msg = {0};
    msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    msg.header.msgh_remote_port = bootstrap_port;
    msg.header.msgh_size = sizeof(msg.header) + length;
    msg.header.msgh_id = RB_LAUNCH_APP;
    memcpy(msg.bundle, bundle, length);
    if (mach_msg(&msg.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, msg.header.msgh_size,
                 0, MACH_PORT_NULL, 1000, MACH_PORT_NULL) != KERN_SUCCESS) {
        finishLaunch(nil, EIO);
        return;
    }
    NSArray *batch = launchReplies;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (batch == launchReplies) finishLaunch(nil, ETIMEDOUT);
    });
}

static BOOL alternateIdentity(id identity) {
    return alternateBundle.length && [identity respondsToSelector:@selector(embeddedApplicationIdentifier)] &&
        [alternateBundle isEqual:[identity embeddedApplicationIdentifier]];
}

static void handleRequest(xpc_connection_t peer, xpc_object_t message) {
    const char *selector = xpc_dictionary_get_string(message, "rbs_selector");
    if (!selector) return;
    id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
    NSNumber *pid = @([token pid]);
    NSString *op = @(selector);
    xpc_object_t reply = xpc_dictionary_create_reply(message);
    id value = nil, launchContext = nil;
    int error = 0;
    if ([op isEqual:@"handshakeWithRequest:"]) {
        id handle = processHandle(peer);
        if (handle && [handle pid] == pid.intValue) {
            handles[pid] = handle;
            if (launchReplies && alternateIdentity([(NSObject *)handle identity]))
                finishLaunch(handle, 0);
            value = [NSClassFromString(@"RBSHandshakeResponse") new];
            [value setHandle:handle];
            [value setAssertionErrorsByOldIdentifier:@{}];
            [value setAssertionIdentifiersByOldIdentifier:@{}];
        } else error = ESRCH;
    } else if (!handles[pid]) {
        error = ENOTCONN;
    } else if ([op isEqual:@"saveEndowment:withError:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        NSObject *saved = [decoder decodeObjectOfClass:NSClassFromString(@"RBSSavedEndowment")
                                              forKey:@"rbs_argument_0"];
        id key = [saved key];
        if (!key || ![saved endowment]) error = EINVAL;
        else {
            if (!savedEndowments[pid]) savedEndowments[pid] = [NSMutableDictionary dictionary];
            savedEndowments[pid][key] = [saved endowment];
            value = @YES;
        }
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
            id state = [NSClassFromString(@"RBSProcessState") untrackedRunningStateforProcess:handle];
            NSSet *infos = endowmentsForProcess(@([handle pid]));
            if (infos.count) {
                [state setEndowmentInfos:infos];
                [state setEndowmentNamespaces:[infos valueForKey:@"endowmentNamespace"]];
            }
            [states addObject:state];
        }
        if ([op hasPrefix:@"states"]) value = states;
    } else if ([op isEqual:@"acquireAssertionWithDescriptor:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        NSObject *descriptor = [decoder decodeObjectOfClass:NSClassFromString(@"RBSAssertionDescriptor")
                                                   forKey:@"rbs_argument_0"];
        NSArray *attributes = [descriptor attributes];
        id target = [descriptor target];
        if (!attributes.count) error = EINVAL;
        else if (![target matchesProcess:handles[pid]]) {
            RBRecord host = {.role = RB_HOST}, foreground = {.role = RB_APP};
            BOOL sceneHost = !rb_call(RB_QUERY, &host, 0) && host.pid == pid.intValue;
            BOOL workspace = !rb_call(RB_QUERY, &foreground, 0) &&
                foreground.pid == pid.intValue && foreground.state == RB_FOREGROUND;
            error = EPERM;
            for (NSObject *handle in handles.allValues) {
                if (![target matchesProcess:handle]) continue;
                RBRecord app = {.role = RB_APP, .pid = [handle pid]};
                if ((sceneHost || (workspace && alternateIdentity([handle identity]))) &&
                    !rb_call(RB_QUERY, &app, 0) && app.pid == [handle pid])
                    error = 0;
                break;
            }
        }
        for (id grant in attributes) {
            if (error) break;
            if ([grant isKindOfClass:NSClassFromString(@"RBSDomainAttribute")]) continue;
            BOOL inherited = [grant isKindOfClass:NSClassFromString(@"RBSHereditaryGrant")];
            if (!inherited && ![grant isKindOfClass:NSClassFromString(@"RBSEndowmentGrant")]) {
                fprintf(stderr, "RuntimeBoardXPC unsupported attribute=%s count=%lu\n",
                    NSStringFromClass([grant class]).UTF8String, (unsigned long)attributes.count);
                error = ENOTSUP;
            } else if (![grant endowmentNamespace] || (![grant encodedEndowment] && !(inherited && [grant sourceEnvironment]))) {
                error = EINVAL;
            }
        }
        if (!error) {
            value = [NSClassFromString(@"RBSAssertionIdentifier") identifierWithClientPid:pid.intValue];
            if (!value) error = EINVAL;
            else {
                if (!grants[pid]) grants[pid] = [NSMutableDictionary dictionary];
                grants[pid][value] = descriptor;
            }
        }
    } else if ([op isEqual:@"async_invalidateAssertionWithIdentifier:"] ||
               [op isEqual:@"void_invalidateAssertionWithIdentifier:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id key = [decoder decodeObjectOfClass:NSClassFromString(@"RBSAssertionIdentifier") forKey:@"rbs_argument_0"];
        if (!key || !grants[pid][key]) error = ENOENT;
        else [grants[pid] removeObjectForKey:key];
    } else if ([op isEqual:@"executeLaunchRequest:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id request = [decoder decodeObjectOfClass:NSClassFromString(@"RBSLaunchRequest") forKey:@"rbs_argument_0"];
        RBRecord host = {.role = RB_HOST}, app = {.role = RB_APP};
        launchContext = [request context];
        id target = [(NSObject *)launchContext identity];
        if (rb_call(RB_QUERY, &host, 0) || rb_call(RB_QUERY, &app, 0) || app.state != RB_FOREGROUND) {
            error = EPERM;
        } else if (host.pid == pid.intValue) {
            for (NSObject *handle in handles.allValues) {
                if (![[handle identity] isEqual:target]) continue;
                RBRecord child = {.role = RB_APP, .pid = [handle pid]};
                if (!rb_call(RB_QUERY, &child, 0) && child.pid == [handle pid]) value = handle;
                break;
            }
            if (!value) error = ESRCH;
        } else if (pid.intValue == app.pid && alternateIdentity(target) && reply) {
            for (id handle in handles.allValues) {
                if ([[(NSObject *)handle identity] isEqual:target]) {
                    value = handle;
                    break;
                }
            }
            if (!value) {
                requestLaunch(peer, reply, launchContext);
                return;
            }
        } else {
            dprintf(2, "RuntimeBoard launch target=%s caller=%d foreground=%d\n",
                    [[target description] UTF8String], pid.intValue, app.pid);
            error = EPERM;
        }
    } else {
        error = ENOTSUP;
    }
    dprintf(2, "RuntimeBoardXPC pid=%d op=%s result=%d type=%s\n", pid.intValue,
            selector, error, value ? object_getClassName(value) : "-");
    sendResponse(peer, reply, value, error, launchContext);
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
        const char *alternate = getenv("RUNTIME_ALTERNATE_BUNDLE");
        if (alternate) alternateBundle = @(alternate);
        handles = [NSMutableDictionary dictionary];
        grants = [NSMutableDictionary dictionary];
        savedEndowments = [NSMutableDictionary dictionary];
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
                        [grants removeObjectForKey:@([token pid])];
                        [savedEndowments removeObjectForKey:@([token pid])];
                    }
                }
            });
            xpc_connection_activate(peer);
        });
        xpc_connection_activate(listener);
        dispatch_main();
    }
}
