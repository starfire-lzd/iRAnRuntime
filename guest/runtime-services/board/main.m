// SPDX-License-Identifier: GPL-3.0-or-later
#import "interfaces.h"
#import "service.h"
#import <dlfcn.h>
#import <unistd.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--client")) {
            if (!dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW))
                return 2;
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
            NSString *name = [connection processName:key];
            if (![name isEqual:NSProcessInfo.processInfo.processName]) return 1;
            id info = [connection infoPlistResultForInstance:[handle instance] forKeys:@[@"UIBackgroundModes"] error:&error];
            if (error || ![info isKindOfClass:NSDictionary.class] || info[@"UIBackgroundModes"]) return 1;
            id captured = [connection captureStateForSubsystem:@"RuntimeBoard test" error:&error];
            if (captured || ![error.domain isEqual:NSPOSIXErrorDomain] || error.code != ENOTSUP)
                return 1;
            dprintf(1, "PASS RuntimeBoard native client pid=%d\n", getpid());
            return 0;
        }
        if (argc != 1) return 2;
        int error = runtime_board_start();
        if (error) return error;
        dispatch_main();
    }
}
