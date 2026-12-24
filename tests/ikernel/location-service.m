// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>

@interface LocationServiceProbe : NSObject <CLLocationManagerDelegate>
@property(nonatomic) unsigned fixes, headings;
@property(nonatomic) BOOL invalid;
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
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:20];
        while (end.timeIntervalSinceNow > 0 && (probe.fixes < 3 ||
               (CLLocationManager.headingAvailable && !probe.headings)))
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        [manager stopUpdatingHeading]; [manager stopUpdatingLocation];
        BOOL ok = !probe.invalid && probe.fixes >= 3 &&
            (!CLLocationManager.headingAvailable || probe.headings > 0);
        fprintf(stderr, "%s location updates=%u headings=%u\n",
                ok ? "PASSED" : "FAILED", probe.fixes, probe.headings);
        return ok ? 0 : 1;
    }
}
