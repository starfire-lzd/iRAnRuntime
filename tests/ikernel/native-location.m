// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <CoreLocation/CoreLocation.h>
#include <mach-o/dyld.h>
#include <math.h>
#import <xpc/xpc.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/socket.h>
#include "../../guest/ipc/unix.h"
#include <string.h>

@interface CLLocation (NativeLocationProbeRecord)
- (CLLocationCoordinate2D)rawCoordinate;
@end

__attribute__((used, section("__TEXT,__info_plist")))
static const char probeInfo[] =
"<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
"<plist version=\"1.0\"><dict>"
"<key>CFBundleIdentifier</key><string>dev.iosruntime.probe.native-location</string>"
"<key>CFBundleName</key><string>NativeLocation</string>"
"<key>NSLocationWhenInUseUsageDescription</key><string>验证原生定位服务授权和回调</string>"
"</dict></plist>";

typedef NS_ENUM(NSUInteger, ProbePhase) {
    ProbeIdle, ProbeStreaming, ProbeDraining, ProbeStopped, ProbeRestarted, ProbeSingle
};

static BOOL bridgeLoaded(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (name && (strstr(name, "libRuntimeLocation") || strstr(name, "libRuntimeApplication"))) return YES;
    }
    return NO;
}

static void pump(NSTimeInterval seconds) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (end.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:MIN(0.05, end.timeIntervalSinceNow)]];
}

static NSDictionary *readCalibrationReply(const char *name, const char *expectedName) {
    typedef xpc_connection_t (*Connect)(const char *, dispatch_queue_t, uint64_t);
    Connect connect = dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
    if (!connect) return nil;
    xpc_connection_t peer = connect("com.apple.locationd.registration", NULL, 0);
    if (!peer) return nil;
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) { (void)event; });
    xpc_connection_resume(peer);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "kCLConnectionMessageNameKey", name);
    xpc_object_t reply = xpc_connection_send_message_with_reply_sync(peer, request);
    xpc_connection_cancel(peer);
    if (!reply || xpc_get_type(reply) != XPC_TYPE_DICTIONARY ||
        !xpc_dictionary_get_bool(reply, "kCLConnectionMessageIsReplyingKey")) return nil;
    const char *replyName = xpc_dictionary_get_string(reply, "kCLConnectionMessageNameKey");
    if (!replyName || strcmp(replyName, expectedName)) return nil;
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(reply, "kCLConnectionMessageInfoKey", &length);
    if (!bytes) return nil;
    NSSet *classes = [NSSet setWithObjects:NSDictionary.class, NSString.class, NSData.class, NSNumber.class, nil];
    NSDictionary *info = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes
        fromData:[NSData dataWithBytes:bytes length:length] error:NULL];
    fprintf(stderr, "NATIVE_LOCATION compass request=%s reply=%s CMErrorMessage=%ld\n",
            name, replyName, (long)[info[@"CMErrorMessage"] integerValue]);
    return info;
}

static NSDictionary *readCalibration(void) {
    NSDictionary *native = readCalibrationReply("kCLConnectionMessageCompassCalibrationData", "kCLConnectionMessageError");
    if (native.count != 1 || ![native[@"CMErrorMessage"] isEqual:@103]) return nil;
    NSDictionary *info = readCalibrationReply("RuntimeConnectionMessageMagnetometerCalibration",
        "RuntimeConnectionMessageMagnetometerCalibration");
    if (!info || info[@"CMCompassCalibrationData"]) return nil;
    NSData *payload = info[@"RuntimeMagnetometerCalibration"];
    return payload ? [NSPropertyListSerialization propertyListWithData:payload options:0 format:NULL error:NULL] : @{};
}

@interface NativeLocationProbe : NSObject <CLLocationManagerDelegate>
@property(nonatomic) ProbePhase phase;
@property(nonatomic) NSUInteger fixes, headings, locationCallbacks, headingCallbacks, authorizationCallbacks, failures;
@property(nonatomic) NSTimeInterval phaseStart, lastFix;
@property(nonatomic) BOOL singleFailed, calibrated;
@property(nonatomic, strong) NSMutableArray<CLLocation *> *samples;
- (void)fail:(const char *)reason;
@end

@implementation NativeLocationProbe
- (void)fail:(const char *)reason {
    ++self.failures;
    fprintf(stderr, "NATIVE_LOCATION FAIL phase=%lu reason=%s\n", (unsigned long)self.phase, reason);
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    ++self.authorizationCallbacks;
    if (!NSThread.isMainThread) [self fail:"authorization-callback-thread"];
    fprintf(stderr, "NATIVE_LOCATION authorization status=%d main_thread=%d\n", manager.authorizationStatus, NSThread.isMainThread);
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    ++self.locationCallbacks;
    if (!NSThread.isMainThread) [self fail:"location-callback-thread"];
    if (self.phase == ProbeStopped) [self fail:"location-after-stop"];
    CLAuthorizationStatus authorization = manager.authorizationStatus;
    if (authorization != kCLAuthorizationStatusAuthorizedWhenInUse && authorization != kCLAuthorizationStatusAuthorizedAlways)
        [self fail:"location-without-authorization"];
    for (CLLocation *location in locations) {
        NSTimeInterval timestamp = location.timestamp.timeIntervalSinceReferenceDate;
        NSTimeInterval age = -location.timestamp.timeIntervalSinceNow;
        if (!CLLocationCoordinate2DIsValid(location.coordinate) || !isfinite(location.horizontalAccuracy) ||
                location.horizontalAccuracy < 0 || !location.timestamp || timestamp <= 0 || !isfinite(timestamp) || !isfinite(age)) {
            [self fail:"invalid-location"];
            continue;
        }
        if (!location.sourceInformation || location.sourceInformation.isSimulatedBySoftware) {
            [self fail:"location-source-not-real"];
            continue;
        }
        BOOL active = self.phase == ProbeStreaming || self.phase == ProbeRestarted || self.phase == ProbeSingle;
        BOOL fresh = fabs(age) <= 15 && (self.phase == ProbeSingle || timestamp >= self.phaseStart);
        if (!active || !fresh || timestamp <= self.lastFix) continue;
        if (fabs(location.rawCoordinate.latitude - location.coordinate.latitude) > 1e-7 ||
                fabs(location.rawCoordinate.longitude - location.coordinate.longitude) > 1e-7)
            [self fail:"raw-coordinate"];
        if (self.phase == ProbeStreaming) {
            CLLocation *snapshot = [CLLocationManager new].location;
            if (snapshot && fabs(snapshot.timestamp.timeIntervalSinceReferenceDate - timestamp) < 0.001) {
                BOOL latitude = fabs(snapshot.coordinate.latitude - location.coordinate.latitude) < 1e-7 &&
                    fabs(snapshot.rawCoordinate.latitude - location.coordinate.latitude) < 1e-7;
                BOOL longitude = fabs(snapshot.coordinate.longitude - location.coordinate.longitude) < 1e-7 &&
                    fabs(snapshot.rawCoordinate.longitude - location.coordinate.longitude) < 1e-7;
                fprintf(stderr, "NATIVE_LOCATION synchronous latitude_match=%d longitude_match=%d\n",
                        latitude, longitude);
                if (!latitude || !longitude) [self fail:"synchronous-coordinate"];
                [self.samples addObject:location];
            }
        }
        self.lastFix = timestamp;
        ++self.fixes;
        fprintf(stderr, "NATIVE_LOCATION fix phase=%lu count=%lu accuracy=%.1f age=%.2f main_thread=%d simulated=0\n",
                (unsigned long)self.phase, (unsigned long)self.fixes, location.horizontalAccuracy, age, NSThread.isMainThread);
    }
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)heading {
    (void)manager;
    ++self.headingCallbacks;
    if (!NSThread.isMainThread) [self fail:"heading-callback-thread"];
    if (self.phase == ProbeStopped) [self fail:"heading-after-stop"];
    NSTimeInterval timestamp = heading.timestamp.timeIntervalSinceReferenceDate;
    if (!isfinite(heading.magneticHeading) || heading.magneticHeading < 0 || heading.magneticHeading >= 360 ||
            !isfinite(heading.headingAccuracy) || !heading.timestamp || timestamp <= 0 || !isfinite(timestamp)) {
        [self fail:"invalid-heading"];
        return;
    }
    if (heading.headingAccuracy < 0 && heading.headingAccuracy != -1) { [self fail:"invalid-heading-accuracy"]; return; }
    if (fabs(heading.timestamp.timeIntervalSinceNow) > 15 || timestamp < self.phaseStart) return;
    if (self.phase != ProbeStreaming && self.phase != ProbeRestarted) return;
    ++self.headings;
    if (!self.calibrated && self.headings <= 12) {
        NSDictionary *record = readCalibration();
        if (!record) [self fail:"calibration-reply"];
        NSArray *v = record[@"sample"];
        if (v.count == 6 && fabs([record[@"headingTimestamp"] doubleValue] - heading.timestamp.timeIntervalSince1970) < 0.001) {
            double field[] = {heading.x, heading.y, heading.z};
            BOOL bias = NO;
            for (int i = 0; i < 3; ++i) {
                double offset = [v[i+3] doubleValue];
                bias |= offset != 0;
                if (fabs(field[i] - ([v[i] doubleValue] - offset)) > 1e-4) [self fail:"calibration-axis"];
            }
            self.calibrated = YES;
            fprintf(stderr, "NATIVE_LOCATION calibration phase=%lu axes=3 nonzero_bias=%d\n", (unsigned long)self.phase, bias);
        }
    }
    fprintf(stderr, "NATIVE_LOCATION heading phase=%lu count=%lu accuracy=%.2f age=%.3f main_thread=%d\n",
            (unsigned long)self.phase, (unsigned long)self.headings, heading.headingAccuracy, -heading.timestamp.timeIntervalSinceNow, NSThread.isMainThread);
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    (void)manager;
    if (!NSThread.isMainThread) [self fail:"error-callback-thread"];
    fprintf(stderr, "NATIVE_LOCATION error phase=%lu domain=%s code=%ld main_thread=%d\n",
            (unsigned long)self.phase, error.domain.UTF8String, (long)error.code, NSThread.isMainThread);
    if (self.phase == ProbeSingle) self.singleFailed = YES;
    if (![error.domain isEqualToString:kCLErrorDomain] || error.code != kCLErrorLocationUnknown)
        [self fail:"location-error"];
}
@end

static void beginPhase(NativeLocationProbe *probe, ProbePhase phase) {
    probe.phase = phase;
    probe.calibrated = NO;
    probe.phaseStart = NSDate.timeIntervalSinceReferenceDate;
    probe.lastFix = 0;
    probe.fixes = probe.headings = 0;
    probe.singleFailed = NO;
}

static void waitForUpdates(NativeLocationProbe *probe, NSUInteger fixes, NSUInteger headings, NSTimeInterval timeout) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (end.timeIntervalSinceNow > 0 && (probe.fixes < fixes || probe.headings < headings) && !probe.singleFailed)
        pump(0.05);
    if (probe.fixes < fixes) [probe fail:"location-update-timeout"];
    if (probe.headings < headings) [probe fail:"heading-update-timeout"];
}

static void stopAndVerify(CLLocationManager *manager, NativeLocationProbe *probe) {
    [manager stopUpdatingLocation];
    [manager stopUpdatingHeading];
    probe.phase = ProbeDraining;
    pump(0.3);
    probe.phase = ProbeStopped;
    NSUInteger locations = probe.locationCallbacks, headings = probe.headingCallbacks;
    pump(1.5);
    NSDictionary *record = readCalibration();
    if (!record || record.count) [probe fail:"calibration-after-stop"];
    fprintf(stderr, "NATIVE_LOCATION calibration_stopped empty=%d\n", record && !record.count);
    fprintf(stderr, "NATIVE_LOCATION stopped location_delta=%lu heading_delta=%lu\n",
            (unsigned long)(probe.locationCallbacks - locations), (unsigned long)(probe.headingCallbacks - headings));
}

// Compare timestamps and both axes with a second subscriber to the real hardware stream.
static BOOL matchesHardware(FILE *stream, NSArray<CLLocation *> *samples) {
    if (!stream) return NO;
    char *line = NULL;
    size_t capacity = 0;
    int matched = 0;
    BOOL equal = YES;
    for (int i = 0; i < 24 && getline(&line, &capacity, stream) > 0; ++i) {
        if (!strstr(line, "\"kind\":2")) continue;
        const char *fix = strstr(line, "\"fix\":[");
        double lat, lon, time;
        if (!fix || sscanf(fix + 7, "%lf,%lf,%*f,%*f,%*f,%*f,%*f,%*f,%*f,%lf", &lat, &lon, &time) != 3) continue;
        for (CLLocation *sample in samples) {
            if (fabs(sample.timestamp.timeIntervalSince1970 - time) > 0.001) continue;
            BOOL latitude = fabs(sample.coordinate.latitude - lat) < 1e-7;
            BOOL longitude = fabs(sample.coordinate.longitude - lon) < 1e-7;
            fprintf(stderr, "NATIVE_LOCATION hardware latitude_match=%d longitude_match=%d\n", latitude, longitude);
            equal &= latitude && longitude;
            ++matched;
            break;
        }
        if (matched >= 2) break;
    }
    free(line);
    fclose(stream);
    return matched && equal;
}

int main(void) {
    @autoreleasepool {
        if (bridgeLoaded()) {
            fprintf(stderr, "NATIVE_LOCATION FAIL bridge_loaded=1\n");
            return 1;
        }
        NativeLocationProbe *probe = [NativeLocationProbe new];
        CLLocationManager *manager = [CLLocationManager new];
        manager.delegate = probe;
        manager.desiredAccuracy = kCLLocationAccuracyBest;
        manager.distanceFilter = kCLDistanceFilterNone;
        manager.headingFilter = kCLHeadingFilterNone;
        BOOL enabled = CLLocationManager.locationServicesEnabled, headingAvailable = CLLocationManager.headingAvailable;
        fprintf(stderr, "NATIVE_LOCATION start bridge_loaded=0 services_enabled=%d heading_available=%d authorization=%d\n",
                enabled, headingAvailable, manager.authorizationStatus);
        if (!enabled) [probe fail:"location-services-disabled"];
        if (!headingAvailable) [probe fail:"heading-unavailable"];
        [manager requestWhenInUseAuthorization];
        NSDate *authorizationEnd = [NSDate dateWithTimeIntervalSinceNow:10];
        while (authorizationEnd.timeIntervalSinceNow > 0 &&
                (!probe.authorizationCallbacks || manager.authorizationStatus == kCLAuthorizationStatusNotDetermined)) pump(0.05);
        if (!probe.authorizationCallbacks) [probe fail:"authorization-callback-timeout"];
        CLAuthorizationStatus authorization = manager.authorizationStatus;
        if (authorization != kCLAuthorizationStatusAuthorizedWhenInUse && authorization != kCLAuthorizationStatusAuthorizedAlways)
            [probe fail:"authorization-not-granted"];
        if (enabled && (authorization == kCLAuthorizationStatusAuthorizedWhenInUse || authorization == kCLAuthorizationStatusAuthorizedAlways)) {
            probe.samples = [NSMutableArray array];
            int fd = runtime_connect_unix("/private/var/tmp/hl-location");
            FILE *stream = fd >= 0 ? fdopen(fd, "r") : NULL;
            if (stream) {
                struct timeval timeout = {2, 0};
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
                const char subscribe[] = "{\"action\":4}\n";
                runtime_write_all(fd, subscribe, sizeof subscribe - 1);
            } else if (fd >= 0) close(fd);
            beginPhase(probe, ProbeStreaming);
            [manager startUpdatingLocation];
            [manager startUpdatingHeading];
            waitForUpdates(probe, 3, headingAvailable ? 1 : 0, 20);
            if (!probe.samples.count) [probe fail:"synchronous-no-common-sample"];
            if (!matchesHardware(stream, probe.samples)) [probe fail:"hardware-coordinate"];
            CLLocation *cached = [CLLocationManager new].location;
            if (!cached || fabs(cached.timestamp.timeIntervalSinceNow) > 15 ||
                    cached.timestamp.timeIntervalSinceReferenceDate < probe.lastFix - 0.001)
                [probe fail:"synchronous-fix"];
            stopAndVerify(manager, probe);
            beginPhase(probe, ProbeRestarted);
            [manager startUpdatingLocation];
            [manager startUpdatingHeading];
            waitForUpdates(probe, 2, headingAvailable ? 1 : 0, 15);
            stopAndVerify(manager, probe);
            beginPhase(probe, ProbeSingle);
            [manager requestLocation];
            waitForUpdates(probe, 1, 0, 10);
            if (probe.singleFailed) [probe fail:"single-request-failed"];
            stopAndVerify(manager, probe);
        }
        manager.delegate = nil;
        if (bridgeLoaded()) [probe fail:"bridge-loaded-during-run"];
        fprintf(stderr, "NATIVE_LOCATION summary=%s failures=%lu authorization_callbacks=%lu location_callbacks=%lu heading_callbacks=%lu bridge_loaded=%d\n",
                probe.failures ? "FAIL" : "PASS", (unsigned long)probe.failures,
                (unsigned long)probe.authorizationCallbacks, (unsigned long)probe.locationCallbacks,
                (unsigned long)probe.headingCallbacks, bridgeLoaded());
        return probe.failures ? 1 : 0;
    }
}
