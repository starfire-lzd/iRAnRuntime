// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-services/board/interfaces.h"
#import <dlfcn.h>
#import <mach/mach.h>
#import <signal.h>
#import <unistd.h>

extern kern_return_t bootstrap_look_up(mach_port_t, const char *, mach_port_t *);

@interface NSObject (DaemonMonitor)
+ (id)predicateNotMatchingPredicate:(id)predicate;
+ (id)monitorWithPredicate:(id)predicate updateHandler:(void (^)(id, id, id))handler;
- (id)monitorForDeath:(void (^)(id))handler;

- (id)state;
- (uint8_t)taskState;
- (void)invalidate;
@end

static BOOL matchesService(pid_t pid) {
    int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
    char path[4096] = {0};
    return pid > 1 && pathForPID(pid, path, sizeof path) >= 0 && !strcmp(path, "/usr/sbin/cfprefsd");
}

static id findService(id predicate) {
    mach_port_t port;
    if (bootstrap_look_up(bootstrap_port, "com.apple.cfprefsd.daemon", &port)) return nil;
    mach_port_deallocate(mach_task_self(), port);
    id descriptor = [NSClassFromString(@"RBSProcessStateDescriptor") new];
    [descriptor setValues:UINT64_MAX];
    for (id state in [NSClassFromString(@"RBSProcessState") statesForPredicate:predicate withDescriptor:descriptor error:NULL])
        if (matchesService([[state process] pid])) return [state process];
    return nil;
}

int main(void) {
    @autoreleasepool {
        if (!dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW))
            return 2;
        id key = [NSClassFromString(@"RBSProcessIdentifier") identifierWithPid:getpid()];
        Class predicates = NSClassFromString(@"RBSProcessPredicate");
        id predicate = [predicates predicateNotMatchingPredicate:[predicates predicateMatchingIdentifier:key]];
        id handle = findService(predicate);
        pid_t pid = [handle pid];
        dprintf(2, "BOARD target=%d\n", pid);
        if (!matchesService(pid)) return 3;
        dispatch_semaphore_t running = dispatch_semaphore_create(0);
        dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
        dispatch_semaphore_t died = dispatch_semaphore_create(0);
        id monitor = [NSClassFromString(@"RBSProcessMonitor") monitorWithPredicate:predicate
            updateHandler:^(__unused id source, id process, id update) {
                int state = [[(NSObject *)update state] taskState];
                dprintf(2, "BOARD state pid=%d task=%d\n", [process pid], state);
                if (state == 2 && matchesService([process pid])) dispatch_semaphore_signal(running);
                if (state == 1 && [process pid] == pid) dispatch_semaphore_signal(stopped);
            }];
        __attribute__((objc_precise_lifetime, unused)) id token = [handle monitorForDeath:^(__unused id context) {
            dprintf(2, "BOARD death pid=%d\n", pid);
            dispatch_semaphore_signal(died);
        }];
        if (dispatch_semaphore_wait(running, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) return 4;
        if (kill(pid, SIGKILL)) return 5;
        if (dispatch_semaphore_wait(died, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) return 6;
        if (dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) return 7;
        findService(predicate);
        if (dispatch_semaphore_wait(running, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) return 8;
        id next = findService(predicate);
        [monitor invalidate];
        if ([next pid] <= 1 || [next pid] == pid) return 9;
        dprintf(2, "BOARD PASS old=%d new=%d\n", pid, [next pid]);
        return 0;
    }
}
