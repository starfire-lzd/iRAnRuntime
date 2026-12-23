// SPDX-License-Identifier: GPL-3.0-or-later
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>
#include <math.h>

BOOL CLLocationCoordinate2DIsValid(CLLocationCoordinate2D coordinate) {
  return coordinate.latitude >= -90 && coordinate.latitude <= 90 &&
         coordinate.longitude >= -180 && coordinate.longitude <= 180;
}

// The guest owns the managers. Android reports permission changes and fixes
// on its UI thread; the host delivers them on the guest main run loop.
int (*iosruntime_location_request)(int);
bool (*iosruntime_cached_location)(double *);
enum { Authorization, Services, Precise, Request, Start, Stop, HasCompass, CompassOn, CompassOff,
       MotionOn, MotionOff, AltimeterOn, AltimeterOff };
static NSHashTable *watchers, *subscribers, *compasses;
static char headingBodyKey, headingOrientationKey, lastHeadingKey;
static char lastLocationKey, onceKey, reportedStatusKey, sourceKey;
static char activityKey, pausesKey, allowsBackgroundKey, showsIndicatorKey, headingFilterKey;
static char desiredAccuracyKey, distanceFilterKey, externalGNSSKey;

static NSHashTable *table(NSHashTable **slot) {
  if (!*slot)
    *slot = [[NSHashTable weakObjectsHashTable] retain];
  return *slot;
}

#ifndef IOSRUNTIME_NATIVE_CORELOCATION
@implementation CLLocationSourceInformation {
  BOOL _software,_accessory;
}
- (instancetype)initWithSoftwareSimulationState:(BOOL)software andExternalAccessoryState:(BOOL)accessory {
  if ((self=[super init])) {
    _software=software;
    _accessory=accessory;
  }
  return self;
}
- (BOOL)isSimulatedBySoftware { return _software; }
- (BOOL)isProducedByAccessory { return _accessory; }
- (id)copyWithZone:(NSZone *)zone { return [self retain]; }
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
  [coder encodeBool:_software forKey:@"kCLLocationCodingKeyFromSoftwareSimulator"];
  [coder encodeBool:_accessory forKey:@"kCLLocationCodingKeyFromExternalAccessory"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
  return [self initWithSoftwareSimulationState:[coder decodeBoolForKey:@"kCLLocationCodingKeyFromSoftwareSimulator"]
                   andExternalAccessoryState:[coder decodeBoolForKey:@"kCLLocationCodingKeyFromExternalAccessory"]];
}
@end

#endif

typedef struct {
  double magnetic, north, accuracy, x, y, z, time;
} Heading;
#ifdef IOSRUNTIME_NATIVE_CORELOCATION
@interface IOSRuntimeHeading : CLHeading { NSData *_runtimeHeading; }
- (instancetype)initWithHeading:(Heading)value;
@end
@implementation IOSRuntimeHeading
#define _internal _runtimeHeading
#else
@implementation CLHeading
#endif
- (instancetype)initWithHeading:(Heading)value {
  if ((self=[super init])) _internal=[[NSData alloc] initWithBytes:&value length:sizeof value];
  return self;
}
- (void)dealloc { [_internal release]; [super dealloc]; }
- (id)copyWithZone:(NSZone *)zone { return [self retain]; }
- (CLLocationDirection)magneticHeading { return ((const Heading *)[_internal bytes])->magnetic; }
- (CLLocationDirection)trueHeading { return ((const Heading *)[_internal bytes])->north; }
- (CLLocationDirection)headingAccuracy { return ((const Heading *)[_internal bytes])->accuracy; }
- (CLHeadingComponentValue)x { return ((const Heading *)[_internal bytes])->x; }
- (CLHeadingComponentValue)y { return ((const Heading *)[_internal bytes])->y; }
- (CLHeadingComponentValue)z { return ((const Heading *)[_internal bytes])->z; }
- (NSDate *)timestamp {
  return [NSDate dateWithTimeIntervalSince1970:((const Heading *)[_internal bytes])->time];
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder { [coder encodeObject:_internal forKey:@"heading"]; }
- (instancetype)initWithCoder:(NSCoder *)coder {
  NSData *data=[coder decodeObjectOfClass:NSData.class forKey:@"heading"];
  if (data.length!=sizeof(Heading)) { [self release]; return nil; }
  return [self initWithHeading:*(const Heading *)data.bytes];
}
@end

#ifdef IOSRUNTIME_NATIVE_CORELOCATION
#undef _internal
#else
@implementation CLLocation (IOSRuntimeDistance)
// Key names and time base from a local NSKeyedArchiver round trip on macOS.
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
  [coder encodeDouble:self.coordinate.latitude forKey:@"kCLLocationCodingKeyCoordinateLatitude"];
  [coder encodeDouble:self.coordinate.longitude forKey:@"kCLLocationCodingKeyCoordinateLongitude"];
  [coder encodeDouble:self.altitude forKey:@"kCLLocationCodingKeyAltitude"];
  [coder encodeDouble:self.horizontalAccuracy forKey:@"kCLLocationCodingKeyHorizontalAccuracy"];
  [coder encodeDouble:self.verticalAccuracy forKey:@"kCLLocationCodingKeyVerticalAccuracy"];
  [coder encodeDouble:self.course forKey:@"kCLLocationCodingKeyCourse"];
  [coder encodeDouble:self.courseAccuracy forKey:@"kCLLocationCodingKeyCourseAccuracy"];
  [coder encodeDouble:self.speed forKey:@"kCLLocationCodingKeySpeed"];
  [coder encodeDouble:self.speedAccuracy forKey:@"kCLLocationCodingKeySpeedAccuracy"];
  [coder encodeDouble:self.timestamp.timeIntervalSinceReferenceDate forKey:@"kCLLocationCodingKeyTimestamp"];
  [coder encodeInt:INT_MAX forKey:@"kCLLocationCodingKeyFloor"];
  [coder encodeObject:self.sourceInformation forKey:@"kCLLocationCodingKeySimulationParams"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
  CLLocationCoordinate2D p = {[coder decodeDoubleForKey:@"kCLLocationCodingKeyCoordinateLatitude"],
                              [coder decodeDoubleForKey:@"kCLLocationCodingKeyCoordinateLongitude"]};
  NSTimeInterval time = [coder decodeDoubleForKey:@"kCLLocationCodingKeyTimestamp"];
  CLLocationSourceInformation *source = [coder decodeObjectOfClass:CLLocationSourceInformation.class
                                                             forKey:@"kCLLocationCodingKeySimulationParams"];
  return [self initWithCoordinate:p altitude:[coder decodeDoubleForKey:@"kCLLocationCodingKeyAltitude"]
      horizontalAccuracy:[coder decodeDoubleForKey:@"kCLLocationCodingKeyHorizontalAccuracy"]
      verticalAccuracy:[coder decodeDoubleForKey:@"kCLLocationCodingKeyVerticalAccuracy"]
      course:[coder decodeDoubleForKey:@"kCLLocationCodingKeyCourse"]
      courseAccuracy:[coder decodeDoubleForKey:@"kCLLocationCodingKeyCourseAccuracy"]
      speed:[coder decodeDoubleForKey:@"kCLLocationCodingKeySpeed"]
      speedAccuracy:[coder decodeDoubleForKey:@"kCLLocationCodingKeySpeedAccuracy"]
      timestamp:[NSDate dateWithTimeIntervalSinceReferenceDate:time] sourceInfo:source];
}
- (instancetype)initWithCoordinate:(CLLocationCoordinate2D)coord altitude:(CLLocationDistance)altitude
    horizontalAccuracy:(CLLocationAccuracy)horizontal verticalAccuracy:(CLLocationAccuracy)vertical
    course:(CLLocationDirection)course courseAccuracy:(CLLocationDirectionAccuracy)courseAccuracy
    speed:(CLLocationSpeed)speed speedAccuracy:(CLLocationSpeedAccuracy)speedAccuracy
    timestamp:(NSDate *)time sourceInfo:(CLLocationSourceInformation *)info {
  self=[self initWithCoordinate:coord altitude:altitude horizontalAccuracy:horizontal
               verticalAccuracy:vertical course:course courseAccuracy:courseAccuracy
               speed:speed speedAccuracy:speedAccuracy timestamp:time];
  if (self && info) objc_setAssociatedObject(self,&sourceKey,info,OBJC_ASSOCIATION_COPY);
  return self;
}
- (CLLocationSourceInformation *)sourceInformation { return objc_getAssociatedObject(self,&sourceKey); }
- (CLFloor *)floor { return nil; }
- (id)copyWithZone:(NSZone *)zone {
  return [[[self class] allocWithZone:zone]
      initWithCoordinate:self.coordinate altitude:self.altitude horizontalAccuracy:self.horizontalAccuracy
      verticalAccuracy:self.verticalAccuracy course:self.course courseAccuracy:self.courseAccuracy
      speed:self.speed speedAccuracy:self.speedAccuracy timestamp:self.timestamp sourceInfo:self.sourceInformation];
}
- (CLLocationDistance)distanceFromLocation:(CLLocation *)other {
  CLLocationCoordinate2D a = self.coordinate, b = other.coordinate;
  double r = M_PI / 180.0;
  double y = sin((a.latitude - b.latitude) * r / 2);
  double x = sin((a.longitude - b.longitude) * r / 2);
  double h = y * y + cos(a.latitude * r) * cos(b.latitude * r) * x * x;
  return 2.0 * 6371008.8 * asin(sqrt(fmin(1.0, h)));
}
@end

#endif

static void notifyAuthorization(CLLocationManager *manager) {
  id<CLLocationManagerDelegate> delegate = manager.delegate;
  if (!delegate)
    return;
  CLAuthorizationStatus status = manager.authorizationStatus;
  NSNumber *previous = objc_getAssociatedObject(manager, &reportedStatusKey);
  if (previous && previous.intValue == status)
    return;
  objc_setAssociatedObject(manager, &reportedStatusKey, @(status), OBJC_ASSOCIATION_RETAIN);
  if ([delegate respondsToSelector:@selector(locationManagerDidChangeAuthorization:)])
    [delegate locationManagerDidChangeAuthorization:manager];
  else if ([delegate respondsToSelector:@selector(locationManager:didChangeAuthorizationStatus:)])
    [delegate locationManager:manager didChangeAuthorizationStatus:status];
}

@interface CLLocation (IOSRuntimeExternalGNSS)
@property(nonatomic, readonly) NSDictionary *iosruntime_externalGNSS;
@property(nonatomic, readonly) NSDictionary *externalGNSSInfo;
@property(nonatomic, readonly) NSArray *gnssSatellites;
@property(nonatomic, readonly) NSArray *gnssMeasurements;
@property(nonatomic, readonly) NSDictionary *gnssClock;
@property(nonatomic, readonly) NSArray *satellitesInfo;
@property(nonatomic, readonly) NSInteger satelliteNum;
@property(nonatomic, readonly) NSInteger satelliteCount;
@property(nonatomic, readonly) BOOL isExternalAccessory;
@end
@implementation CLLocation (IOSRuntimeExternalGNSS)
- (NSDictionary *)iosruntime_externalGNSS {
  id value=objc_getAssociatedObject(self,&externalGNSSKey);
  return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
- (NSDictionary *)externalGNSSInfo { return [self iosruntime_externalGNSS]; }
- (NSArray *)gnssSatellites {
  id value=[self iosruntime_externalGNSS][@"gnssSatellites"];
  return [value isKindOfClass:NSArray.class] ? value : nil;
}
- (NSArray *)gnssMeasurements {
  id value=[self iosruntime_externalGNSS][@"gnssMeasurements"];
  return [value isKindOfClass:NSArray.class] ? value : nil;
}
- (NSDictionary *)gnssClock {
  id value=[self iosruntime_externalGNSS][@"gnssClock"];
  return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
- (NSArray *)satellitesInfo { return self.gnssSatellites; }
- (NSInteger)satelliteNum {
  id used=[self iosruntime_externalGNSS][@"gnssUsed"];
  if ([used respondsToSelector:@selector(integerValue)]) return [used integerValue];
  return (NSInteger)self.gnssSatellites.count;
}
- (NSInteger)satelliteCount { return (NSInteger)self.gnssSatellites.count; }
- (BOOL)isExternalAccessory { return self.sourceInformation.isProducedByAccessory; }
@end

static CLLocation *makeLocation(const double *fix, NSDictionary *meta) {
  CLLocationSourceInformation *source=[[[CLLocationSourceInformation alloc]
      initWithSoftwareSimulationState:fix[10]!=0 andExternalAccessoryState:fix[11]!=0] autorelease];
  CLLocation *location=[[[CLLocation alloc]
      initWithCoordinate:CLLocationCoordinate2DMake(fix[0], fix[1])
      altitude:fix[2] horizontalAccuracy:fix[3] verticalAccuracy:fix[4]
      course:fix[5] courseAccuracy:fix[6] speed:fix[7] speedAccuracy:fix[8]
      timestamp:[NSDate dateWithTimeIntervalSince1970:fix[9]] sourceInfo:source] autorelease];
  if (location && meta)
    objc_setAssociatedObject(location, &externalGNSSKey, meta, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  return location;
}

@implementation CLLocationManager (IOSRuntimeLocation)
+ (void)load {
  method_exchangeImplementations(class_getInstanceMethod(self, @selector(setDelegate:)),
                                 class_getInstanceMethod(self, @selector(ios_setLocationDelegate:)));
}
- (void)ios_setLocationDelegate:(id<CLLocationManagerDelegate>)delegate {
  BOOL changed = self.delegate != delegate;
  [self ios_setLocationDelegate:delegate];
  if (!changed)
    return;
  objc_setAssociatedObject(self, &reportedStatusKey, nil, OBJC_ASSOCIATION_ASSIGN);
  @synchronized ([CLLocationManager class]) {
    if (delegate)
      [table(&watchers) addObject:self];
    else
      [watchers removeObject:self];
  }
  if (delegate) {
    CFRunLoopRef loop = CFRunLoopGetCurrent();
    CFRunLoopPerformBlock(loop, kCFRunLoopDefaultMode, ^{ notifyAuthorization(self); });
    CFRunLoopWakeUp(loop);
  }
}
- (CLActivityType)activityType {
  NSNumber *value = objc_getAssociatedObject(self, &activityKey);
  return value ? value.integerValue : CLActivityTypeOther;
}
- (CLLocationAccuracy)desiredAccuracy {
  NSNumber *value = objc_getAssociatedObject(self, &desiredAccuracyKey);
  return value ? value.doubleValue : kCLLocationAccuracyBest;
}
- (void)setDesiredAccuracy:(CLLocationAccuracy)value {
  objc_setAssociatedObject(self, &desiredAccuracyKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
- (CLLocationDistance)distanceFilter {
  NSNumber *value = objc_getAssociatedObject(self, &distanceFilterKey);
  return value ? value.doubleValue : kCLDistanceFilterNone;
}
- (void)setDistanceFilter:(CLLocationDistance)value {
  objc_setAssociatedObject(self, &distanceFilterKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
- (void)setActivityType:(CLActivityType)value {
  objc_setAssociatedObject(self, &activityKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
- (BOOL)pausesLocationUpdatesAutomatically {
  NSNumber *value = objc_getAssociatedObject(self, &pausesKey);
  return value ? value.boolValue : YES;
}
- (void)setPausesLocationUpdatesAutomatically:(BOOL)value {
  objc_setAssociatedObject(self, &pausesKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
// These are the manager's requested options. Delivery remains bounded by
// the host's current foreground grant and activity lifecycle.
- (BOOL)allowsBackgroundLocationUpdates {
  return [objc_getAssociatedObject(self, &allowsBackgroundKey) boolValue];
}
- (void)setAllowsBackgroundLocationUpdates:(BOOL)value {
  objc_setAssociatedObject(self, &allowsBackgroundKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
- (BOOL)showsBackgroundLocationIndicator {
  return [objc_getAssociatedObject(self, &showsIndicatorKey) boolValue];
}
- (void)setShowsBackgroundLocationIndicator:(BOOL)value {
  objc_setAssociatedObject(self, &showsIndicatorKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
- (CLLocationDegrees)headingFilter {
  NSNumber *value = objc_getAssociatedObject(self, &headingFilterKey);
  return value ? value.doubleValue : 1;
}
- (void)setHeadingFilter:(CLLocationDegrees)value {
  objc_setAssociatedObject(self, &headingFilterKey, @(value), OBJC_ASSOCIATION_RETAIN);
}
+ (BOOL)headingAvailable { return iosruntime_location_request(HasCompass)!=0; }
- (BOOL)headingAvailable { return [CLLocationManager headingAvailable]; }
- (id<CLBodyIdentifiable>)headingBody { return objc_getAssociatedObject(self,&headingBodyKey); }
- (void)setHeadingBody:(id<CLBodyIdentifiable>)body {
  objc_setAssociatedObject(self,&headingBodyKey,body,OBJC_ASSOCIATION_RETAIN);
}
- (CLDeviceOrientation)headingOrientation {
  NSNumber *orientation=objc_getAssociatedObject(self,&headingOrientationKey);
  return orientation ? orientation.integerValue : CLDeviceOrientationPortrait;
}
- (void)setHeadingOrientation:(CLDeviceOrientation)orientation {
  if (orientation>=CLDeviceOrientationPortrait && orientation<=CLDeviceOrientationLandscapeRight)
    objc_setAssociatedObject(self,&headingOrientationKey,@(orientation),OBJC_ASSOCIATION_RETAIN);
}
- (CLHeading *)heading { return objc_getAssociatedObject(self,&lastHeadingKey); }
- (void)startUpdatingHeading {
  if (![CLLocationManager headingAvailable]) return;
  @synchronized([CLLocationManager class]) {
    [table(&compasses) addObject:self];
    if (compasses.count==1) iosruntime_location_request(CompassOn);
  }
}
- (void)stopUpdatingHeading {
  @synchronized([CLLocationManager class]) {
    [compasses removeObject:self];
    if (!compasses.count) iosruntime_location_request(CompassOff);
  }
}
+ (BOOL)locationServicesEnabled { return iosruntime_location_request(Services) != 0; }
+ (CLAuthorizationStatus)authorizationStatus { return iosruntime_location_request(Authorization); }
- (CLAuthorizationStatus)authorizationStatus { return [CLLocationManager authorizationStatus]; }
- (CLAccuracyAuthorization)accuracyAuthorization {
  return iosruntime_location_request(Precise) ? CLAccuracyAuthorizationFullAccuracy :
                                               CLAccuracyAuthorizationReducedAccuracy;
}
- (void)requestWhenInUseAuthorization {
  @synchronized([CLLocationManager class]) {
    [table(&watchers) addObject:self];
  }
  iosruntime_location_request(Request);
}
- (void)requestAlwaysAuthorization {
  // Only foreground delivery is available. Report the actual authorization.
  [self requestWhenInUseAuthorization];
}
- (CLLocation *)location {
  CLLocation *last = objc_getAssociatedObject(self, &lastLocationKey);
  if (last)
    return last;
  double fix[13];
  return iosruntime_cached_location(fix) ? makeLocation(fix, nil) : nil;
}
- (void)startUpdatingLocation {
  @synchronized([CLLocationManager class]) {
    [table(&watchers) addObject:self];
    [table(&subscribers) addObject:self];
  }
  if (self.authorizationStatus == kCLAuthorizationStatusNotDetermined)
    [self requestWhenInUseAuthorization];
  iosruntime_location_request(Start);
}
- (void)stopUpdatingLocation {
  @synchronized([CLLocationManager class]) {
    [subscribers removeObject:self];
    if (!subscribers.count)
      iosruntime_location_request(Stop);
  }
  objc_setAssociatedObject(self, &onceKey, nil, OBJC_ASSOCIATION_ASSIGN);
}
- (void)requestLocation {
  objc_setAssociatedObject(self, &onceKey, @YES, OBJC_ASSOCIATION_RETAIN);
  [self startUpdatingLocation];
}
@end

static void deliverHeading(CLLocationManager *manager, const double *fix) {
  CLDeviceOrientation orientation=manager.headingOrientation;
  id body=objc_getAssociatedObject(manager,&headingBodyKey);
  if ([body respondsToSelector:@selector(interfaceOrientation)]) {
    NSInteger (*getOrientation)(id,SEL)=(void *)[body methodForSelector:@selector(interfaceOrientation)];
    orientation=getOrientation(body,@selector(interfaceOrientation));
  }
  double offset=orientation==CLDeviceOrientationLandscapeLeft ? 90 :
                orientation==CLDeviceOrientationLandscapeRight ? 270 :
                orientation==CLDeviceOrientationPortraitUpsideDown ? 180 : 0;
  Heading h;
  memcpy(&h,fix,sizeof h);
  h.magnetic=fmod(h.magnetic+offset,360);
  if (h.north>=0) h.north=fmod(h.north+offset,360);
  CLHeading *old=manager.heading;
  if (old && manager.headingFilter>0 &&
      fabs(remainder(h.magnetic-old.magneticHeading,360))<manager.headingFilter) return;
  #ifdef IOSRUNTIME_NATIVE_CORELOCATION
  CLHeading *heading=[[[IOSRuntimeHeading alloc] initWithHeading:h] autorelease];
#else
  CLHeading *heading=[[[CLHeading alloc] initWithHeading:h] autorelease];
#endif
  objc_setAssociatedObject(manager,&lastHeadingKey,heading,OBJC_ASSOCIATION_RETAIN);
  id<CLLocationManagerDelegate> delegate=manager.delegate;
  if ([delegate respondsToSelector:@selector(locationManager:didUpdateHeading:)])
    [delegate locationManager:manager didUpdateHeading:heading];
}
void iosruntime_location_event_meta(int kind, const double *fix, NSDictionary *meta) {
  @autoreleasepool {
    NSArray *managers;
    @synchronized([CLLocationManager class]) {
      managers = [(kind == 1 ? watchers : kind == 4 ? compasses : subscribers) allObjects];
    }
    CLLocation *location = kind == 2 ? makeLocation(fix, meta) : nil;
    for (CLLocationManager *manager in managers) {
      id<CLLocationManagerDelegate> delegate = manager.delegate;
      if (kind == 4) {
        deliverHeading(manager,fix);
        continue;
      }
      if (kind == 1) {
        notifyAuthorization(manager);
        continue;
      }
      if (kind == 2) {
        CLLocation *old = objc_getAssociatedObject(manager, &lastLocationKey);
        if (old && manager.distanceFilter > 0 &&
            [old distanceFromLocation:location] < manager.distanceFilter)
          continue;
        objc_setAssociatedObject(manager, &lastLocationKey, location, OBJC_ASSOCIATION_RETAIN);
        if ([delegate respondsToSelector:@selector(locationManager:didUpdateLocations:)])
          [delegate locationManager:manager didUpdateLocations:@[location]];
        else if ([delegate respondsToSelector:@selector(locationManager:didUpdateToLocation:fromLocation:)])
          [delegate locationManager:manager didUpdateToLocation:location fromLocation:old];
      } else if ([delegate respondsToSelector:@selector(locationManager:didFailWithError:)]) {
        NSInteger code = manager.authorizationStatus == kCLAuthorizationStatusDenied ?
                           kCLErrorDenied : kCLErrorLocationUnknown;
        [delegate locationManager:manager didFailWithError:
            [NSError errorWithDomain:kCLErrorDomain code:code userInfo:nil]];
      }
      if (objc_getAssociatedObject(manager, &onceKey))
        [manager stopUpdatingLocation];
    }
  }
}

void iosruntime_location_event(int kind, const double *fix) {
  iosruntime_location_event_meta(kind, fix, nil);
}
