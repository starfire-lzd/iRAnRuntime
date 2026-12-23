// SPDX-License-Identifier: GPL-3.0-or-later
// Native CarKit readiness probe for the minimal CarPlay runtime.
#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <unistd.h>

typedef void (^CRVehicleCompletion)(id first, id second);
@interface CRPairedVehicleManager : NSObject
- (void)fetchAllVehiclesWithCompletion:(CRVehicleCompletion)completion;
@end

typedef kern_return_t (*BootstrapLookUp)(mach_port_t, const char *, mach_port_t *);

static void report(NSString *message) {
    fprintf(stderr, "[CarPlay] %s\n", message.UTF8String);
    fflush(stderr);
}

typedef struct {
    mach_port_t bootstrap;
    mach_port_t port;
    kern_return_t result;
    dispatch_semaphore_t done;
} LookupState;

static void *lookupThread(void *context) {
    LookupState *state = context;
    BootstrapLookUp lookup = (BootstrapLookUp)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    state->result = lookup ? lookup(state->bootstrap, "com.apple.carkit.service", &state->port)
                           : KERN_FAILURE;
    dispatch_semaphore_signal(state->done);
    return NULL;
}

static BOOL lookupService(void) {
    const char *timeout = getenv("IOSRUNTIME_CARPLAY_LOOKUP_TIMEOUT");
    int seconds = timeout ? atoi(timeout) : 20;
    if (seconds <= 0) seconds = 20;
    LookupState state = {.bootstrap = MACH_PORT_NULL, .port = MACH_PORT_NULL, .result = KERN_FAILURE,
                          .done = dispatch_semaphore_create(0)};
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &state.bootstrap) != KERN_SUCCESS ||
        !MACH_PORT_VALID(state.bootstrap)) {
        report(@"service.lookup.failed reason=no-bootstrap-port");
        return NO;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, lookupThread, &state) != 0) {
        report(@"service.lookup.failed reason=thread-create");
        return NO;
    }
    if (dispatch_semaphore_wait(state.done,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC)) != 0) {
        report([NSString stringWithFormat:@"service.lookup.failed reason=timeout seconds=%d", seconds]);
        return NO;
    }
    if (state.result != KERN_SUCCESS || !MACH_PORT_VALID(state.port)) {
        report([NSString stringWithFormat:@"service.lookup.failed reason=kern-return result=%d", state.result]);
        return NO;
    }
    report(@"service.registered service=com.apple.carkit.service");
    mach_port_deallocate(mach_task_self(), state.port);
    return YES;
}

static BOOL announcedConnection = NO;

static BOOL queryVehicles(CRPairedVehicleManager *manager, NSUInteger *countOut) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block id firstObject = nil;
    __block id secondObject = nil;
    __block BOOL completed = NO;
    [(id)manager fetchAllVehiclesWithCompletion:^(id first, id second) {
        firstObject = first;
        secondObject = second;
        completed = YES;
        dispatch_semaphore_signal(done);
    }];
    const char *timeout = getenv("IOSRUNTIME_CARPLAY_QUERY_TIMEOUT");
    int seconds = timeout ? atoi(timeout) : 25;
    if (seconds <= 0) seconds = 25;
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC)) != 0) {
        report([NSString stringWithFormat:@"xpc.timeout seconds=%d", seconds]);
        return NO;
    }
    if (!completed) {
        report(@"xpc.failed reason=no-completion");
        return NO;
    }
    NSError *error = nil;
    NSArray *vehicles = nil;
    if ([firstObject isKindOfClass:[NSArray class]]) {
        vehicles = firstObject;
        if ([secondObject isKindOfClass:[NSError class]]) error = secondObject;
    } else if ([firstObject isKindOfClass:[NSError class]]) {
        error = firstObject;
    } else if (firstObject == nil && secondObject == nil) {
        vehicles = @[];
    } else if ([secondObject isKindOfClass:[NSArray class]]) {
        vehicles = secondObject;
    }
    if (error) {
        report([NSString stringWithFormat:@"vehicle.query.error domain=%@ code=%ld description=%@",
                error.domain, (long)error.code, error.localizedDescription]);
        if (error.code == NSXPCConnectionInvalid) report(@"xpc.invalidated");
        else if (error.code == NSXPCConnectionInterrupted) report(@"xpc.interrupted");
        return NO;
    }
    if (!vehicles) {
        report([NSString stringWithFormat:@"vehicle.query.error reason=unexpected-result first=%@ second=%@",
                firstObject ? NSStringFromClass([firstObject class]) : @"nil",
                secondObject ? NSStringFromClass([secondObject class]) : @"nil"]);
        return NO;
    }
    if (!announcedConnection) {
        report(@"xpc.connected");
        announcedConnection = YES;
    }
    report([NSString stringWithFormat:@"vehicle.query.completed count=%lu", (unsigned long)vehicles.count]);
    if (countOut) *countOut = vehicles.count;
    return YES;
}

static void reportHostCapabilities(void) {
    NSString *path = @"/private/var/tmp/runtime-host-capabilities";
    NSString *text = nil;
    for (int attempt = 0; attempt < 30 && !text.length; ++attempt) {
        text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!text.length) usleep(100000);
    }
    if (!text.length) {
        report(@"host.capabilities unavailable");
        return;
    }
    NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange separator = [line rangeOfString:@"="];
        if (separator.location == NSNotFound) continue;
        values[[line substringToIndex:separator.location]] =
            [line substringFromIndex:separator.location + 1];
    }
    report([NSString stringWithFormat:@"host.capabilities phase=%@ wifi_available=%@ wifi_enabled=%@ wifi_connected=%@ wifi_rssi=%@ bluetooth_available=%@ bluetooth_enabled=%@ bluetooth_state=%@ bluetooth_bonded=%@",
            values[@"phase"] ?: @"compat", values[@"wifi_available"] ?: @"0",
            values[@"wifi_enabled"] ?: @"0", values[@"wifi_connected"] ?: @"0",
            values[@"wifi_rssi"] ?: @"0", values[@"bluetooth_available"] ?: @"0",
            values[@"bluetooth_enabled"] ?: @"0", values[@"bluetooth_state"] ?: @"unknown",
            values[@"bluetooth_bonded"] ?: @"0"]);
}

static void probeWirelessServices(void) {
    const char *names[] = {
        "com.apple.airplay.endpoint.xpc",
        "com.apple.carkit.sessionRequestHandler",
        "com.apple.airplay.receiver.services",
    };
    BootstrapLookUp lookup = (BootstrapLookUp)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    if (!lookup) {
        report(@"wireless.service.failed reason=no-bootstrap-lookup");
        return;
    }
    mach_port_t bootstrap = MACH_PORT_NULL;
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap) != KERN_SUCCESS ||
        !MACH_PORT_VALID(bootstrap)) {
        report(@"wireless.service.failed reason=no-bootstrap-port");
        return;
    }
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
        mach_port_t port = MACH_PORT_NULL;
        kern_return_t kr = lookup(bootstrap, names[i], &port);
        if (kr == KERN_SUCCESS && MACH_PORT_VALID(port)) {
            report([NSString stringWithFormat:@"wireless.service.registered service=%s", names[i]]);
            mach_port_deallocate(mach_task_self(), port);
        } else {
            report([NSString stringWithFormat:@"wireless.service.unavailable service=%s result=%d", names[i], kr]);
        }
    }
    report(@"wireless.session.waiting reason=no-vehicle");
}

int main(void) {
    @autoreleasepool {
        report(@"runtime.started");
        reportHostCapabilities();
        void *handle = dlopen("/System/Library/PrivateFrameworks/CarKit.framework/CarKit", RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            report([NSString stringWithFormat:@"framework.load.failed error=%s", dlerror()]);
            return 1;
        }
        Class managerClass = NSClassFromString(@"CRPairedVehicleManager");
        if (!managerClass) {
            report(@"framework.load.failed reason=CRPairedVehicleManager-missing");
            return 1;
        }
        report(@"framework.loaded framework=CarKit class=CRPairedVehicleManager");
        if (!lookupService()) return 1;
        report(@"carkitd.started service=com.apple.carkit.service");
        CRPairedVehicleManager *manager = [[managerClass alloc] init];
        if (!manager) {
            report(@"service.client.failed reason=manager-init");
            return 1;
        }
        NSUInteger count = 0;
        if (!queryVehicles(manager, &count)) return 1;
        report(@"service.ready");
        probeWirelessServices();
        const char *intervalValue = getenv("IOSRUNTIME_CARPLAY_QUERY_INTERVAL");
        unsigned interval = intervalValue ? (unsigned)atoi(intervalValue) : 5;
        if (!interval) interval = 5;
        for (;;) {
            sleep(interval);
            if (!queryVehicles(manager, &count)) return 1;
        }
    }
    return 0;
}
