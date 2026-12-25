// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <notify.h>
#import <CoreLocation/CoreLocation.h>
#import "../../xpc/listener.h"
#import "service.h"
#import "source.h"
#import "synchronous.h"
#import "../board/execution.h"
#import "../permissions/service.h"
extern pid_t runtime_peer_pid(xpc_connection_t) __asm__("_xpc_connection_get_pid");

// 24B156 CoreLocation serializes the packed clientLocation value, not an archived CLLocation.
typedef struct __attribute__((packed)) {
    unsigned char prefix[100];
    CLLocationCoordinate2D rawCoordinate;
    unsigned char suffix[40];
} CLClientLocationRecord;
_Static_assert(sizeof(CLClientLocationRecord) == 156, "24B156 clientLocation");
@interface CLLocation (RuntimeClientRecord)
- (CLClientLocationRecord)clientLocation;
@end

typedef struct {
    double x, y, z, magnetic, north, accuracy, timestamp;
    double reserved[3];
    int32_t flags[2];
} CLClientHeadingRecord;

@interface LocationPeer : NSObject
@property(nonatomic, strong) xpc_connection_t connection;
@property(nonatomic) pid_t pid;
@property(nonatomic) BOOL registered, location, heading, background;
@property(nonatomic) double distance, headingFilter, angle;
@property(nonatomic, strong) CLLocation *previous;
@property(nonatomic, strong) NSNumber *lastHeading;
@property(nonatomic, strong) NSDictionary *authorization;
@end
@implementation LocationPeer
@end

// Registration, sensor events and disconnects run on the registration listener queue.
static RuntimeXpcListener *registration;
static NSDictionary *calibration;
static NSMutableSet<LocationPeer *> *clients;
static NSMutableDictionary<NSNumber *, NSValue *> *assertions;

static void sendEvent(LocationPeer *peer, const char *name, NSDictionary *info) {
    NSError *error = nil;
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:info requiringSecureCoding:YES error:&error];
    if (!data) { fprintf(stderr, "LocationService archive failed: %ld\n", (long)error.code); return; }
    xpc_object_t event = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(event, "kCLConnectionMessageNameKey", name);
    xpc_dictionary_set_bool(event, "kCLConnectionMessageIsReplyingKey", false);
    xpc_dictionary_set_data(event, "kCLConnectionMessageInfoKey", data.bytes, data.length);
    xpc_connection_send_message(peer.connection, event);
}

static void authorization(LocationPeer *peer, NSDictionary *state) {
    if (!peer.registered || !state[@"authorization"]) return;
    NSDictionary *info = @{@"kCLConnectionMessageStatusKey": state[@"authorization"],
                           @"kCLConnectionMessageCompensationKey": @0,
                           @"kCLConnectionMessageAuthorizedForWidgetUpdatesKey": @NO};
    if ([peer.authorization isEqual:info]) return;
    peer.authorization = info;
    sendEvent(peer, "kCLConnectionMessageAuthorizationStatus", info);
}

static void releaseLocation(NSNumber *pid) {
    ExecutionGrant grant;
    [assertions[pid] getValue:&grant size:sizeof grant];
    int error = runtime_execution_release(grant);
    if (!error) [assertions removeObjectForKey:pid];
    else fprintf(stderr, "LocationService revoke pid=%d error=%d\n", pid.intValue, error);
}

static void updateDemand(NSDictionary *state) {
    BOOL enabled = [state[@"connected"] boolValue] && [state[@"enabled"] boolValue] &&
        [state[@"authorization"] intValue] == kCLAuthorizationStatusAuthorizedWhenInUse;
    if (!enabled) runtime_location_sync_update(nil, nil);
    BOOL location = NO, heading = NO, background = NO;
    NSMutableSet<NSNumber *> *active = [NSMutableSet set];
    for (LocationPeer *peer in clients) {
        if (!enabled) { peer.previous = nil; peer.lastHeading = nil; }
        location |= peer.location;
        heading |= peer.heading;
        background |= peer.location && peer.background;
        if (enabled && [state[@"backgroundAuthorized"] boolValue] && peer.location && peer.background)
            [active addObject:@(peer.pid)];
    }
    for (NSNumber *pid in assertions.allKeys)
        if (![active containsObject:pid]) releaseLocation(pid);
    for (NSNumber *pid in active) {
        if (assertions[pid]) continue;
        RBRecord app = {.role = RB_APP, .pid = pid.intValue};
        ExecutionGrant grant;
        if (!rb_call(RB_QUERY, &app, 0) && app.pid == pid.intValue &&
            !runtime_execution_acquire(app, getpid(), RB_LOCATION, &grant))
            assertions[pid] = [NSValue valueWithBytes:&grant objCType:@encode(ExecutionGrant)];
    }
    if (!enabled || !heading) calibration = nil;
    runtime_location_source_update(enabled && location, enabled && heading, enabled && background);
}

static CLLocationSourceInformation *sourceFromFix(NSArray<NSNumber *> *v) {
    return [[CLLocationSourceInformation alloc]
        initWithSoftwareSimulationState:v[10].boolValue andExternalAccessoryState:v.count > 11 && v[11].boolValue];
}

static CLLocation *locationFromFix(NSArray<NSNumber *> *v) {
    return [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(v[0].doubleValue, v[1].doubleValue)
        altitude:v[2].doubleValue horizontalAccuracy:v[3].doubleValue verticalAccuracy:v[4].doubleValue
        course:v[5].doubleValue courseAccuracy:v[6].doubleValue speed:v[7].doubleValue speedAccuracy:v[8].doubleValue
        timestamp:[NSDate dateWithTimeIntervalSince1970:v[9].doubleValue] sourceInfo:sourceFromFix(v)];
}

static void sourceEvent(NSDictionary *event) {
    int kind = [event[@"kind"] intValue];
    if (kind == 1) {
        runtime_permissions_update(event);
        for (LocationPeer *peer in clients) authorization(peer, event);
        updateDemand(event);
        return;
    }
    NSArray<NSNumber *> *v = event[@"fix"];
    if (kind == 2) {
        CLLocation *fix = locationFromFix(v);
        if (!fix || fix.timestamp.timeIntervalSinceNow < -120) return;
        CLClientLocationRecord record = fix.clientLocation;
        // The public initializer leaves the raw position empty. No map correction is applied here.
        record.rawCoordinate = fix.coordinate;
        NSData *data = [NSData dataWithBytes:&record length:sizeof record];
        runtime_location_sync_update(data, fix.timestamp);
        NSDictionary *info = @{@"LocationCount": @1, @"Locations": data};
        for (LocationPeer *peer in clients) {
            if (!peer.location) continue;
            if (peer.previous && peer.distance > 0 && [fix distanceFromLocation:peer.previous] < peer.distance) continue;
            peer.previous = fix;
            sendEvent(peer, "kCLConnectionMessageLocation", info);
        }
    } else if (kind == 4) {
        NSArray<NSNumber *> *sample = event[@"magnetometer"];
        NSNumber *time = event[@"magnetometerTime"];
        BOOL available = sample.count == 6 && time && fabs(time.doubleValue - v[6].doubleValue) <= 0.25;
        calibration = available ? @{@"sample": sample, @"timestamp": time, @"headingTimestamp": v[6]} : nil;
        for (LocationPeer *peer in clients) {
            if (!peer.heading) continue;
            double magnetic = fmod(v[0].doubleValue + peer.angle + 360, 360);
            if (peer.lastHeading && peer.headingFilter > 0 &&
                fabs(remainder(magnetic - peer.lastHeading.doubleValue, 360)) < peer.headingFilter) continue;
            peer.lastHeading = @(magnetic);
            CLClientHeadingRecord heading = {
                .x = v[3].doubleValue, .y = v[4].doubleValue, .z = v[5].doubleValue,
                .magnetic = magnetic, .accuracy = v[2].doubleValue,
                .north = v[1].doubleValue < 0 ? -1 : fmod(v[1].doubleValue + peer.angle + 360, 360),
                .timestamp = v[6].doubleValue - NSTimeIntervalSince1970
            };
            if (available) {
                // Android reports the uncorrected vector and hard-iron bias in microteslas.
                heading.x = sample[0].doubleValue - sample[3].doubleValue;
                heading.y = sample[1].doubleValue - sample[4].doubleValue;
                heading.z = sample[2].doubleValue - sample[5].doubleValue;
            }
            sendEvent(peer, "kCLConnectionMessageHeading",
                      @{@"kCLConnectionMessageHeadingDataKey": [NSData dataWithBytes:&heading length:sizeof heading]});
        }
    }
}

static void *openClient(xpc_connection_t connection, void *context) {
    (void)context;
    LocationPeer *peer = [LocationPeer new];
    peer.connection = connection;
    dprintf(2, "LocationService open pid=%d provider=%d\n", runtime_peer_pid(connection), getpid());
    [clients addObject:peer];
    return (__bridge_retained void *)peer;
}

static void closeClient(void *context) {
    LocationPeer *peer = (__bridge_transfer LocationPeer *)context;
    dprintf(2, "LocationService close pid=%d registered=%d location=%d background=%d\n",
            peer.pid, peer.registered, peer.location, peer.background);
    [clients removeObject:peer];
    updateDemand(runtime_location_source_state());
}

static void receive(void *context, xpc_object_t message) {
    LocationPeer *peer = (__bridge LocationPeer *)context;
    const char *name = xpc_dictionary_get_string(message, "kCLConnectionMessageNameKey");
    if (!name) return;
    if (!strcmp(name, "kCLConnectionMessageCompassCalibrationData") ||
        !strcmp(name, "RuntimeConnectionMessageMagnetometerCalibration")) {
        xpc_object_t reply = xpc_dictionary_create_reply(message);
        if (reply) {
            BOOL native = !strcmp(name, "kCLConnectionMessageCompassCalibrationData");
            NSDictionary *info = native ? @{@"CMErrorMessage": @103} : @{};
            if (!native && calibration && fabs(NSDate.date.timeIntervalSince1970 - [calibration[@"timestamp"] doubleValue]) < 1) {
                NSData *sample = [NSPropertyListSerialization dataWithPropertyList:calibration
                    format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
                if (sample) info = @{@"RuntimeMagnetometerCalibration": sample};
            }
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:info requiringSecureCoding:YES error:NULL];
            xpc_dictionary_set_string(reply, "kCLConnectionMessageNameKey",
                native ? "kCLConnectionMessageError" : name);
            if (native) dprintf(2, "LocationService compass pid=%d request=%s reply=kCLConnectionMessageError CMErrorMessage=103\n",
                                runtime_peer_pid(peer.connection), name);
            xpc_dictionary_set_bool(reply, "kCLConnectionMessageIsReplyingKey", true);
            if (data) xpc_dictionary_set_data(reply, "kCLConnectionMessageInfoKey", data.bytes, data.length);
            xpc_connection_send_message(peer.connection, reply);
        }
        return;
    }
    if (!strcmp(name, "LocationManager/kCLConnectionMessageRegistration")) {
        peer.pid = runtime_peer_pid(peer.connection);
        peer.registered = YES;
        dprintf(2, "LocationService registered pid=%d\n", peer.pid);
        authorization(peer, runtime_location_source_state());
        return;
    }
    if (!peer.registered) {
        dprintf(2, "LocationService before registration pid=%d message=%s\n",
                runtime_peer_pid(peer.connection), name);
        return;
    }
    if (!strcmp(name, "kCLConnectionMessageRequestAuthorization")) {
        runtime_location_source_request_authorization();
        return;
    }
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(message, "kCLConnectionMessageInfoKey", &length);
    if (!bytes) return;
    NSData *data = [NSData dataWithBytes:bytes length:length];
    NSSet *classes = [NSSet setWithObjects:NSDictionary.class, NSString.class, NSNumber.class, NSUUID.class, nil];
    NSDictionary *info = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:data error:NULL];
    if (![info isKindOfClass:NSDictionary.class]) return;
    if (!strcmp(name, "kCLConnectionMessageLocation")) {
        peer.location = [info[@"kCLConnectionMessageSubscribeKey"] boolValue];
        peer.distance = [info[@"kCLConnectionMessageDistanceFilterKey"] doubleValue];
        peer.previous = nil;
    } else if (!strcmp(name, "kCLConnectionMessageHeading")) {
        peer.heading = [info[@"kCLConnectionMessageSubscribeKey"] boolValue];
        peer.headingFilter = [info[@"kCLConnectionMessageHeadingFilterKey"] doubleValue];
        peer.angle = [info[@"kCLConnectionMessageHeadingInterfaceAngleKey"] doubleValue];
        peer.lastHeading = nil;
    } else if (!strcmp(name, "kCLConnectionMessageAllowsBackgroundLocationUpdates")) {
        peer.background = [info[@"kCLConnectionMessageAllowsBackgroundLocationUpdatesKey"] boolValue];
    } else return;
    dprintf(2, "LocationService demand pid=%d location=%d background=%d heading=%d\n",
            peer.pid, peer.location, peer.background, peer.heading);
    updateDemand(runtime_location_source_state());
}

int runtime_location_start(void) {
    if (registration) return 0;
    clients = [NSMutableSet set];
    assertions = [NSMutableDictionary dictionary];
    RuntimeXpcCallbacks callbacks = {.open = openClient, .message = receive, .close = closeClient};
    int error = 0;
    registration = runtime_xpc_listener_start("com.apple.locationd.registration", "dev.iosruntime.location",
                                              &callbacks, NULL, &error);
    if (registration)
        error = runtime_location_source_start(runtime_xpc_listener_queue(registration), ^(NSDictionary *event) {
            sourceEvent(event);
        });
    if (!error) error = runtime_location_sync_start();
    if (error) runtime_location_stop();
    else {
        uint32_t status = notify_post("com.apple.locationd.started");
        dprintf(2, "LocationService startup notification status=%u provider=%d\n", status, getpid());
    }
    return error;
}

void runtime_location_stop(void) {
    runtime_location_sync_stop();
    runtime_location_source_stop();
    runtime_xpc_listener_stop(registration);
    runtime_permissions_update(nil);
    registration = NULL;
    calibration = nil;
    clients = nil;
    for (NSNumber *pid in assertions.allKeys) releaseLocation(pid);
    assertions = nil;
}
