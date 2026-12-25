// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreMotion/CoreMotion.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>

__attribute__((used, section("__TEXT,__info_plist")))
static const char probeInfo[] =
"<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
"<plist version=\"1.0\"><dict>"
"<key>CFBundleIdentifier</key><string>dev.iosruntime.probe.native-motion</string>"
"<key>CFBundleName</key><string>NativeMotion</string>"
"<key>NSMotionUsageDescription</key><string>验证原生运动服务和传感器回调</string>"
"</dict></plist>";

static const char *names[] = {"accelerometer", "gyro", "magnetometer", "device-motion"};
static BOOL injected(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (name && (strstr(name, "RuntimeApplication") || strstr(name, "libRuntimeLocation"))) return YES;
    }
    return NO;
}
static BOOL vectorValid(double x, double y, double z) { return isfinite(x) && isfinite(y) && isfinite(z); }
static void pump(NSTimeInterval duration) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:duration];
    while (end.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:MIN(0.05, end.timeIntervalSinceNow)]];
}

@interface NativeMotionProbe : NSObject {
@public
    NSUInteger counts[4], callbacks[4], failures, phase;
    NSTimeInterval latest[4], phaseStart;
    BOOL stopped;
}
- (void)fail:(const char *)reason sensor:(NSUInteger)sensor;
- (void)sample:(NSUInteger)sensor timestamp:(NSTimeInterval)timestamp valid:(BOOL)valid error:(NSError *)error values:(NSString *)values;
@end
@implementation NativeMotionProbe
- (void)fail:(const char *)reason sensor:(NSUInteger)sensor {
    ++failures;
    fprintf(stderr, "NATIVE_MOTION FAIL phase=%lu sensor=%s reason=%s\n", (unsigned long)phase,
            sensor < 4 ? names[sensor] : "all", reason);
}
- (void)sample:(NSUInteger)sensor timestamp:(NSTimeInterval)timestamp valid:(BOOL)valid error:(NSError *)error values:(NSString *)values {
    ++callbacks[sensor];
    if (!NSThread.isMainThread) [self fail:"callback-thread" sensor:sensor];
    if (stopped) [self fail:"callback-after-stop" sensor:sensor];
    if (error) {
        fprintf(stderr, "NATIVE_MOTION error phase=%lu sensor=%s domain=%s code=%ld\n",
                (unsigned long)phase, names[sensor], error.domain.UTF8String, (long)error.code);
        [self fail:"callback-error" sensor:sensor];
        return;
    }
    if (!valid || !isfinite(timestamp) || timestamp <= 0) { [self fail:"invalid-sample" sensor:sensor]; return; }
    NSTimeInterval age = NSProcessInfo.processInfo.systemUptime - timestamp;
    if (!isfinite(age) || fabs(age) > 5 || timestamp < phaseStart || timestamp <= latest[sensor]) return;
    latest[sensor] = timestamp;
    ++counts[sensor];
    if (counts[sensor] <= 3)
        fprintf(stderr, "NATIVE_MOTION sample phase=%lu sensor=%s count=%lu age=%.3f main_thread=%d %s\n",
                (unsigned long)phase, names[sensor], (unsigned long)counts[sensor], age,
                NSThread.isMainThread, values.UTF8String);
}
@end

static void subscribe(CMMotionManager *manager, NativeMotionProbe *probe) {
    probe->stopped = NO;
    probe->phaseStart = NSProcessInfo.processInfo.systemUptime;
    memset(probe->counts, 0, sizeof probe->counts);
    memset(probe->latest, 0, sizeof probe->latest);
    NSOperationQueue *queue = NSOperationQueue.mainQueue;
    if (manager.accelerometerAvailable) [manager startAccelerometerUpdatesToQueue:queue withHandler:^(CMAccelerometerData *data, NSError *error) {
        CMAcceleration a = data.acceleration;
        [probe sample:0 timestamp:data.timestamp valid:data && vectorValid(a.x,a.y,a.z) error:error
                values:[NSString stringWithFormat:@"x=%.5f y=%.5f z=%.5f",a.x,a.y,a.z]];
    }];
    if (manager.gyroAvailable) [manager startGyroUpdatesToQueue:queue withHandler:^(CMGyroData *data, NSError *error) {
        CMRotationRate r = data.rotationRate;
        [probe sample:1 timestamp:data.timestamp valid:data && vectorValid(r.x,r.y,r.z) error:error
                values:[NSString stringWithFormat:@"x=%.5f y=%.5f z=%.5f",r.x,r.y,r.z]];
    }];
    if (manager.magnetometerAvailable) [manager startMagnetometerUpdatesToQueue:queue withHandler:^(CMMagnetometerData *data, NSError *error) {
        CMMagneticField m = data.magneticField;
        [probe sample:2 timestamp:data.timestamp valid:data && vectorValid(m.x,m.y,m.z) error:error
                values:[NSString stringWithFormat:@"x=%.3f y=%.3f z=%.3f",m.x,m.y,m.z]];
    }];
    if (manager.deviceMotionAvailable) [manager startDeviceMotionUpdatesToQueue:queue withHandler:^(CMDeviceMotion *data, NSError *error) {
        CMAcceleration g = data.gravity, u = data.userAcceleration;
        CMRotationRate r = data.rotationRate;
        CMQuaternion q = data.attitude.quaternion;
        double norm = q.x*q.x+q.y*q.y+q.z*q.z+q.w*q.w;
        BOOL valid = data && data.attitude && vectorValid(g.x,g.y,g.z) && vectorValid(u.x,u.y,u.z) &&
                vectorValid(r.x,r.y,r.z) && isfinite(norm) && norm > .5 && norm < 1.5;
        [probe sample:3 timestamp:data.timestamp valid:valid error:error
                values:[NSString stringWithFormat:@"gravity=%.4f,%.4f,%.4f rotation=%.4f,%.4f,%.4f quaternion_norm=%.4f",
                        g.x,g.y,g.z,r.x,r.y,r.z,norm]];
    }];
}
static void waitSamples(CMMotionManager *manager, NativeMotionProbe *probe, NSTimeInterval timeout) {
    BOOL available[] = {manager.accelerometerAvailable,manager.gyroAvailable,manager.magnetometerAvailable,manager.deviceMotionAvailable};
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (end.timeIntervalSinceNow > 0) {
        BOOL ready = YES;
        for (NSUInteger i=0;i<4;++i) if (available[i] && probe->counts[i]<3) ready=NO;
        if (ready) break;
        pump(.05);
    }
    for (NSUInteger i=0;i<4;++i) {
        fprintf(stderr,"NATIVE_MOTION phase=%lu sensor=%s samples=%lu callbacks=%lu\n",
                (unsigned long)probe->phase,names[i],(unsigned long)probe->counts[i],(unsigned long)probe->callbacks[i]);
        if (available[i] && probe->counts[i]<3) [probe fail:"sample-timeout" sensor:i];
    }
}
static void stopSamples(CMMotionManager *manager, NativeMotionProbe *probe) {
    [manager stopAccelerometerUpdates]; [manager stopGyroUpdates];
    [manager stopMagnetometerUpdates]; [manager stopDeviceMotionUpdates];
    pump(.3);
    probe->stopped=YES;
    NSUInteger before[4]; memcpy(before,probe->callbacks,sizeof before);
    pump(1.5);
    for (NSUInteger i=0;i<4;++i)
        fprintf(stderr,"NATIVE_MOTION stopped sensor=%s callback_delta=%lu\n",names[i],(unsigned long)(probe->callbacks[i]-before[i]));
    if (manager.accelerometerActive || manager.gyroActive || manager.magnetometerActive || manager.deviceMotionActive)
        [probe fail:"active-after-stop" sensor:4];
}

static bool checkAuthorization(void) {
    CMAuthorizationStatus status = [CMAltimeter authorizationStatus];
    void (*request)(CFStringRef, CFDictionaryRef, void (^)(bool)) = dlsym(RTLD_DEFAULT, "TCCAccessRequest");
    CFStringRef *motion = dlsym(RTLD_DEFAULT, "kTCCServiceMotion");
    if (!request || !motion) return false;
    __block int result = -1;
    request(*motion, NULL, ^(bool allowed) {
        dispatch_async(dispatch_get_main_queue(), ^{ result = allowed; });
    });
    for (int i = 0; i < 60 && result < 0; ++i) pump(.05);
    fprintf(stderr,"NATIVE_MOTION authorization=%ld request=%d\n", (long)status, result);
    return (status == CMAuthorizationStatusAuthorized && result == 1) ||
           (status == CMAuthorizationStatusDenied && result == 0);
}

static bool checkHidService(uint32_t page, uint32_t usage, bool expected) {
    CFTypeRef (*create)(CFAllocatorRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCreateSimpleClient");
    CFArrayRef (*services)(CFTypeRef) = dlsym(RTLD_DEFAULT, "IOHIDEventSystemClientCopyServices");
    bool (*matches)(CFTypeRef, uint32_t, uint32_t) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientConformsTo");
    bool (*openPath)(CFTypeRef, CFDictionaryRef) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientFastPathInit");
    CFTypeRef (*copyEvent)(CFTypeRef, CFTypeRef, uint32_t) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientFastPathCopyEvent");
    void (*closePath)(CFTypeRef) = dlsym(RTLD_DEFAULT, "IOHIDServiceClientFastPathInvalidate");
    if (!create || !services || !matches || !openPath || !copyEvent || !closePath) return false;
    CFTypeRef client = create(NULL);
    if (!client) return false;
    void (*match)(CFTypeRef, CFDictionaryRef) = dlsym(RTLD_DEFAULT,"IOHIDEventSystemClientSetMatching");
    void (*schedule)(CFTypeRef, CFRunLoopRef, CFStringRef) = dlsym(RTLD_DEFAULT,"IOHIDEventSystemClientScheduleWithRunLoop");
    void (*unschedule)(CFTypeRef, CFRunLoopRef, CFStringRef) = dlsym(RTLD_DEFAULT,"IOHIDEventSystemClientUnscheduleWithRunLoop");
    if (!match || !schedule || !unschedule) { CFRelease(client); return false; }
    match(client, (__bridge CFDictionaryRef)@{@"PrimaryUsagePage":@(page),@"PrimaryUsage":@(usage)});
    schedule(client, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    pump(.3);
    CFArrayRef list = services(client);
    bool ok = false;
    bool fastPath = page == 0xff0c;
    for (CFIndex i = 0; list && i < CFArrayGetCount(list); ++i) {
        CFTypeRef service = CFArrayGetValueAtIndex(list, i);
        if (!matches(service, page, usage)) continue;
        if (!fastPath) { ok = true; break; }
        if (!openPath(service, NULL)) continue;
        CFTypeRef event = copyEvent(service, NULL, 0);
        ok = event != NULL;
        if (event) CFRelease(event);
        closePath(service);
        break;
    }
    if (fastPath)
        fprintf(stderr, "NATIVE_MOTION fastpath services=%ld sample=%d\n", list ? CFArrayGetCount(list) : 0L, ok);
    else
        fprintf(stderr, "NATIVE_MOTION barometer=%d hid=%d native=%d\n", expected, ok, CMAltimeter.isRelativeAltitudeAvailable);
    if (list) CFRelease(list);
    unschedule(client, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    CFRelease(client);
    return ok == expected;
}

static void checkPressure(NativeMotionProbe *probe) {
    CMAltimeter *sensor = [CMAltimeter new];
    __block int count = 0;
    __block double last = 0;
    [sensor startRelativeAltitudeUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAltitudeData *data, NSError *error) {
        double pressure = data.pressure.doubleValue, height = data.relativeAltitude.doubleValue;
        fprintf(stderr, "NATIVE_MOTION altitude pressure=%.5f relative=%.5f timestamp=%.4f error=%ld\n",
                pressure, height, data.timestamp, (long)error.code);
        if (error || pressure < 30 || pressure > 120 || !isfinite(pressure) || !isfinite(height) || data.timestamp <= last)
            [probe fail:"pressure-sample" sensor:4];
        if (count == 0 && fabs(height) > .01) [probe fail:"pressure-baseline" sensor:4];
        last = data.timestamp;
        ++count;
    }];
    for (int i = 0; i < 160 && count < 3; ++i) pump(.05);
    [sensor stopRelativeAltitudeUpdates];
    if (count < 3) [probe fail:"pressure-timeout" sensor:4];
    pump(.3);
    int before = count;
    pump(1.2);
    if (count != before) [probe fail:"pressure-after-stop" sensor:4];
}

int main(void) {
    @autoreleasepool {
        if (injected()) { fputs("NATIVE_MOTION FAIL injected=1\n",stderr); return 1; }
        fprintf(stderr, "NATIVE_MOTION pid=%d\n", getpid());
        NativeMotionProbe *probe=[NativeMotionProbe new];
        CMMotionManager *manager=[CMMotionManager new];
        manager.accelerometerUpdateInterval=.05; manager.gyroUpdateInterval=.05;
        manager.magnetometerUpdateInterval=.05; manager.deviceMotionUpdateInterval=.05;
        BOOL available[]={manager.accelerometerAvailable,manager.gyroAvailable,manager.magnetometerAvailable,manager.deviceMotionAvailable};
        if (!checkAuthorization()) [probe fail:"authorization" sensor:4];
        fprintf(stderr,"NATIVE_MOTION capabilities accelerometer=%d gyro=%d magnetometer=%d device_motion=%d altimeter=%d injected=0\n",
                available[0],available[1],available[2],available[3],CMAltimeter.isRelativeAltitudeAvailable);
        for (NSUInteger i=0;i<4;++i) if (!available[i]) [probe fail:"unavailable" sensor:i];
        probe->phase=1; subscribe(manager,probe); waitSamples(manager,probe,20);
        if (!checkHidService(0xff0c, 5, true)) [probe fail:"fastpath" sensor:3];
        stopSamples(manager,probe);
        probe->phase=2; subscribe(manager,probe); waitSamples(manager,probe,15);
        if (!checkHidService(0xff0c, 5, true)) [probe fail:"fastpath" sensor:3];
        stopSamples(manager,probe);
        bool barometer = getenv("PROBE_BAROMETER") && !strcmp(getenv("PROBE_BAROMETER"), "1");
        if (!checkHidService(0x20, 0x31, barometer)) [probe fail:"barometer-hid" sensor:4];
        if (CMAltimeter.isRelativeAltitudeAvailable != barometer) [probe fail:"barometer-capability" sensor:4];
        if (barometer && CMAltimeter.isRelativeAltitudeAvailable && [CMAltimeter authorizationStatus] == CMAuthorizationStatusAuthorized) {
            for (int round = 0; round < 2; ++round) checkPressure(probe);
        }
        if (injected()) [probe fail:"injected-during-run" sensor:4];
        fprintf(stderr,"NATIVE_MOTION summary=%s failures=%lu injected=%d\n",probe->failures?"FAIL":"PASS",(unsigned long)probe->failures,injected());
        return probe->failures?1:0;
    }
}
