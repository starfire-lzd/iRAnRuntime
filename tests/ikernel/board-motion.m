// SPDX-License-Identifier: GPL-3.0-or-later
#import <CoreMotion/CoreMotion.h>
#include <math.h>

static BOOL boardMotionRunning;
static const char *boardMotionNames[] = {"accelerometer", "gyro", "magnetometer", "device-motion"};

@interface BoardMotionProbe : NSObject {
@public
    NSUInteger callbacks[4], samples[4], stoppedCallbacks[4], failures;
    NSTimeInterval latest[4], started;
    BOOL available[4], releasing;
}
@property(nonatomic, strong) CMMotionManager *manager;
@property(nonatomic, strong) id assertion;
- (void)sample:(NSUInteger)sensor timestamp:(NSTimeInterval)timestamp valid:(BOOL)valid error:(NSError *)error;
@end

static BOOL boardMotionVector(double x, double y, double z) {
    return isfinite(x) && isfinite(y) && isfinite(z);
}

@implementation BoardMotionProbe
- (void)sample:(NSUInteger)sensor timestamp:(NSTimeInterval)timestamp valid:(BOOL)valid error:(NSError *)error {
    ++callbacks[sensor];
    if (error || !valid || !isfinite(timestamp) || timestamp <= 0 || !NSThread.isMainThread) {
        ++failures;
        if (failures <= 4)
            NSLog(@"BoardMotion invalid sensor=%s error=%@ code=%ld main=%d", boardMotionNames[sensor],
                error.domain, (long)error.code, NSThread.isMainThread);
        return;
    }
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - timestamp;
    if (timestamp < started || timestamp <= latest[sensor] || !isfinite(age) || fabs(age) > 5) {
        ++failures;
        return;
    }
    latest[sensor] = timestamp;
    ++samples[sensor];
}
@end

static void runBoardMotion(void) {
    if (!NSThread.isMainThread || boardMotionRunning) {
        NSLog(@"BoardMotion rejected main=%d running=%d", NSThread.isMainThread, boardMotionRunning);
        return;
    }
    boardMotionRunning = YES;
    BoardMotionProbe *probe = [BoardMotionProbe new];
    probe.manager = [CMMotionManager new];
    CMMotionManager *manager = probe.manager;
    probe->available[0] = manager.accelerometerAvailable;
    probe->available[1] = manager.gyroAvailable;
    probe->available[2] = manager.magnetometerAvailable;
    probe->available[3] = manager.deviceMotionAvailable;
    id attribute = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:19 flags:1];
    probe.assertion = assertionFor(@"BoardMotion workout", @[attribute]);
    __weak BoardMotionProbe *owner = probe;
    [probe.assertion setInvalidationHandler:^(id assertion, NSError *error) {
        (void)assertion;
        dispatch_async(dispatch_get_main_queue(), ^{
            BoardMotionProbe *current = owner;
            if (!current) return;
            if (!current->releasing) ++current->failures;
            NSLog(@"BoardMotion invalidated releasing=%d error=%@", current->releasing, error);
        });
    }];
    NSError *error = nil;
    BOOL acquired = [probe.assertion acquireWithError:&error];
    NSLog(@"BoardMotion acquire reason=19 ok=%d error=%@ available=%d,%d,%d,%d", acquired, error,
        probe->available[0], probe->available[1], probe->available[2], probe->available[3]);
    if (!acquired) {
        probe->releasing = YES;
        [probe.assertion invalidate];
        probe.assertion = nil;
        probe.manager = nil;
        boardMotionRunning = NO;
        NSLog(@"BoardMotion result=FAIL reason=assertion-acquire released=1");
        return;
    }
    manager.accelerometerUpdateInterval = .1;
    manager.gyroUpdateInterval = .1;
    manager.magnetometerUpdateInterval = .1;
    manager.deviceMotionUpdateInterval = .1;
    probe->started = NSProcessInfo.processInfo.systemUptime;
    NSOperationQueue *queue = NSOperationQueue.mainQueue;
    if (probe->available[0]) [manager startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
        CMAcceleration a = data.acceleration;
        [probe sample:0 timestamp:data.timestamp valid:data && boardMotionVector(a.x, a.y, a.z) error:error];
    }];
    if (probe->available[1]) [manager startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
        CMRotationRate r = data.rotationRate;
        [probe sample:1 timestamp:data.timestamp valid:data && boardMotionVector(r.x, r.y, r.z) error:error];
    }];
    if (probe->available[2]) [manager startMagnetometerUpdatesToQueue:queue withHandler:^(CMMagnetometerData *data, NSError *error) {
        CMMagneticField m = data.magneticField;
        [probe sample:2 timestamp:data.timestamp valid:data && boardMotionVector(m.x, m.y, m.z) error:error];
    }];
    if (probe->available[3]) [manager startDeviceMotionUpdatesToQueue:queue withHandler:^(CMDeviceMotion *data, NSError *error) {
        CMAcceleration g = data.gravity, a = data.userAcceleration;
        CMRotationRate r = data.rotationRate;
        CMQuaternion q = data.attitude.quaternion;
        double norm = q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w;
        BOOL valid = data && data.attitude && boardMotionVector(g.x, g.y, g.z) &&
            boardMotionVector(a.x, a.y, a.z) && boardMotionVector(r.x, r.y, r.z) &&
            isfinite(norm) && norm > .5 && norm < 1.5;
        [probe sample:3 timestamp:data.timestamp valid:valid error:error];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [probe.manager stopAccelerometerUpdates];
        [probe.manager stopGyroUpdates];
        [probe.manager stopMagnetometerUpdates];
        [probe.manager stopDeviceMotionUpdates];
        NSLog(@"BoardMotion stopped callbacks=%lu,%lu,%lu,%lu", (unsigned long)probe->callbacks[0],
            (unsigned long)probe->callbacks[1], (unsigned long)probe->callbacks[2], (unsigned long)probe->callbacks[3]);
        // 先排空停止前已入队的回调，再观察停止后的独立窗口。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
            for (NSUInteger i = 0; i < 4; ++i) probe->stoppedCallbacks[i] = probe->callbacks[i];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC + NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
                BOOL active = probe.manager.accelerometerActive || probe.manager.gyroActive ||
                    probe.manager.magnetometerActive || probe.manager.deviceMotionActive;
                NSUInteger supported = 0;
                for (NSUInteger i = 0; i < 4; ++i) {
                    NSUInteger delta = probe->callbacks[i] - probe->stoppedCallbacks[i];
                    supported += probe->available[i];
                    if ((probe->available[i] && probe->samples[i] < 3) || delta) ++probe->failures;
                    NSLog(@"BoardMotion sensor=%s available=%d samples=%lu callbacks=%lu after-stop=%lu",
                        boardMotionNames[i], probe->available[i], (unsigned long)probe->samples[i],
                        (unsigned long)probe->callbacks[i], (unsigned long)delta);
                }
                NSError *releaseError = nil;
                probe->releasing = YES;
                BOOL released = [probe.assertion invalidateSyncWithError:&releaseError];
                if (active || !supported || !released) ++probe->failures;
                probe.assertion = nil;
                probe.manager = nil;
                boardMotionRunning = NO;
                NSLog(@"BoardMotion result=%@ failures=%lu active=%d assertion-released=%d error=%@ manager-released=1",
                    probe->failures ? @"FAIL" : @"PASS", (unsigned long)probe->failures, active, released, releaseError);
            });
        });
    });
}
