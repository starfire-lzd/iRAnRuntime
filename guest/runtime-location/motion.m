// SPDX-License-Identifier: GPL-3.0-or-later
#import <CoreMotion/CoreMotion.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <math.h>
#include <string.h>

extern int iosruntime_motion_request(int action);
extern int iosruntime_motion_available(int kind);

enum { MotionOn = 10, MotionOff = 11, AltimeterOn = 12, AltimeterOff = 13 };

typedef struct {
    double ax, ay, az, gx, gy, gz, mx, my, mz;
    double gravx, gravy, gravz, linx, liny, linz;
    double qx, qy, qz, qw, roll, pitch, yaw, time;
} MotionPacket;

typedef struct {
    double relative, pressure, time;
} AltimeterPacket;

static pthread_mutex_t motionLock = PTHREAD_MUTEX_INITIALIZER;
static MotionPacket latestMotion;
static AltimeterPacket latestAltimeter;
static BOOL haveMotion, haveAltimeter;
static int motionUsers, altimeterUsers;

static NSHashTable *managers, *altimeters;
static NSHashTable *table(NSHashTable **slot) {
    if (!*slot) *slot = [[NSHashTable weakObjectsHashTable] retain];
    return *slot;
}

static char managerMaskKey, accelerometerQueueKey, accelerometerHandlerKey;
static char gyroQueueKey, gyroHandlerKey, magnetometerQueueKey, magnetometerHandlerKey;
static char deviceMotionQueueKey, deviceMotionHandlerKey;
static char updateIntervalKey, deviceMotionIntervalKey, referenceFrameKey, showsMovementKey;
static char altimeterHandlerKey, altimeterQueueKey, altimeterActiveKey;

static void setObject(id object, void *key, id value) {
    objc_setAssociatedObject(object, key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void setCopy(id object, void *key, id value) {
    objc_setAssociatedObject(object, key, value, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
static void setMask(id manager, int mask) {
    objc_setAssociatedObject(manager, &managerMaskKey, @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static int maskOf(id manager) {
    return [objc_getAssociatedObject(manager, &managerMaskKey) intValue];
}
static void updateMotionMask(id manager, int bit, BOOL on) {
    [table(&managers) addObject:manager];
    int old = maskOf(manager), value = on ? (old | bit) : (old & ~bit);
    if (old == value) return;
    setMask(manager, value);
    if (old == 0 && value != 0) {
        motionUsers++;
        iosruntime_motion_request(MotionOn);
    } else if (old != 0 && value == 0) {
        if (--motionUsers < 0) motionUsers = 0;
        if (!motionUsers) iosruntime_motion_request(MotionOff);
    }
}

static void deliver(id queueObject, id handler, id data) {
    if (!handler) return;
    NSOperationQueue *queue = (NSOperationQueue *)queueObject;
    if (queue) {
        [queue addOperationWithBlock:^{
            ((void (^)(id, NSError *))handler)(data, nil);
        }];
    } else {
        ((void (^)(id, NSError *))handler)(data, nil);
    }
}

@interface IOMAttitude : CMAttitude { NSData *_data; }
- (instancetype)initWithPacket:(const MotionPacket *)packet;
@end
@interface IOMAccelerometerData : CMAccelerometerData { NSData *_data; }
- (instancetype)initWithPacket:(const MotionPacket *)packet;
@end
@interface IOMGyroData : CMGyroData { NSData *_data; }
- (instancetype)initWithPacket:(const MotionPacket *)packet;
@end
@interface IOMMagnetometerData : CMMagnetometerData { NSData *_data; }
- (instancetype)initWithPacket:(const MotionPacket *)packet;
@end
@interface IOMDeviceMotion : CMDeviceMotion { NSData *_data; }
- (instancetype)initWithPacket:(const MotionPacket *)packet;
@end
@interface IOMAltitudeData : CMAltitudeData { NSData *_data; }
- (instancetype)initWithAltimeter:(const AltimeterPacket *)packet;
@end

@implementation IOMAttitude
- (instancetype)initWithPacket:(const MotionPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (id)copyWithZone:(NSZone *)zone { return [self retain]; }
- (double)roll { return ((const MotionPacket *)_data.bytes)->roll * M_PI / 180.0; }
- (double)pitch { return ((const MotionPacket *)_data.bytes)->pitch * M_PI / 180.0; }
- (double)yaw { return ((const MotionPacket *)_data.bytes)->yaw * M_PI / 180.0; }
- (CMQuaternion)quaternion {
    const MotionPacket *p = _data.bytes;
    CMQuaternion q = { .x = p->qx, .y = p->qy, .z = p->qz, .w = p->qw };
    double norm = sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    if (norm > 1e-9) { q.x /= norm; q.y /= norm; q.z /= norm; q.w /= norm; }
    return q;
}
- (CMRotationMatrix)rotationMatrix {
    CMQuaternion q = self.quaternion;
    double x = q.x, y = q.y, z = q.z, w = q.w;
    CMRotationMatrix m = {
        .m11 = 1 - 2*(y*y + z*z), .m12 = 2*(x*y - w*z), .m13 = 2*(x*z + w*y),
        .m21 = 2*(x*y + w*z), .m22 = 1 - 2*(x*x + z*z), .m23 = 2*(y*z - w*x),
        .m31 = 2*(x*z - w*y), .m32 = 2*(y*z + w*x), .m33 = 1 - 2*(x*x + y*y)
    };
    return m;
}
- (void)multiplyByInverseOfAttitude:(CMAttitude *)attitude {
    if (![attitude isKindOfClass:IOMAttitude.class]) return;
    CMQuaternion a = self.quaternion, b = attitude.quaternion;
    CMQuaternion inv = { .x = -b.x, .y = -b.y, .z = -b.z, .w = b.w };
    CMQuaternion r = {
        .w = a.w*inv.w - a.x*inv.x - a.y*inv.y - a.z*inv.z,
        .x = a.w*inv.x + a.x*inv.w + a.y*inv.z - a.z*inv.y,
        .y = a.w*inv.y - a.x*inv.z + a.y*inv.w + a.z*inv.x,
        .z = a.w*inv.z + a.x*inv.y - a.y*inv.x + a.z*inv.w
    };
    MotionPacket copy = *(const MotionPacket *)_data.bytes;
    copy.qx = r.x; copy.qy = r.y; copy.qz = r.z; copy.qw = r.w;
    copy.roll = atan2(2*(r.w*r.x + r.y*r.z), 1 - 2*(r.x*r.x + r.y*r.y)) * 180.0 / M_PI;
    copy.pitch = asin(fmax(-1.0, fmin(1.0, 2*(r.w*r.y - r.z*r.x)))) * 180.0 / M_PI;
    copy.yaw = atan2(2*(r.w*r.z + r.x*r.y), 1 - 2*(r.y*r.y + r.z*r.z)) * 180.0 / M_PI;
    [_data release]; _data = [[NSData alloc] initWithBytes:&copy length:sizeof copy];
}
@end

@implementation IOMAccelerometerData
- (instancetype)initWithPacket:(const MotionPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (NSTimeInterval)timestamp { return ((const MotionPacket *)_data.bytes)->time; }
- (CMAcceleration)acceleration {
    const MotionPacket *p = _data.bytes;
    CMAcceleration a = { .x = p->ax, .y = p->ay, .z = p->az };
    return a;
}
@end

@implementation IOMGyroData
- (instancetype)initWithPacket:(const MotionPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (NSTimeInterval)timestamp { return ((const MotionPacket *)_data.bytes)->time; }
- (CMRotationRate)rotationRate {
    const MotionPacket *p = _data.bytes;
    CMRotationRate r = { .x = p->gx, .y = p->gy, .z = p->gz };
    return r;
}
@end

@implementation IOMMagnetometerData
- (instancetype)initWithPacket:(const MotionPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (NSTimeInterval)timestamp { return ((const MotionPacket *)_data.bytes)->time; }
- (CMMagneticField)magneticField {
    const MotionPacket *p = _data.bytes;
    CMMagneticField f = { .x = p->mx, .y = p->my, .z = p->mz };
    return f;
}
@end

@implementation IOMDeviceMotion
- (instancetype)initWithPacket:(const MotionPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (NSTimeInterval)timestamp { return ((const MotionPacket *)_data.bytes)->time; }
- (CMAttitude *)attitude {
    return [[[IOMAttitude alloc] initWithPacket:_data.bytes] autorelease];
}
- (CMRotationRate)rotationRate {
    const MotionPacket *p = _data.bytes;
    CMRotationRate r = { .x = p->gx, .y = p->gy, .z = p->gz };
    return r;
}
- (CMAcceleration)gravity {
    const MotionPacket *p = _data.bytes;
    CMAcceleration a = { .x = p->gravx, .y = p->gravy, .z = p->gravz };
    return a;
}
- (CMAcceleration)userAcceleration {
    const MotionPacket *p = _data.bytes;
    CMAcceleration a = { .x = p->linx, .y = p->liny, .z = p->linz };
    return a;
}
- (CMCalibratedMagneticField)magneticField {
    const MotionPacket *p = _data.bytes;
    CMCalibratedMagneticField m;
    m.field.x = p->mx; m.field.y = p->my; m.field.z = p->mz;
    m.accuracy = CMMagneticFieldCalibrationAccuracyHigh;
    return m;
}
- (double)heading {
    const MotionPacket *p = _data.bytes;
    double heading = fmod(p->yaw, 360.0);
    return heading < 0 ? heading + 360.0 : heading;
}
- (double)headingAccuracy { return 5.0; }
- (CMDeviceMotionSensorLocation)sensorLocation { return CMDeviceMotionSensorLocationDefault; }
@end

@implementation IOMAltitudeData
- (instancetype)initWithAltimeter:(const AltimeterPacket *)packet {
    if ((self = [super init])) _data = [[NSData alloc] initWithBytes:packet length:sizeof *packet];
    return self;
}
- (void)dealloc { [_data release]; [super dealloc]; }
- (NSTimeInterval)timestamp { return ((const AltimeterPacket *)_data.bytes)->time; }
- (NSNumber *)relativeAltitude {
    return @(((const AltimeterPacket *)_data.bytes)->relative);
}
- (NSNumber *)pressure {
    return @(((const AltimeterPacket *)_data.bytes)->pressure);
}
@end

void iosruntime_motion_event(int kind, const double *values) {
    if (!values) return;
    if (kind == 5) {
        MotionPacket packet;
        memcpy(&packet, values, sizeof packet);
        pthread_mutex_lock(&motionLock);
        latestMotion = packet; haveMotion = YES;
        pthread_mutex_unlock(&motionLock);
        for (CMMotionManager *manager in [table(&managers) allObjects]) {
            int mask = maskOf(manager);
            if (mask & 1) {
                IOMAccelerometerData *data = [[IOMAccelerometerData alloc] initWithPacket:&packet];
                deliver(objc_getAssociatedObject(manager, &accelerometerQueueKey),
                        objc_getAssociatedObject(manager, &accelerometerHandlerKey), data);
                [data release];
            }
            if (mask & 2) {
                IOMGyroData *data = [[IOMGyroData alloc] initWithPacket:&packet];
                deliver(objc_getAssociatedObject(manager, &gyroQueueKey),
                        objc_getAssociatedObject(manager, &gyroHandlerKey), data);
                [data release];
            }
            if (mask & 4) {
                IOMDeviceMotion *data = [[IOMDeviceMotion alloc] initWithPacket:&packet];
                deliver(objc_getAssociatedObject(manager, &deviceMotionQueueKey),
                        objc_getAssociatedObject(manager, &deviceMotionHandlerKey), data);
                [data release];
            }
            if (mask & 8) {
                IOMMagnetometerData *data = [[IOMMagnetometerData alloc] initWithPacket:&packet];
                deliver(objc_getAssociatedObject(manager, &magnetometerQueueKey),
                        objc_getAssociatedObject(manager, &magnetometerHandlerKey), data);
                [data release];
            }
        }
    } else if (kind == 6) {
        AltimeterPacket packet;
        memcpy(&packet, values, sizeof packet);
        pthread_mutex_lock(&motionLock);
        latestAltimeter = packet; haveAltimeter = YES;
        pthread_mutex_unlock(&motionLock);
        for (CMAltimeter *altimeter in [table(&altimeters) allObjects]) {
            if (![objc_getAssociatedObject(altimeter, &altimeterActiveKey) boolValue]) continue;
            IOMAltitudeData *data = [[IOMAltitudeData alloc] initWithAltimeter:&packet];
            deliver(objc_getAssociatedObject(altimeter, &altimeterQueueKey),
                    objc_getAssociatedObject(altimeter, &altimeterHandlerKey), data);
            [data release];
        }
    }
}

@implementation CMMotionManager (IOSRuntimeMotion)
+ (CMAuthorizationStatus)authorizationStatus { return CMAuthorizationStatusAuthorized; }
- (BOOL)isAccelerometerAvailable { return iosruntime_motion_available(5) != 0; }
- (BOOL)isGyroAvailable { return iosruntime_motion_available(5) != 0; }
- (BOOL)isMagnetometerAvailable { return iosruntime_motion_available(5) != 0; }
- (BOOL)isDeviceMotionAvailable { return iosruntime_motion_available(5) != 0; }
- (BOOL)isAccelerometerActive { return (maskOf(self) & 1) != 0; }
- (BOOL)isGyroActive { return (maskOf(self) & 2) != 0; }
- (BOOL)isDeviceMotionActive { return (maskOf(self) & 4) != 0; }
- (NSTimeInterval)accelerometerUpdateInterval {
    NSNumber *v = objc_getAssociatedObject(self, &updateIntervalKey);
    return v ? v.doubleValue : 0.01;
}
- (void)setAccelerometerUpdateInterval:(NSTimeInterval)value {
    setObject(self, &updateIntervalKey, @(value));
}
- (NSTimeInterval)gyroUpdateInterval { return self.accelerometerUpdateInterval; }
- (void)setGyroUpdateInterval:(NSTimeInterval)value { [self setAccelerometerUpdateInterval:value]; }
- (NSTimeInterval)magnetometerUpdateInterval { return self.accelerometerUpdateInterval; }
- (void)setMagnetometerUpdateInterval:(NSTimeInterval)value { [self setAccelerometerUpdateInterval:value]; }
- (NSTimeInterval)deviceMotionUpdateInterval {
    NSNumber *v = objc_getAssociatedObject(self, &deviceMotionIntervalKey);
    return v ? v.doubleValue : 0.01;
}
- (void)setDeviceMotionUpdateInterval:(NSTimeInterval)value {
    setObject(self, &deviceMotionIntervalKey, @(value));
}
- (BOOL)showsDeviceMovementDisplay {
    return [objc_getAssociatedObject(self, &showsMovementKey) boolValue];
}
- (void)setShowsDeviceMovementDisplay:(BOOL)value {
    objc_setAssociatedObject(self, &showsMovementKey, @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
- (CMAttitudeReferenceFrame)availableAttitudeReferenceFrames {
    return CMAttitudeReferenceFrameXArbitraryZVertical |
           CMAttitudeReferenceFrameXArbitraryCorrectedZVertical |
           CMAttitudeReferenceFrameXMagneticNorthZVertical |
           CMAttitudeReferenceFrameXTrueNorthZVertical;
}
- (CMAttitudeReferenceFrame)attitudeReferenceFrame {
    NSNumber *v = objc_getAssociatedObject(self, &referenceFrameKey);
    return v ? v.integerValue : CMAttitudeReferenceFrameXArbitraryZVertical;
}
- (void)startAccelerometerUpdates {
    setCopy(self, &accelerometerHandlerKey, nil);
    setObject(self, &accelerometerQueueKey, nil);
    updateMotionMask(self, 1, YES);
}
- (void)startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMAccelerometerData *, NSError *))handler {
    setObject(self, &accelerometerQueueKey, queue);
    setCopy(self, &accelerometerHandlerKey, handler);
    updateMotionMask(self, 1, YES);
}
- (void)stopAccelerometerUpdates { updateMotionMask(self, 1, NO); }
- (void)startGyroUpdates {
    setCopy(self, &gyroHandlerKey, nil);
    setObject(self, &gyroQueueKey, nil);
    updateMotionMask(self, 2, YES);
}
- (void)startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMGyroData *, NSError *))handler {
    setObject(self, &gyroQueueKey, queue);
    setCopy(self, &gyroHandlerKey, handler);
    updateMotionMask(self, 2, YES);
}
- (void)stopGyroUpdates { updateMotionMask(self, 2, NO); }
- (void)startMagnetometerUpdates {
    setCopy(self, &magnetometerHandlerKey, nil);
    setObject(self, &magnetometerQueueKey, nil);
    updateMotionMask(self, 8, YES);
}
- (void)startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMMagnetometerData *, NSError *))handler {
    setObject(self, &magnetometerQueueKey, queue);
    setCopy(self, &magnetometerHandlerKey, handler);
    updateMotionMask(self, 8, YES);
}
- (void)stopMagnetometerUpdates { updateMotionMask(self, 8, NO); }
- (void)startDeviceMotionUpdates {
    setCopy(self, &deviceMotionHandlerKey, nil);
    setObject(self, &deviceMotionQueueKey, nil);
    updateMotionMask(self, 4, YES);
}
- (void)startDeviceMotionUpdatesToQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMDeviceMotion *, NSError *))handler {
    setObject(self, &deviceMotionQueueKey, queue);
    setCopy(self, &deviceMotionHandlerKey, handler);
    updateMotionMask(self, 4, YES);
}
- (void)startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame {
    objc_setAssociatedObject(self, &referenceFrameKey, @(frame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self startDeviceMotionUpdates];
}
- (void)startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)frame toQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMDeviceMotion *, NSError *))handler {
    objc_setAssociatedObject(self, &referenceFrameKey, @(frame), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self startDeviceMotionUpdatesToQueue:queue withHandler:handler];
}
- (void)stopDeviceMotionUpdates { updateMotionMask(self, 4, NO); }
- (CMAccelerometerData *)accelerometerData {
    pthread_mutex_lock(&motionLock);
    BOOL ok = haveMotion; MotionPacket p = latestMotion;
    pthread_mutex_unlock(&motionLock);
    return ok ? [[[IOMAccelerometerData alloc] initWithPacket:&p] autorelease] : nil;
}
- (CMGyroData *)gyroData {
    pthread_mutex_lock(&motionLock);
    BOOL ok = haveMotion; MotionPacket p = latestMotion;
    pthread_mutex_unlock(&motionLock);
    return ok ? [[[IOMGyroData alloc] initWithPacket:&p] autorelease] : nil;
}
- (CMMagnetometerData *)magnetometerData {
    pthread_mutex_lock(&motionLock);
    BOOL ok = haveMotion; MotionPacket p = latestMotion;
    pthread_mutex_unlock(&motionLock);
    return ok ? [[[IOMMagnetometerData alloc] initWithPacket:&p] autorelease] : nil;
}
- (CMDeviceMotion *)deviceMotion {
    pthread_mutex_lock(&motionLock);
    BOOL ok = haveMotion; MotionPacket p = latestMotion;
    pthread_mutex_unlock(&motionLock);
    return ok ? [[[IOMDeviceMotion alloc] initWithPacket:&p] autorelease] : nil;
}
@end

@implementation CMAltimeter (IOSRuntimeAltimeter)
+ (BOOL)isRelativeAltitudeAvailable { return iosruntime_motion_available(6) != 0; }
+ (CMAuthorizationStatus)authorizationStatus { return CMAuthorizationStatusAuthorized; }
- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue withHandler:(void (^)(CMAltitudeData *, NSError *))handler {
    [table(&altimeters) addObject:self];
    setObject(self, &altimeterQueueKey, queue);
    setCopy(self, &altimeterHandlerKey, handler);
    if (![objc_getAssociatedObject(self, &altimeterActiveKey) boolValue]) {
        objc_setAssociatedObject(self, &altimeterActiveKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        altimeterUsers++;
        iosruntime_motion_request(AltimeterOn);
    }
}
- (void)stopRelativeAltitudeUpdates {
    if (![objc_getAssociatedObject(self, &altimeterActiveKey) boolValue]) return;
    objc_setAssociatedObject(self, &altimeterActiveKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (--altimeterUsers < 0) altimeterUsers = 0;
    if (!altimeterUsers) iosruntime_motion_request(AltimeterOff);
}
@end

@implementation CMMotionActivityManager (IOSRuntimeActivity)
+ (BOOL)isActivityAvailable { return NO; }
+ (CMAuthorizationStatus)authorizationStatus { return CMAuthorizationStatusAuthorized; }
@end
