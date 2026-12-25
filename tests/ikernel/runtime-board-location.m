// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-manager/running-board.h"
#import <Foundation/Foundation.h>
#include <assert.h>

static int activeTask, activeLocation, tokenCount, generation = 7;
static bool collecting, backgroundDemand;
static int grantError, revokeError;

static int manager(int op, RBRecord *app, mach_port_t port) {
    assert(app->role == RB_APP && app->pid == 42 && !port);
    if (op == RB_QUERY) { app->generation = generation; return 0; }
    if (app->generation != (unsigned)generation) return ESTALE;
    if (op == RB_REVOKE) {
        if (revokeError) return revokeError;
        if (app->wait_status == activeTask) activeTask = 0;
        else { assert(app->wait_status == activeLocation); activeLocation = 0; }
    } else {
        if (grantError) return grantError;
        assert(app->wait_status > tokenCount);
        tokenCount = app->wait_status;
        if (op == RB_GRANT) activeTask = tokenCount;
        else {
            assert(op == RB_LOCATION && app->state == getpid() && !activeLocation);
            activeLocation = tokenCount;
        }
    }
    return 0;
}
#import <CoreLocation/CoreLocation.h>
// AndroidLocationBridge sends the iOS authorization value, unavailable in the macOS SDK.
#define kCLAuthorizationStatusAuthorizedWhenInUse 4
#define rb_call manager
#include "../../guest/runtime-services/board/execution.c"
#import "../../guest/runtime-services/location/service.m"
#undef rb_call

int runtime_location_sync_start(void) { return 0; }
void runtime_location_sync_stop(void) {}
void runtime_location_sync_update(NSData *record, NSDate *timestamp) { (void)record; (void)timestamp; }
int runtime_location_source_start(dispatch_queue_t queue, void (^event)(NSDictionary *)) {
    (void)queue; (void)event; return 0;
}
void runtime_location_source_stop(void) {}
static NSDictionary *hardwareState;
void runtime_permissions_update(NSDictionary *state) { hardwareState = state; }
void runtime_location_source_update(bool location, bool heading, bool background) {
    collecting = location; backgroundDemand = background; (void)heading;
}
void runtime_location_source_request_authorization(void) {}
NSDictionary *runtime_location_source_state(void) { return nil; }

int main(void) {
    @autoreleasepool {
        LocationPeer *first = [LocationPeer new], *second = [LocationPeer new];
        clients = [NSMutableSet setWithObjects:first, second, nil];
        assertions = [NSMutableDictionary dictionary];
        for (LocationPeer *peer in clients) {
            peer.pid = 42;
            peer.registered = peer.location = peer.background = YES;
        }
        RBRecord app = {.role = RB_APP, .pid = 42, .generation = 7};
        ExecutionGrant task;
        assert(!runtime_execution_acquire(app, 42, RB_GRANT, &task));
        NSDictionary *enabled = @{@"authorization": @4, @"connected": @YES, @"enabled": @YES, @"backgroundAuthorized": @YES};
        NSDictionary *denied = @{@"authorization": @2, @"connected": @YES, @"enabled": @YES};
        updateDemand(@{@"authorization": @4, @"connected": @YES, @"enabled": @YES, @"backgroundAuthorized": @NO});
        assert(collecting && backgroundDemand && !activeLocation && !assertions.count);
        grantError = EPERM;
        updateDemand(enabled);
        assert(!activeLocation && !assertions.count && activeTask);
        grantError = 0;
        updateDemand(enabled);
        int firstToken = activeLocation;
        assert(collecting && firstToken && assertions.count == 1);
        [clients removeObject:first];
        updateDemand(enabled);
        assert(activeLocation == firstToken);
        updateDemand(denied);
        assert(!collecting && !backgroundDemand && !activeLocation && !assertions.count && activeTask == task.token);
        updateDemand(enabled);
        assert(activeLocation > firstToken);
        revokeError = EIO;
        NSDictionary *offline = @{@"kind": @1, @"connected": @NO};
        sourceEvent(offline);
        assert(hardwareState == offline);
        assert(!collecting && assertions.count);
        revokeError = 0;
        updateDemand(@{@"connected": @NO});
        assert(!activeLocation && !assertions.count);
        updateDemand(enabled);
        assert(!runtime_execution_release(task) && !activeTask && activeLocation);
        runtime_location_stop();
        assert(!activeLocation);
    }
}
