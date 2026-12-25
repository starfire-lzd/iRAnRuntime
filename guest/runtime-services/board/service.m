// SPDX-License-Identifier: GPL-3.0-or-later
#import "service.h"
#import "interfaces.h"
#import "execution.h"
#ifdef RUNTIME_BUILTIN_SERVICE
#import "../permissions/service.h"
#import "../location/source.h"
static id hardwareObserver;
#endif
#import "../../xpc/listener.h"
#import <dlfcn.h>

static RuntimeXpcListener *listener;
static dispatch_queue_t boardQueue;
static dispatch_group_t initializing;
static char queueKey;
static NSMutableDictionary<NSString *, dispatch_block_t> *launchTimeouts;
static NSMutableDictionary<NSNumber *, NSNumber *> *peerReferences;

static NSMutableDictionary<NSNumber *, NSString *> *viewServices;
static NSMutableDictionary<NSNumber *, id> *extensionIdentities;
static NSMutableDictionary<NSNumber *, NSString *> *extensionServices;
static NSMutableDictionary<NSNumber *, NSNumber *> *extensionHosts;
static void finishLaunch(NSString *bundle, id handle, int error);

static NSString *processPath(pid_t pid) {
    int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
    char path[4096] = {0};
    if (pid <= 0 || !pathForPID || pathForPID(pid, path, sizeof path) < 0 || !path[0])
        return nil;
    return @(path);
}

static id processHandle(id token) {
    pid_t pid = [token pid];
    NSString *executable = processPath(pid);
    if (!executable) return nil;
    // FrontBoard needs a stable job identity to reconnect its registered workspaces.
    RBRecord host = {.role = RB_HOST};
    BOOL sceneHost = !rb_call(RB_QUERY, &host, 0) && host.pid == pid && host.state != RB_EXITED;
    Class identities = NSClassFromString(@"RBSProcessIdentity");
    id identity = sceneHost ? [identities identityForDaemonJobLabel:@RB_SCENE_SERVICE] :
        [identities identityForExecutablePath:executable pid:pid auid:[token realToken].val[0]];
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
    if ([directory.pathExtension isEqual:@"appex"] && extensionIdentities[@(pid)])
        identity = extensionIdentities[@(pid)];
    id key = [NSClassFromString(@"RBSProcessIdentifier") identifierWithPid:pid];
    id instance = [NSClassFromString(@"RBSProcessInstance") instanceWithIdentifier:key identity:identity];
    return [[NSClassFromString(@"RBSProcessHandle") alloc]
        initWithInstance:instance auditToken:token bundleData:nil manageFlags:0
        beforeTranslocationBundlePath:nil executablePath:executable cache:YES];
}

static NSMutableDictionary<NSNumber *, id> *handles;
static NSMutableDictionary<NSNumber *, id> *observedHandles;

static id handleForRecord(RBRecord record) {
    if (record.pid <= 0 || record.state == RB_EXITED ||
        record.audit.val[5] != (uint32_t)record.pid) return nil;
    for (unsigned source = 0; source < 2; ++source) {
        NSObject *handle = (source ? observedHandles : handles)[@(record.pid)];
        if (!handle) continue;
        audit_token_t audit = [handle auditToken];
        if (audit.val[5] == record.audit.val[5] && audit.val[7] == record.audit.val[7]) return handle;
    }
    return nil;
}

// RBSTarget asks this daemon-side class to resolve endpoint targets while decoding.
@interface RBLaunchdProperties : NSObject
+ (id)processIdentityForEndpoint:(xpc_object_t)endpoint;
@end

@implementation RBLaunchdProperties
+ (id)processIdentityForEndpoint:(xpc_object_t)endpoint {
    if (!endpoint || xpc_get_type(endpoint) != XPC_TYPE_ENDPOINT) return nil;
    mach_port_t (*copyPort)(xpc_object_t) =
        dlsym(RTLD_DEFAULT, "xpc_endpoint_copy_listener_port_4sim");
    if (!copyPort) return nil;
    mach_port_t port = copyPort(endpoint);
    if (!MACH_PORT_VALID(port)) return nil;
    RBRecord record = {0};
    int error = rb_endpoint_query(port, &record);
    mach_port_deallocate(mach_task_self(), port);
    if (error) return nil;
    return [(NSObject *)handleForRecord(record) identity];
}
@end

// The requester owns each assertion, even when its target is a child process.
static NSMutableDictionary<NSNumber *, NSMutableDictionary *> *grants;
static NSMutableDictionary<NSNumber *, NSMutableDictionary *> *savedEndowments;
static NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *launchReplies;

static NSString *applicationIdentifier(id identity) {
    return [identity respondsToSelector:@selector(embeddedApplicationIdentifier)]
        ? [identity embeddedApplicationIdentifier] : nil;
}

// The XPC queue owns the link from an RBS identifier to the manager's generation-bound token.
static NSMutableDictionary *executionGrants;
static NSMutableSet *expirationWarnings;


// BKSProcessAssertion reasons from 24B156. Event processing never grants permanent execution.
static int legacyOperation(id<RuntimeLegacyAttribute> attribute) {
    if (!([attribute flags] & 1)) return 0;
    switch ([attribute reason]) {
        case 1: return RB_AUDIO_GRANT;
        case 2: case 21: return RB_LOCATION_PROCESSING;
        case 3: return RB_ACCESSORY;
        case 4: return RB_GRANT;
        case 5: return RB_BLUETOOTH;
        case 7: return RB_BACKGROUND_UI;
        case 8: return RB_INTERAPP_AUDIO;
        case 9: return RB_VIEW_SERVICE;
        case 12: return RB_VOIP;
        case 13: return RB_EXTENSION;
        case 19: return RB_WORKOUT;
        case 23: return RB_RECORDING;
        default: return 0;
    }
}

static BOOL mediaPlayback(NSObject *attribute) {
    return [attribute isKindOfClass:NSClassFromString(@"RBSDomainAttribute")] &&
        [[attribute domain] isEqual:@"com.apple.mediaexperience"] && [[attribute name] isEqual:@"MediaPlayback"];
}

static BOOL resourceAttribute(NSObject *attribute) {
    return [attribute isKindOfClass:NSClassFromString(@"RBSDurationAttribute")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSCPUAccessGrant")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSSuspendableCPUGrant")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSGPUAccessGrant")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSJetsamPriorityGrant")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSResistTerminationGrant")] ||
        [attribute isKindOfClass:NSClassFromString(@"RBSCPUMaximumUsageLimitation")];
}

static int resourceDemand(NSArray *attributes, int *operation, RBDemand *demand) {
    for (NSObject *attribute in attributes) {
        id<RuntimeResourceAttribute> resource = (id)attribute;
        if ([attribute isKindOfClass:NSClassFromString(@"RBSDurationAttribute")]) {
            id<RuntimeDurationAttribute> duration = (id)attribute;
            if (duration.startPolicy != 1 || duration.endPolicy != 1) return ENOTSUP;
            double lifetime = duration.invalidationDuration, warning = duration.warningDuration;
            if (demand->duration_ms || !(lifetime >= 0.001 && lifetime <= 30 &&
                warning >= 0 && warning < lifetime)) return EINVAL;
            demand->duration_ms = (uint32_t)(lifetime * 1000);
            demand->warning_ms = (uint32_t)(warning * 1000);
        } else if ([attribute isKindOfClass:NSClassFromString(@"RBSGPUAccessGrant")]) {
            demand->effects |= RB_EFFECT_GPU;
        } else if ([attribute isKindOfClass:NSClassFromString(@"RBSResistTerminationGrant")]) {
            demand->effects |= RB_EFFECT_PROTECT;
        } else if ([attribute isKindOfClass:NSClassFromString(@"RBSJetsamPriorityGrant")]) {
            NSInteger band = resource.band;
            if (band < 0 || band > 100) return EINVAL;
            if ((uint32_t)band > demand->memory_priority) demand->memory_priority = (uint32_t)band;
        } else if ([attribute isKindOfClass:NSClassFromString(@"RBSCPUMaximumUsageLimitation")]) {
            // ikernel accounts total process CPU with a 100 ms burst window.
            if (resource.violationPolicy || resource.duration != 0.1) return ENOTSUP;
            NSUInteger percent = resource.percentage;
            if (!percent || percent > 100) return EINVAL;
            if (!demand->cpu_max_percent || percent < demand->cpu_max_percent)
                demand->cpu_max_percent = (uint32_t)percent;
        } else if ([attribute isKindOfClass:NSClassFromString(@"RBSCPUAccessGrant")] && resource.preventsSuspension) {
            if (!*operation) *operation = RB_GRANT;
        }
    }
    if (demand->effects || demand->memory_priority || demand->cpu_max_percent || demand->duration_ms) {
        if (!*operation) *operation = RB_RESOURCE;
        if (!rb_timed_operation(*operation)) return EINVAL;
    }
    return 0;
}

static int attributeOperation(NSObject *attribute) {
    if (mediaPlayback(attribute)) return RB_AUDIO_GRANT;
    if ([attribute isKindOfClass:NSClassFromString(@"RBSPreventIdleSleepGrant")]) return RB_IDLE_GRANT;
    if ([attribute isKindOfClass:NSClassFromString(@"RBSPrefetchPageAttribute")]) return RB_PREFETCH;
    if ([attribute isKindOfClass:NSClassFromString(@"RBSLegacyAttribute")])
        return legacyOperation((id)attribute);
    if (![attribute isKindOfClass:NSClassFromString(@"RBSDomainAttribute")]) return 0;
    NSString *domain = [attribute domain], *name = [attribute name];
    if ([domain isEqual:@"com.apple.common"] &&
        ([name isEqual:@"FinishTaskUninterruptable"] || [name isEqual:@"FinishTaskInterruptable"] ||
         [name isEqual:@"FinishTaskCanSleep"])) return RB_GRANT;
    if ([domain isEqual:@"com.apple.common"] && [name isEqual:@"BasicAngelIPC"]) return 0;
    if ([domain isEqual:@"com.apple.browserenginekit"]) {
        // The host scene supplies foreground execution. Only background work needs a timed grant.
        if ([name isEqual:@"Foreground"] || [name isEqual:@"Suspended"]) return 0;
        if ([name isEqual:@"Background"]) return RB_EXTENSION;
    }
    if ([domain isEqual:@"com.apple.extensionkit"] &&
        ([name isEqual:@"BackgroundAppExtension"] || [name isEqual:@"HandleMessage"])) return RB_EXTENSION;
    if ([domain isEqual:@"com.apple.uikit"] && [name isEqual:@"ViewService-ExtensionSession"]) return RB_VIEW_SERVICE;
    if ([domain isEqual:@"com.apple.UIKit.KeyboardManagement.xpc"] && [name isEqual:@"Arbiter"]) return 0;
    if ([domain isEqual:@"com.apple.pagein-prefetching"] && [name isEqual:@"LaunchPrefetch"]) return RB_PREFETCH;
    if ([domain isEqual:@"com.apple.frontboard"] && [name isEqual:@"SystemShell-PreventIdleSleep"]) return RB_IDLE_GRANT;
    // These workspace attributes describe a scene. SceneHost reports visibility separately.
    if ([domain isEqual:@"com.apple.frontboard"]) {
        if ([@[@"WorkspaceEndpointInjection", @"AfterLife-Subordinate", @"AfterLife-Interrupted", @"SystemShell",
               @"SystemShell-Initialize", @"SuspendableBootstrapping"] containsObject:name]) return 0;
        for (NSString *prefix in @[@"SuspendableRole-", @"SuspendableLPRunReason-", @"SuspendableJetsamPriority-"])
            if ([name hasPrefix:prefix] && name.length > prefix.length) return 0;
    }
    dprintf(2, "RuntimeBoard unsupported domain=%s name=%s\n", domain.UTF8String, name.UTF8String);
    return -ENOTSUP;
}

static int executionPolicy(NSArray *attributes) {
    int operation = 0;
    BOOL conflict = NO;
    for (NSObject *attribute in attributes) {
        int next = attributeOperation(attribute);
        if (next < 0) return next;
        if (!next) continue;
        if (operation && operation != next) conflict = YES;
        operation = next;
    }
    return conflict ? -EINVAL : operation;
}

static int watchProcesses(void);

static int storeGrant(NSNumber *owner, id key, NSObject *descriptor, pid_t target) {
    NSArray *attributes = [descriptor attributes];
    int operation = executionPolicy(attributes);
    if (operation < 0) return -operation;
    RBDemand demand = {0};
    int invalid = resourceDemand(attributes, &operation, &demand);
    if (invalid) return invalid;
    for (NSObject *attribute in attributes) {
        if (![attribute isKindOfClass:NSClassFromString(@"RBSDomainAttribute")] ||
            ![[attribute domain] isEqual:@"com.apple.UIKit.KeyboardManagement.xpc"]) continue;
        RBRecord host = {.role = RB_HOST};
        if (attributes.count != 1 || rb_call(RB_QUERY, &host, 0) ||
            host.pid != owner.intValue || host.state == RB_EXITED) return EPERM;
    }
    // A decoded retransmission has a new object identity. Native descriptors implement isEqual:.
    // Attribute changes use a new assertion; reusing a live identifier cannot renew its deadline.
    if (grants[owner][key]) return [grants[owner][key] isEqual:descriptor] ? 0 : EINVAL;
    if (executionGrants[key]) return EINVAL;
    // The assertion belongs to the audio server, not to the app it keeps running.
    for (NSObject *attribute in attributes) {
        if (!mediaPlayback(attribute)) continue;
        if (attributes.count != 1 || owner.intValue == target ||
            ![processPath(owner.intValue) isEqual:@"/usr/libexec/audiomxd"]) return EPERM;
    }
#ifdef RUNTIME_BUILTIN_SERVICE
    if (operation == RB_RECORDING || operation == RB_WORKOUT || operation == RB_BLUETOOTH) {
        if (!runtime_hardware_allowed(operation, runtime_location_source_state())) return EPERM;
        if (operation == RB_RECORDING && !runtime_declares_usage(target, @"NSMicrophoneUsageDescription")) return EPERM;
        if (operation == RB_WORKOUT && !runtime_declares_usage(target, @"NSMotionUsageDescription")) return EPERM;
        if (operation == RB_BLUETOOTH && !runtime_declares_usage(target, @"NSBluetoothAlwaysUsageDescription") &&
            !runtime_declares_usage(target, @"NSBluetoothPeripheralUsageDescription")) return EPERM;
    }
#else
    if (operation == RB_RECORDING || operation == RB_WORKOUT || operation == RB_BLUETOOTH) return EPERM;
#endif
    // Extensions have no application scene. Charge their launch and view
    // assertions to the host while retaining the child as the RBS target.
    NSNumber *extensionHost = extensionHosts[@(target)];
    if (extensionHost && operation) {
        if (operation != RB_EXTENSION && operation != RB_VIEW_SERVICE && operation != RB_GRANT)
            return EPERM;
        target = extensionHost.intValue;
        if (operation == RB_GRANT) operation = RB_EXTENSION;
    }
    if (operation == RB_PREFETCH) {
        if (target != owner.intValue) return EPERM;
        RBRecord app = {.role = RB_APP, .pid = target};
        int error = rb_call(RB_QUERY, &app, 0);
        if (error) return error;
        app.state = owner.intValue;
        if ((error = rb_call(RB_PREFETCH, &app, 0))) return error;
    } else if (operation) {
        RBRecord app = {.role = operation == RB_IDLE_GRANT ? RB_HOST : RB_APP, .pid = target};
        int error = rb_call(RB_QUERY, &app, 0);
        if (!error && app.pid == target && app.state != RB_EXITED) {
            if (rb_timed_operation(operation) && (error = watchProcesses())) return error;
            ExecutionGrant grant;
            app.demand = demand;
            error = runtime_execution_acquire(app, owner.intValue, operation, &grant);
            if (error) return error;
            executionGrants[key] = [NSValue valueWithBytes:&grant objCType:@encode(ExecutionGrant)];
            dprintf(2, "RuntimeBoard grant owner=%d target=%d generation=%u token=%d op=%d\n",
                    grant.owner, target, grant.generation, grant.token, operation);
        } else if (operation != RB_GRANT || applicationIdentifier([(NSObject *)handles[@(target)] identity])) {
            return error ?: ESRCH;
        }
    }
    if (!grants[owner]) grants[owner] = [NSMutableDictionary dictionary];
    grants[owner][key] = descriptor;
    return 0;
}

static int revokeExecution(id key) {
    NSValue *stored = executionGrants[key];
    if (!stored) return 0;
    ExecutionGrant grant;
    [stored getValue:&grant size:sizeof grant];
    int error = runtime_execution_release(grant);
    if (error) return error;
    [executionGrants removeObjectForKey:key];
    [expirationWarnings removeObject:key];
    dprintf(2, "RuntimeBoard revoke owner=%d target=%d generation=%u token=%d\n",
            grant.owner, grant.target, grant.generation, grant.token);
    return 0;
}

static void cancelLaunchTimeout(NSString *bundle) {
    dispatch_block_t timeout = launchTimeouts[bundle];
    if (timeout) dispatch_block_cancel(timeout);
    [launchTimeouts removeObjectForKey:bundle];
}

static void notifyAssertion(NSNumber *owner, id key, BOOL expired, int error);

static void revokeTargetGrants(id handle) {
    if (!handle) return;
    for (NSNumber *owner in grants.allKeys) {
        NSMutableDictionary *owned = grants[owner];
        for (id key in [owned.allKeys copy])
            if ([[owned[key] target] matchesProcess:handle]) {
                revokeExecution(key);
                [owned removeObjectForKey:key];
                notifyAssertion(owner, key, YES, ESRCH);
            }
    }
}

static void forgetProcess(NSNumber *pid) {
    id handle = handles[pid] ?: observedHandles[pid];
    for (id key in grants[pid]) revokeExecution(key);
    revokeTargetGrants(handle);
    [handles removeObjectForKey:pid];
    [grants removeObjectForKey:pid];
    [savedEndowments removeObjectForKey:pid];
    for (NSString *bundle in [launchReplies.allKeys copy]) {
        NSMutableArray *pending = launchReplies[bundle];
        for (NSDictionary *entry in [pending copy])
            if ([entry[@"owner"] isEqual:pid]) [pending removeObject:entry];
        if (!pending.count) {
            cancelLaunchTimeout(bundle);
            [launchReplies removeObjectForKey:bundle];
        }
    }
}

static BOOL liveApplication(id handle) {
    RBRecord app = {.role = RB_APP, .pid = [handle pid]};
    if (handle && app.pid > 0 && !rb_call(RB_QUERY, &app, 0) &&
        app.pid == [handle pid] && app.state != RB_EXITED) return YES;
    if (handle) forgetProcess(@([handle pid]));
    return NO;
}

static int registeredApplication(NSString *bundle) {
    const char *identifier = bundle.UTF8String;
    if (!identifier || !identifier[0] || strlen(identifier) >= RB_LAUNCH_PAYLOAD_MAX) return EINVAL;
    RBRecord app = {.role = RB_APP};
    memcpy(app.bundle, identifier, strlen(identifier) + 1);
    return rb_call(RB_CAN_LAUNCH, &app, 0);
}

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

// Accessed only on the board listener queue. The client fans a batch out to its monitors.
@interface BoardSubscriptions : NSObject
@property(nonatomic, strong) xpc_connection_t connection;
@property(nonatomic, strong) NSNumber *ownerPID;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *monitors;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, id> *deaths;
@end
@implementation BoardSubscriptions
@end

static NSMutableArray<BoardSubscriptions *> *subscriptions;
static NSMutableDictionary<NSNumber *, NSNumber *> *generations;
static mach_port_t changePort;

static BoardSubscriptions *subscriptionsFor(xpc_connection_t peer, BOOL create) {
    for (BoardSubscriptions *entry in subscriptions)
        if (entry.connection == peer) return entry;
    if (!create) return nil;
    BoardSubscriptions *entry = [BoardSubscriptions new];
    entry.connection = peer;
    entry.monitors = [NSMutableDictionary dictionary];
    entry.deaths = [NSMutableDictionary dictionary];
    [subscriptions addObject:entry];
    return entry;
}

static id processState(id handle, RBRecord record) {
    int status = record.state;
    id state = [NSClassFromString(@"RBSProcessState") stateWithProcess:handle];
    // RunningBoardServices 24B156: terminated, running, running-suspended, running-active.
    [state setTaskState:status == RB_EXITED ? 1 : status == RB_SUSPENDED ? 3 :
        status == RB_FOREGROUND ? 4 : 2];
    if (status != RB_EXITED) {
        NSSet *infos = endowmentsForProcess(@([handle pid]));
        if (infos.count) [state setEndowmentInfos:infos];
        NSSet *names = [infos valueForKey:@"endowmentNamespace"];
        if (record.visible) names = [names setByAddingObject:@"com.apple.frontboard.visibility"];
        if (names.count) [state setEndowmentNamespaces:names];
    }
    return state;
}

static void sendStates(BoardSubscriptions *entry, NSArray *states) {
    if (!states.count) return;
    id message = [NSClassFromString(@"RBSXPCMessage")
        messageForMethod:NSSelectorFromString(@"async_observedProcessStatesDidChange:completion:")
        varguments:states, nil];
    [message sendToConnection:entry.connection completion:^(id reply) { (void)reply; }];
}

static BOOL currentRecord(NSObject *handle, RBRecord *record) {
    pid_t pid = [handle pid];
    *record = (RBRecord){.role = RB_BY_PID, .pid = pid};
    return pid > 0 && !rb_call(RB_QUERY, record, 0) && record->pid == pid && record->state != RB_EXITED;
}

// 24B156 RBSConnection forwards these messages to the assertion's native handlers.
static void notifyAssertion(NSNumber *owner, id key, BOOL expired, int error) {
    for (BoardSubscriptions *entry in subscriptions) {
        if (![entry.ownerPID isEqual:owner]) continue;
        id message;
        if (expired) {
            NSError *failure = [NSError errorWithDomain:NSPOSIXErrorDomain code:error userInfo:nil];
            message = [NSClassFromString(@"RBSXPCMessage")
                messageForMethod:NSSelectorFromString(@"async_assertionsDidInvalidate:withError:")
                varguments:@[key], failure, nil];
        } else {
            message = [NSClassFromString(@"RBSXPCMessage")
                messageForMethod:NSSelectorFromString(@"async_assertionWillInvalidate:")
                varguments:key, nil];
        }
        [message sendToConnection:entry.connection completion:^(id reply) { (void)reply; }];
    }
}

#ifdef RUNTIME_BUILTIN_SERVICE
static void hardwareChanged(NSDictionary *state) {
    for (id key in executionGrants.allKeys) {
        ExecutionGrant grant;
        [executionGrants[key] getValue:&grant size:sizeof grant];
        if (runtime_hardware_allowed(grant.operation, state) || revokeExecution(key)) continue;
        [grants[@(grant.owner)] removeObjectForKey:key];
        notifyAssertion(@(grant.owner), key, YES, EPERM);
    }
}
#endif

static void taskDeadline(RBRecord event) {
    for (id key in executionGrants.allKeys) {
        ExecutionGrant grant;
        [executionGrants[key] getValue:&grant size:sizeof grant];
        if (!rb_timed_operation(grant.operation) || grant.token != event.wait_status ||
            grant.target != event.pid || grant.generation != event.generation) continue;
        BOOL expired = event.state == RB_TASK_EXPIRED;
        if (expired) {
            [executionGrants removeObjectForKey:key];
            [grants[@(grant.owner)] removeObjectForKey:key];
            [expirationWarnings removeObject:key];
        } else {
            if ([expirationWarnings containsObject:key]) return;
            [expirationWarnings addObject:key];
        }
        if (!expired) {
            NSObject *descriptor = grants[@(grant.owner)][key];
            for (NSObject *attribute in [descriptor attributes]) {
                // UIKit uses BKS reason 4 as well as the common FinishTask domain.
                if (attributeOperation(attribute) != RB_GRANT) continue;
                for (BoardSubscriptions *entry in subscriptions) {
                    if (entry.ownerPID.intValue != grant.owner) continue;
                    id message = [NSClassFromString(@"RBSXPCMessage")
                        messageForMethod:NSSelectorFromString(@"async_willExpireAssertionsSoon") varguments:nil];
                    [message sendToConnection:entry.connection];
                }
                break;
            }
        }
        notifyAssertion(@(grant.owner), key, expired, ETIMEDOUT);
        dprintf(2, "RuntimeBoard task deadline owner=%d target=%d token=%d expired=%d\n",
                grant.owner, event.pid, grant.token, event.state == RB_TASK_EXPIRED);
        break;
    }
}

static void publishChange(RBRecord record) {
    NSNumber *pid = @(record.pid);
    id handle = observedHandles[pid];
    if (!handle || generations[pid].unsignedIntValue != record.generation) return;
    id state = processState(handle, record);
    id context = nil;
    if (record.state == RB_EXITED)
        context = [NSClassFromString(@"RBSProcessExitContext") exitContextForNamespace:0 code:0 wait4Status:record.wait_status];
    unsigned updates = 0, deaths = 0;
    for (BoardSubscriptions *entry in subscriptions) {
        for (id config in entry.monitors.allValues) {
            if (![config matchesProcess:handle]) continue;
            sendStates(entry, @[state]);
            ++updates;
            break;
        }
        id identifier = entry.deaths[pid];
        if (identifier && context) {
            [entry.deaths removeObjectForKey:pid];
            id message = [NSClassFromString(@"RBSXPCMessage")
                messageForMethod:NSSelectorFromString(@"async_processDidExit:withContext:")
                varguments:identifier, context, nil];
            [message sendToConnection:entry.connection];
            ++deaths;
        }
    }
    if (record.state == RB_EXITED) {
        revokeTargetGrants(handle);
        if (!handles[pid] || handles[pid] == handle) forgetProcess(pid);
        [observedHandles removeObjectForKey:pid];
        [viewServices removeObjectForKey:pid];
        [extensionIdentities removeObjectForKey:pid];
        [extensionServices removeObjectForKey:pid];
        [extensionHosts removeObjectForKey:pid];
        [generations removeObjectForKey:pid];
    }
    dprintf(2, "RuntimeBoard event pid=%d generation=%u state=%d monitors=%u deaths=%u\n",
            record.pid, record.generation, record.state, updates, deaths);
}

static void rememberProcess(id handle, BOOL notify) {
    RBRecord record;
    if (!currentRecord(handle, &record)) return;
    NSNumber *pid = @(record.pid);
    BOOL initial = generations[pid].unsignedIntValue != record.generation;
    observedHandles[pid] = handle;
    generations[pid] = @(record.generation);
    if (initial && notify) publishChange(record);
}

static void observeService(RBRecord record, BOOL notify) {
    NSNumber *pid = @(record.pid);
    if (!record.audit.val[5] || generations[pid].unsignedIntValue == record.generation) return;
    id token = [NSClassFromString(@"BSAuditToken") tokenFromAuditToken:record.audit];
    id handle = handles[pid] ?: processHandle(token);
    if (!handle) return;
    handles[pid] = handle;
    rememberProcess(handle, notify);
    if (extensionIdentities[pid]) finishLaunch([@"extension:" stringByAppendingString:pid.stringValue], handle, 0);
}

static int watchProcesses(void) {
    if (changePort) return 0;
    mach_port_t port;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port)) return ENOMEM;
    RBRecord record = {0};
    int error = rb_call(RB_WATCH_APPS, &record, port);
    if (error) {
        mach_port_mod_refs(mach_task_self(), port, MACH_PORT_RIGHT_RECEIVE, -1);
        return error;
    }
    changePort = port;
    for (NSObject *handle in handles.allValues)
        rememberProcess(handle, NO);
    RBRecord service = {0};
    while (!rb_call(RB_NEXT_SERVICE, &service, 0)) observeService(service, NO);
    dispatch_queue_t queue = boardQueue;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        RBRecord change;
        while (!rb_receive(port, RB_CHANGE, &change, 0)) {
            dispatch_async(queue, ^{
                if (changePort != port) return;
                if (change.state == RB_TASK_EXPIRING || change.state == RB_TASK_EXPIRED) taskDeadline(change);
                else if (change.role != RB_APP && change.state == RB_RUNNING) observeService(change, YES);
                else publishChange(change);
            });
        }
    });
    return 0;
}

extern kern_return_t bootstrap_look_up(mach_port_t, const char *, mach_port_t *);

// PlugInKit maps the workspace and view service launch identifiers to
// the same listener. Publish both when the child handshakes, before UIKit
// registers its domains. The host receives only the identifiers it requested.
static NSDictionary *viewEndpoints(NSNumber *pid, NSSet *requested) {
    NSString *service = extensionServices[pid] ?: viewServices[pid];
    if (!service) return nil;
    NSMutableSet *identifiers = [NSMutableSet setWithObjects:service, @"com.apple.frontboard.workspace-service", nil];
    if (extensionServices[pid]) [identifiers addObject:[service stringByAppendingString:@".xpc-session"]];
    if (requested) [identifiers intersectSet:requested];
    if (!identifiers.count) return nil;
    NSString *alias = [NSString stringWithFormat:@"runtime.viewservice.%d", pid.intValue];
    mach_port_t port = MACH_PORT_NULL;
    xpc_object_t (*createSend)(mach_port_t) = dlsym(RTLD_DEFAULT, "xpc_mach_send_create");
    if (!createSend || bootstrap_look_up(bootstrap_port, alias.UTF8String, &port)) return nil;
    xpc_object_t send = createSend(port);
    mach_port_deallocate(mach_task_self(), port);
    id endpoint = [[NSClassFromString(@"RBSMachEndpoint") alloc] _initWithName:service nonLaunching:NO port:send];
    if (!endpoint) return nil;
    NSMutableDictionary *endpoints = [NSMutableDictionary dictionary];
    for (NSString *identifier in identifiers) endpoints[identifier] = endpoint;
    return endpoints;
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
        if (!error && value && launchContext && extensionHosts[@([value pid])]) {
            NSSet *requested = [launchContext managedEndpointLaunchIdentifiers];
            NSNumber *child = @([value pid]);
            NSDictionary *endpoints = extensionServices[child] ? viewEndpoints(child, nil) :
                (requested.count ? viewEndpoints(child, requested) : nil);
            if (endpoints) [encoder encodeDictionary:endpoints forKey:@"managed-endpoint-by-launch-identifier"];
        }
        if (!error && value && [[launchContext attributes] count]) {
            id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
            NSNumber *owner = @([token pid]);
            id key = [NSClassFromString(@"RBSAssertionIdentifier") identifierWithClientPid:owner.intValue];
            id target = [NSClassFromString(@"RBSTarget") targetWithProcessIdentity:[(NSObject *)launchContext identity]];
            id descriptor = [NSClassFromString(@"RBSAssertionDescriptor") descriptorWithIdentifier:key
                target:target explanation:[launchContext explanation] attributes:[launchContext attributes]];
            if (descriptor && handles[owner] && !storeGrant(owner, key, descriptor, [value pid])) {
                [encoder encodeObject:key forKey:@"assertion-identifier"];
            }
        }
        [encoder _finishCoding];
    }
    xpc_connection_send_message(peer, reply);
}

// The child handshakes on this same queue. Complete the launch only once its
// actual process handle is available, without blocking incoming XPC messages.
static void finishLaunch(NSString *bundle, id handle, int error) {
    cancelLaunchTimeout(bundle);
    NSArray *callbacks = [launchReplies[bundle] copy];
    [launchReplies removeObjectForKey:bundle];
    for (NSDictionary *entry in callbacks) {
        void (^callback)(id, int) = entry[@"callback"];
        callback(handle, error);
    }
}

static void requestLaunch(xpc_connection_t peer, xpc_object_t reply, id launchContext, NSString *identifier) {
    NSMutableArray *pending = launchReplies[identifier];
    if (!pending) {
        pending = [NSMutableArray array];
        launchReplies[identifier] = pending;
    }
    id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
    [pending addObject:@{@"owner": @([token pid]), @"connection": peer ?: (id)NSNull.null, @"callback": [^(id handle, int error) {
        sendResponse(peer, reply, handle, error, launchContext);
    } copy]}];
    if (pending.count > 1) return;

    if (![identifier hasPrefix:@"extension:"]) {
        const char *bundle = identifier.UTF8String;
        size_t length = strlen(bundle) + 1;
        struct { mach_msg_header_t header; char bundle[RB_LAUNCH_PAYLOAD_MAX]; } msg = {0};
        msg.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
        msg.header.msgh_remote_port = bootstrap_port;
        msg.header.msgh_size = sizeof(msg.header) + length;
        msg.header.msgh_id = RB_LAUNCH_APP;
        memcpy(msg.bundle, bundle, length);
        if (mach_msg(&msg.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, msg.header.msgh_size,
                     0, MACH_PORT_NULL, 1000, MACH_PORT_NULL) != KERN_SUCCESS) {
            finishLaunch(identifier, nil, EIO);
            return;
        }
    }
    __weak NSMutableArray *expected = pending;
    dispatch_block_t timeout = dispatch_block_create(0, ^{
        NSMutableArray *current = expected;
        if (current && current == launchReplies[identifier]) finishLaunch(identifier, nil, ETIMEDOUT);
    });
    launchTimeouts[identifier] = timeout;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), boardQueue, timeout);
}

static int acquireDescriptor(NSNumber *pid, NSObject *descriptor, BOOL restoring, id *result) {
    int error = 0;
    NSArray *attributes = [descriptor attributes];
    id target = [descriptor target];
    pid_t targetPID = pid.intValue;
    BOOL basicAngel = NO;
    for (NSObject *attribute in attributes)
        if ([attribute isKindOfClass:NSClassFromString(@"RBSDomainAttribute")] &&
            [[attribute domain] isEqual:@"com.apple.common"] && [[attribute name] isEqual:@"BasicAngelIPC"])
            basicAngel = YES;
    if (!attributes.count) error = EINVAL;
    else if (basicAngel && attributes.count != 1) error = EPERM;
    else if (basicAngel) {
        RBRecord host = {.role = RB_HOST};
        error = EPERM;
        if (!rb_call(RB_QUERY, &host, 0)) {
            id handle = handleForRecord(host);
            if (handle && [target matchesProcess:handle]) {
                targetPID = host.pid;
                error = 0;
            }
        }
    } else if (![target matchesProcess:handles[pid]]) {
        BOOL playback = attributes.count == 1 && mediaPlayback(attributes.firstObject);
        RBRecord host = {.role = RB_HOST}, foreground = {.role = RB_APP};
        BOOL sceneHost = !rb_call(RB_QUERY, &host, 0) && host.pid == pid.intValue;
        BOOL workspace = !rb_call(RB_QUERY, &foreground, 0) &&
            foreground.pid == pid.intValue && foreground.state == RB_FOREGROUND;
        error = EPERM;
        for (NSObject *handle in handles.allValues) {
            if (![target matchesProcess:handle]) continue;
            NSNumber *parent = extensionHosts[@([handle pid])];
            if (parent && ([parent isEqual:pid] || sceneHost)) {
                targetPID = [handle pid];
                error = 0;
                break;
            }
            RBRecord app = {.role = RB_APP, .pid = [handle pid]};
            NSString *bundle = applicationIdentifier([handle identity]);
            if ((playback || sceneHost || (workspace && bundle.length && !registeredApplication(bundle))) &&
                !rb_call(RB_QUERY, &app, 0) && app.pid == [handle pid] && app.state != RB_EXITED) {
                error = 0;
                targetPID = app.pid;
            }
            break;
        }
    }
    for (id grant in attributes) {
        if (error) break;
        // The manager reconciles the target before the acquisition reply is sent.
        if (resourceAttribute(grant) ||
            [grant isKindOfClass:NSClassFromString(@"RBSTagAttribute")] ||
            [grant isKindOfClass:NSClassFromString(@"RBSRunningReasonAttribute")] ||
            [grant isKindOfClass:NSClassFromString(@"RBSPreventIdleSleepGrant")] ||
            [grant isKindOfClass:NSClassFromString(@"RBSPrefetchPageAttribute")] ||
            [grant isKindOfClass:NSClassFromString(@"RBSAcquisitionCompletionAttribute")] ||
            [grant isKindOfClass:NSClassFromString(@"RBSDomainAttribute")]) continue;
        if ([grant isKindOfClass:NSClassFromString(@"RBSLegacyAttribute")] && legacyOperation(grant)) continue;
        BOOL inherited = [grant isKindOfClass:NSClassFromString(@"RBSHereditaryGrant")];
        if (!inherited && ![grant isKindOfClass:NSClassFromString(@"RBSEndowmentGrant")]) {
            fprintf(stderr, "RuntimeBoardXPC unsupported attribute=%s count=%lu\n",
                NSStringFromClass([grant class]).UTF8String, (unsigned long)attributes.count);
            error = ENOTSUP;
        } else if (![grant endowmentNamespace] || (![grant encodedEndowment] && !(inherited && [grant sourceEnvironment]))) {
            error = EINVAL;
        }
    }
    if (!error && restoring) {
        int operation = executionPolicy(attributes);
        RBDemand demand = {0};
        if (operation < 0) return -operation;
        error = resourceDemand(attributes, &operation, &demand);
        if (rb_timed_operation(operation)) return ETIMEDOUT;
    }
    if (!error) {
        id value = [NSClassFromString(@"RBSAssertionIdentifier") identifierWithClientPid:pid.intValue];
        if (!value) error = EINVAL;
        else if (!(error = storeGrant(pid, value, descriptor, targetPID))) *result = value;
    }
    return error;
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
        id handle = processHandle(token);
        if (handle && [handle pid] == pid.intValue) {
            subscriptionsFor(peer, YES).ownerPID = pid;
            handles[pid] = handle;
            NSString *bundle = applicationIdentifier([(NSObject *)handle identity]);
            if (changePort) rememberProcess(handle, YES);
            if (bundle && launchReplies[bundle] && liveApplication(handle))
                finishLaunch(bundle, handle, 0);
            value = [NSClassFromString(@"RBSHandshakeResponse") new];
            [value setHandle:handle];
            if (viewServices[pid]) [value setManagedEndpointByLaunchIdentifier:viewEndpoints(pid, nil)];
            id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
            NSObject *request = [decoder decodeObjectOfClass:NSClassFromString(@"RBSHandshakeRequest")
                                                     forKey:@"rbs_argument_0"];
            NSMutableDictionary *restored = [NSMutableDictionary dictionary];
            NSMutableDictionary *failures = [NSMutableDictionary dictionary];
            id descriptors = [request assertionDescriptors];
            for (id item in descriptors) {
                BOOL keyed = [descriptors isKindOfClass:NSDictionary.class];
                NSObject *descriptor = keyed ? descriptors[item] : item;
                id old = keyed ? item : [descriptor valueForKey:@"identifier"];
                if (!old) continue;
                id replacement = nil;
                int status = acquireDescriptor(pid, descriptor, YES, &replacement);
                if (status) failures[old] = [NSError errorWithDomain:NSPOSIXErrorDomain code:status userInfo:nil];
                else restored[old] = replacement;
            }
            for (id saved in [request savedEndowments]) {
                if (![saved isKindOfClass:NSClassFromString(@"RBSSavedEndowment")] ||
                    ![saved key] || ![saved endowment]) continue;
                if (!savedEndowments[pid]) savedEndowments[pid] = [NSMutableDictionary dictionary];
                savedEndowments[pid][[saved key]] = [saved endowment];
            }
            [value setAssertionErrorsByOldIdentifier:failures];
            [value setAssertionIdentifiersByOldIdentifier:restored];
        } else error = ESRCH;
    } else if (!handles[pid]) {
        error = ENOTCONN;
    } else if ([op isEqual:@"void_subscribeToProcessStateChangesWithConfiguration:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id<RuntimeMonitorConfiguration> config = [decoder decodeObjectOfClass:NSClassFromString(@"RBSProcessMonitorConfiguration")
                                                                      forKey:@"rbs_argument_0"];
        if (!config) error = EINVAL;
        else if (!(error = watchProcesses())) {
            BoardSubscriptions *entry = subscriptionsFor(peer, YES);
            entry.monitors[@([config identifier])] = config;
            NSMutableArray *initial = [NSMutableArray array];
            for (id handle in observedHandles.allValues) {
                if (![config matchesProcess:handle]) continue;
                RBRecord app;
                if (currentRecord(handle, &app) && app.generation == generations[@([handle pid])].unsignedIntValue)
                    [initial addObject:processState(handle, app)];
            }
            sendStates(entry, initial);
        }
    } else if ([op isEqual:@"async_unsubscribeFromProcessStateChangesWithIdentifier:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        NSNumber *identifier = [decoder decodeObjectOfClass:NSNumber.class forKey:@"rbs_argument_0"];
        if (identifier) [subscriptionsFor(peer, NO).monitors removeObjectForKey:identifier];
        else error = EINVAL;
    } else if ([op isEqual:@"subscribeToProcessDeath:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        NSObject *identifier = [decoder decodeObjectOfClass:NSClassFromString(@"RBSProcessIdentifier") forKey:@"rbs_argument_0"];
        NSNumber *target = @([identifier rbs_pid]);
        if (!identifier) error = EINVAL;
        else if (!(error = watchProcesses())) {
            id handle = observedHandles[target];
            RBRecord record;
            if (!currentRecord(handle, &record) || record.generation != generations[target].unsignedIntValue) error = ESRCH;
            else subscriptionsFor(peer, YES).deaths[target] = identifier;
            dprintf(2, "RuntimeBoard death subscriber=%d target=%d role=%u generation=%u result=%d\n",
                    pid.intValue, target.intValue, record.role, record.generation, error);
        }
    } else if ([op isEqual:@"hostProcessForInstance:error:"] ||
               [op isEqual:@"lookupProcessName:error:"] ||
               [op isEqual:@"infoPlistResultForInstance:forKeys:error:"]) {
        BOOL nameOnly = [op isEqual:@"lookupProcessName:error:"];
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        Class requestClass = NSClassFromString(nameOnly ? @"RBSProcessIdentifier" : @"RBSProcessInstance");
        pid_t target = nameOnly ? (pid_t)xpc_dictionary_get_int64(message, "rbs_argument_0") : 0;
        NSObject *request = nil;
        if (!target) {
            request = [decoder decodeObjectOfClass:requestClass forKey:@"rbs_argument_0"];
            target = [request rbs_pid];
        }
        NSObject *handle = handles[@(target)];
        NSString *path = processPath([handle pid]);
        if (!path.length || (!nameOnly && ![request isEqual:[handle instance]]) ||
            (applicationIdentifier([handle identity]) && !liveApplication(handle))) {
            error = ESRCH;
        } else if ([op isEqual:@"hostProcessForInstance:error:"]) {
            NSNumber *host = extensionHosts[@(target)];
            value = host ? handles[host] : nil;
        } else if (nameOnly) {
            value = path.lastPathComponent;
        } else {
            xpc_object_t keys = xpc_dictionary_get_array(message, "rbs_argument_1");
            if (!keys) error = EINVAL;
            else {
                NSString *directory = path.stringByDeletingLastPathComponent;
                NSDictionary *info = nil;
                if ([directory.pathExtension isEqual:@"app"] || [directory.pathExtension isEqual:@"appex"]) {
                    NSURL *url = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"Info.plist"]];
                    info = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
                }
                NSMutableDictionary *result = [NSMutableDictionary dictionary];
                for (size_t i = 0; i < xpc_array_get_count(keys); ++i) {
                    const char *key = xpc_array_get_string(keys, i);
                    if (!key) { error = EINVAL; break; }
                    if (info[@(key)]) result[@(key)] = info[@(key)];
                }
                if (!error) {
                    value = [NSClassFromString(@"RBSProcessInfoPlistResult") new];
                    [(NSObject *)value setValue:result];
                }
            }
        }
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
        if (handle && handles[@([handle pid])] == handle &&
            (!applicationIdentifier([(NSObject *)handle identity]) || liveApplication(handle)))
            value = handle;
        else error = ESRCH;
    } else if ([op isEqual:@"statesForPredicate:descriptor:error:"] ||
               [op isEqual:@"lookupHandleForPredicate:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id predicate = [decoder decodeObjectOfClass:NSClassFromString(@"RBSProcessPredicate") forKey:@"rbs_argument_0"];
        NSMutableArray *states = [NSMutableArray array];
        error = watchProcesses();
        for (id handle in observedHandles.allValues) {
            RBRecord app;
            if (!currentRecord(handle, &app)) continue;
            if (![predicate matchesProcess:handle]) continue;
            if ([op hasPrefix:@"lookup"]) {
                value = handle;
                break;
            }
            [states addObject:processState(handle, app)];
        }
        if ([op hasPrefix:@"states"]) value = states;
    } else if ([op isEqual:@"acquireAssertionWithDescriptor:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        NSObject *descriptor = [decoder decodeObjectOfClass:NSClassFromString(@"RBSAssertionDescriptor")
                                                   forKey:@"rbs_argument_0"];
        error = acquireDescriptor(pid, descriptor, NO, &value);
    } else if ([op isEqual:@"async_invalidateAssertionWithIdentifier:"] ||
               [op isEqual:@"void_invalidateAssertionWithIdentifier:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id key = [decoder decodeObjectOfClass:NSClassFromString(@"RBSAssertionIdentifier") forKey:@"rbs_argument_0"];
        if (!key) error = EINVAL;
        else if (grants[pid][key]) {
            error = revokeExecution(key);
            if (!error) [grants[pid] removeObjectForKey:key];
        } else if (executionGrants[key] || ![op hasPrefix:@"async_"]) {
            // Target exit can release the grant before the owner sends its async invalidation.
            error = ENOENT;
        }
    } else if ([op isEqual:@"executeLaunchRequest:error:"]) {
        id decoder = [NSClassFromString(@"RBSXPCCoder") coderWithMessage:message];
        id request = [decoder decodeObjectOfClass:NSClassFromString(@"RBSLaunchRequest") forKey:@"rbs_argument_0"];
        RBRecord host = {.role = RB_HOST}, app = {.role = RB_APP};
        launchContext = [request context];
        id target = [(NSObject *)launchContext identity];
        NSString *bundle = applicationIdentifier(target);
        BOOL sceneHost = !rb_call(RB_QUERY, &host, 0) && host.pid == pid.intValue;
        id extension = [target respondsToSelector:@selector(extensionIdentity)] ? [target extensionIdentity] : nil;
        for (NSNumber *child in extensionIdentities) {
            if (![extensionHosts[child] isEqual:pid] && !sceneHost) continue;
            if ([extensionIdentities[child] isEqual:target]) {
                value = handles[child];
                break;
            }
        }
        if (value) {
            sendResponse(peer, reply, value, 0, launchContext);
            return;
        }
        BOOL broker = [processPath(pid.intValue) isEqual:@"/usr/libexec/pkd"];
        if ((broker || extension) && target) {
            NSString *identifier = [launchContext bundleIdentifier];
            if (!identifier && [extension respondsToSelector:@selector(bundleIdentifier)]) identifier = [extension bundleIdentifier];
            if (!identifier && [target respondsToSelector:@selector(xpcServiceIdentifier)])
                identifier = [target xpcServiceIdentifier];
            pid_t hostPID = broker ? [launchContext hostPid] : pid.intValue;
            RBRecord child = {.pid = hostPID};
            if (![identifier isKindOfClass:NSString.class] || !identifier.length ||
                ![identifier getCString:child.bundle maxLength:sizeof child.bundle encoding:NSUTF8StringEncoding]) error = EINVAL;
            else if (!(error = rb_call(RB_LAUNCH_EXTENSION, &child, 0))) {
                NSNumber *key = @(child.pid);
                viewServices[key] = [identifier stringByAppendingString:@".viewservice"];
                extensionIdentities[key] = target;
                if (!broker) extensionServices[key] = identifier;
                extensionHosts[key] = @(hostPID);
                value = handles[key];
                if (!value && reply) {
                    requestLaunch(peer, reply, launchContext, [@"extension:" stringByAppendingString:key.stringValue]);
                    return;
                }
            }
        } else if (!sceneHost && (rb_call(RB_QUERY, &app, 0) || app.state != RB_FOREGROUND ||
                           app.pid != pid.intValue)) {
            error = EPERM;
        } else if ((error = registeredApplication(bundle)) == 0) {
            for (NSObject *handle in handles.allValues) {
                if (![applicationIdentifier([handle identity]) isEqual:bundle]) continue;
                if (liveApplication(handle)) { value = handle; break; }
            }
            if (!value && reply) {
                requestLaunch(peer, reply, launchContext, bundle);
                return;
            }
            if (!value) error = EINVAL;
        }
    } else {
        error = ENOTSUP;
    }
    dprintf(2, "RuntimeBoardXPC pid=%d op=%s result=%d type=%s\n", pid.intValue,
            selector, error, value ? object_getClassName(value) : "-");
    sendResponse(peer, reply, value, error, launchContext);
}

@interface RuntimeBoardPeer : NSObject
@property(nonatomic, strong) xpc_connection_t connection;
@property(nonatomic, strong) NSNumber *ownerPID;
@end
@implementation RuntimeBoardPeer
@end

static void *openPeer(xpc_connection_t peer, void *context) {
    (void)context;
    dispatch_group_wait(initializing, DISPATCH_TIME_FOREVER);
    RuntimeBoardPeer *state = [RuntimeBoardPeer new];
    state.connection = peer;
    id token = [NSClassFromString(@"BSAuditToken") tokenFromXPCConnection:peer];
    state.ownerPID = @([token pid]);

    peerReferences[state.ownerPID] = @(peerReferences[state.ownerPID].unsignedIntegerValue + 1);
    return (__bridge_retained void *)state;
}

static void peerMessage(void *context, xpc_object_t event) {
    @autoreleasepool {
        RuntimeBoardPeer *state = (__bridge RuntimeBoardPeer *)context;
        handleRequest(state.connection, event);
    }
}

static void closePeer(void *context) {
    @autoreleasepool {
        RuntimeBoardPeer *state = (__bridge_transfer RuntimeBoardPeer *)context;
        BoardSubscriptions *entry = subscriptionsFor(state.connection, NO);
        if (entry) [subscriptions removeObject:entry];
        NSUInteger count = peerReferences[state.ownerPID].unsignedIntegerValue;
        if (count <= 1) {
            [peerReferences removeObjectForKey:state.ownerPID];
            forgetProcess(state.ownerPID);
        } else {
            peerReferences[state.ownerPID] = @(count - 1);
            id connection = state.connection ?: (id)NSNull.null;
            for (NSString *bundle in [launchReplies.allKeys copy]) {
                NSMutableArray *pending = launchReplies[bundle];
                for (NSDictionary *entry in [pending copy])
                    if (entry[@"connection"] == connection) [pending removeObject:entry];
                if (!pending.count) {
                    cancelLaunchTimeout(bundle);
                    [launchReplies removeObjectForKey:bundle];
                }
            }
        }
    }
}

int runtime_board_start(void) {
    if (listener) return 0;
    static void *framework;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        framework = dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW);
        dlopen("/System/Library/Frameworks/ExtensionFoundation.framework/ExtensionFoundation", RTLD_NOW);
    });
    if (!framework) return ENOENT;
    handles = [NSMutableDictionary dictionary];
    grants = [NSMutableDictionary dictionary];
    executionGrants = [NSMutableDictionary dictionary];
    expirationWarnings = [NSMutableSet set];
    savedEndowments = [NSMutableDictionary dictionary];
    launchReplies = [NSMutableDictionary dictionary];
    viewServices = [NSMutableDictionary dictionary];
    extensionIdentities = [NSMutableDictionary dictionary];
    extensionServices = [NSMutableDictionary dictionary];
    extensionHosts = [NSMutableDictionary dictionary];
    launchTimeouts = [NSMutableDictionary dictionary];
    subscriptions = [NSMutableArray array];
    observedHandles = [NSMutableDictionary dictionary];
    generations = [NSMutableDictionary dictionary];
    peerReferences = [NSMutableDictionary dictionary];
    initializing = dispatch_group_create();
    dispatch_group_enter(initializing);
    RuntimeXpcCallbacks callbacks = {.open = openPeer, .message = peerMessage, .close = closePeer};
    int error = 0;
    listener = runtime_xpc_listener_start("com.apple.runningboard", "dev.iosruntime.board",
        &callbacks, NULL, &error);
    if (listener) {
        boardQueue = runtime_xpc_listener_queue(listener);
        dispatch_queue_set_specific(boardQueue, &queueKey, &queueKey, NULL);
#ifdef RUNTIME_BUILTIN_SERVICE
        dispatch_queue_t queue = boardQueue;
        hardwareObserver = [[NSNotificationCenter defaultCenter] addObserverForName:RUNTIME_HARDWARE_STATE_CHANGED
            object:nil queue:nil usingBlock:^(NSNotification *change) {
                dispatch_async(queue, ^{
                    if (queue == boardQueue) hardwareChanged(change.object);
                });
            }];
#endif
    }
    dispatch_group_leave(initializing);
    if (!listener) runtime_board_stop();
    return error;
}

void runtime_board_stop(void) {
#ifdef RUNTIME_BUILTIN_SERVICE
    if (hardwareObserver) [[NSNotificationCenter defaultCenter] removeObserver:hardwareObserver];
    hardwareObserver = nil;
#endif
    RuntimeXpcListener *active = listener;
    listener = NULL;
    if (active) runtime_xpc_listener_stop(active);
    dispatch_block_t clear = ^{
        for (dispatch_block_t timeout in launchTimeouts.allValues) dispatch_block_cancel(timeout);
        launchTimeouts = nil;
        if (changePort) mach_port_mod_refs(mach_task_self(), changePort, MACH_PORT_RIGHT_RECEIVE, -1);
        changePort = MACH_PORT_NULL;
        subscriptions = nil;
        observedHandles = nil;
        generations = nil;
        peerReferences = nil;
        launchReplies = nil;
        viewServices = nil;
        extensionIdentities = nil;
        extensionServices = nil;
        extensionHosts = nil;
        savedEndowments = nil;
        for (id key in executionGrants.allKeys) revokeExecution(key);
        executionGrants = nil;
        expirationWarnings = nil;
        grants = nil;
        handles = nil;
    };
    if (boardQueue && !dispatch_get_specific(&queueKey)) dispatch_sync(boardQueue, clear);
    else clear();
    boardQueue = nil;
    initializing = nil;
}
