// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#import <CoreMotion/CoreMotion.h>

@interface LocationServiceProbe : NSObject <CLLocationManagerDelegate>
@property(nonatomic) unsigned fixes, headings, motion, altimeter;
@property(nonatomic) BOOL invalid, motionInvalid;
@end
@implementation LocationServiceProbe
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    for (CLLocation *location in locations) {
        if (!NSThread.isMainThread || manager.authorizationStatus != kCLAuthorizationStatusAuthorizedWhenInUse ||
            !CLLocationCoordinate2DIsValid(location.coordinate) || location.horizontalAccuracy < 0 ||
            !location.sourceInformation)
            self.invalid = YES;
        // CoreLocation may deliver a cached fix before current updates.
        if (fabs(location.timestamp.timeIntervalSinceNow) > 15) continue;
        ++self.fixes;
        fprintf(stderr, "LOCATION fix=%u accuracy=%.1f age=%.2f simulated=%d accessory=%d\n", self.fixes,
                location.horizontalAccuracy, -location.timestamp.timeIntervalSinceNow,
                location.sourceInformation.isSimulatedBySoftware,
                location.sourceInformation.isProducedByAccessory);
    }
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)heading {
    (void)manager;
    if (!NSThread.isMainThread || heading.magneticHeading < 0 || heading.magneticHeading >= 360)
        self.invalid = YES;
    ++self.headings;
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    (void)manager;
    fprintf(stderr, "LOCATION error=%s\n", error.description.UTF8String);
    self.invalid = YES;
}
@end
int main(void) {
    @autoreleasepool {
        LocationServiceProbe *probe = [LocationServiceProbe new];
        CLLocationManager *manager = [CLLocationManager new];
        manager.delegate = probe;
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation;
        manager.distanceFilter = kCLDistanceFilterNone;
        manager.headingFilter = kCLHeadingFilterNone;
        [manager requestWhenInUseAuthorization];
        [manager startUpdatingLocation];
        [manager startUpdatingHeading];
        CMMotionManager *motion = [CMMotionManager new];
        motion.deviceMotionUpdateInterval = 0.05;
        BOOL motionAvailable = motion.deviceMotionAvailable;
        if (motionAvailable) {
            [motion startDeviceMotionUpdatesToQueue:NSOperationQueue.mainQueue
                withHandler:^(CMDeviceMotion *data, NSError *error) {
                if (error || !data || !data.attitude || data.timestamp <= 0)
                    probe.motionInvalid = YES;
                else {
                    ++probe.motion;
                    if (probe.motion == 1)
                        fprintf(stderr, "LOCATION motion attitude=%.2f,%.2f,%.2f gravity=%.2f,%.2f,%.2f user=%.2f,%.2f,%.2f rate=%.2f,%.2f,%.2f\n",
                                data.attitude.roll, data.attitude.pitch, data.attitude.yaw,
                                data.gravity.x, data.gravity.y, data.gravity.z,
                                data.userAcceleration.x, data.userAcceleration.y, data.userAcceleration.z,
                                data.rotationRate.x, data.rotationRate.y, data.rotationRate.z);
                }
            }];
        }
        CMAltimeter *altimeter = [CMAltimeter new];
        BOOL altimeterAvailable = CMAltimeter.isRelativeAltitudeAvailable;
        if (altimeterAvailable) {
            [altimeter startRelativeAltitudeUpdatesToQueue:NSOperationQueue.mainQueue
                withHandler:^(CMAltitudeData *data, NSError *error) {
                if (error || !data || !data.relativeAltitude || !data.pressure)
                    probe.motionInvalid = YES;
                else {
                    ++probe.altimeter;
                    if (probe.altimeter == 1)
                        fprintf(stderr, "LOCATION altimeter relative=%.2f pressure=%.2f\n",
                                data.relativeAltitude.doubleValue, data.pressure.doubleValue);
                }
            }];
        }
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:20];
        while (end.timeIntervalSinceNow > 0 && (probe.fixes < 3 || !probe.headings ||
               probe.motion < 3 || (altimeterAvailable && probe.altimeter < 1)))
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        [manager stopUpdatingHeading]; [manager stopUpdatingLocation];
        [motion stopDeviceMotionUpdates];
        [altimeter stopRelativeAltitudeUpdates];
        BOOL ok = !probe.invalid && !probe.motionInvalid && probe.fixes >= 3 &&
            (!CLLocationManager.headingAvailable || probe.headings > 0) &&
            (!motionAvailable || probe.motion >= 3) &&
            (!altimeterAvailable || probe.altimeter >= 1);
        fprintf(stderr, "%s location updates=%u headings=%u motion=%u altimeter=%u\n",
                ok ? "PASSED" : "FAILED", probe.fixes, probe.headings, probe.motion, probe.altimeter);
        return ok ? 0 : 1;
    }
}
