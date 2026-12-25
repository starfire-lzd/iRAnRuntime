// SPDX-License-Identifier: GPL-3.0-or-later
#import "guest/runtime-services/board/service.m"
#include <assert.h>
static int released, microphoneChanges, motionChanges;

// Keep the host's Darwin notification center out of the guest test.
uint32_t test_permission_post(const char *name) {
    if (!strcmp(name, "com.apple.TCC.kTCCServiceMicrophone.authorization.changed")) ++microphoneChanges;
    else if (!strcmp(name, "com.apple.TCC.kTCCServiceMotion.authorization.changed")) ++motionChanges;
    else assert(0);
    return 0;
}

int runtime_execution_release(ExecutionGrant grant) {
    assert(grant.owner == 42 && grant.generation == 7);
    released++;
    return 0;
}
int main(void) { @autoreleasepool {
    id observer = [[NSNotificationCenter defaultCenter] addObserverForName:RUNTIME_HARDWARE_STATE_CHANGED
        object:nil queue:nil usingBlock:^(NSNotification *change) { hardwareChanged(change.object); }];
    grants = [NSMutableDictionary dictionary];
    grants[@42] = [NSMutableDictionary dictionary];
    executionGrants = [NSMutableDictionary dictionary];
    expirationWarnings = [NSMutableSet set];
    for (NSNumber *op in @[@(RB_RECORDING), @(RB_WORKOUT), @(RB_BLUETOOTH), @(RB_GRANT), @(RB_VIEW_SERVICE), @(RB_EXTENSION), @(RB_VOIP)]) {
        ExecutionGrant grant = {42,42,7,op.intValue,op.intValue};
        executionGrants[op] = [NSValue valueWithBytes:&grant objCType:@encode(ExecutionGrant)];
        grants[@42][op] = op;
        [expirationWarnings addObject:op];
    }
    NSMutableDictionary *state = [@{@"connected":@YES, @"microphoneAuthorized":@YES,
        @"motionAuthorized":@YES, @"bluetoothAvailable":@YES} mutableCopy];
    runtime_permissions_update([state copy]);
    runtime_permissions_update([state copy]);
    assert(!released && microphoneChanges == 1 && motionChanges == 1);
    state[@"microphoneAuthorized"] = @NO;
    runtime_permissions_update([state copy]);
    assert(microphoneChanges == 2 && motionChanges == 1);
    assert(released == 1 && !executionGrants[@(RB_RECORDING)] && ![expirationWarnings containsObject:@(RB_RECORDING)]);
    state[@"bluetoothAvailable"] = @NO;
    runtime_permissions_update([state copy]);
    assert(microphoneChanges == 2 && motionChanges == 1);
    assert(released == 2 && !grants[@42][@(RB_BLUETOOTH)] && grants[@42][@(RB_WORKOUT)]);
    state[@"connected"] = @NO;
    runtime_permissions_update([state copy]);
    assert(released == 3 && !executionGrants[@(RB_WORKOUT)]);
    state[@"connected"] = @YES;
    state[@"microphoneAuthorized"] = @YES;
    runtime_permissions_update([state copy]);
    assert(released == 3 && executionGrants.count == 4 && grants[@42].count == 4);
    assert(microphoneChanges == 3 && motionChanges == 3);
    [[NSNotificationCenter defaultCenter] removeObserver:observer];
} }
