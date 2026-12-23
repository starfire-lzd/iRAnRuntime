// SPDX-License-Identifier: GPL-3.0-or-later
// Local endpoints for CPNavigationSessionProviding and CPNavigationSessionManaging.
// Message signatures come from CarPlay's Objective-C protocol descriptions.
#import "vehicle-navigation.h"
#import <MapKit/MapKit.h>

@interface CPMapTemplate (VehicleRouteClient)
- (void)previewTripIdentifier:(NSUUID *)trip usingRouteIdentifier:(NSUUID *)route;
- (void)startTripIdentifier:(NSUUID *)trip usingRouteIdentifier:(NSUUID *)route;
- (void)clientTripCanceledByExternalNavigation;
@end
@interface CPTrip (VehicleRouteClient)
@property(nonatomic,readonly) NSUUID *identifier;
@end
@protocol IOSVehicleDestination
@property(nonatomic,readonly) NSArray<NSString *> *destinationNameVariants;
@end
@interface CPRouteChoice (VehicleRouteClient)
@property(nonatomic,readonly) NSUUID *identifier;
@end
@interface CPManeuver (VehicleRouteClient)
@property(nonatomic,readonly) NSUUID *identifier;
@end
@protocol IOSVehicleRouteInfo
@property(nonatomic,readonly) NSArray<CPManeuver *> *maneuvers;
@property(nonatomic,readonly) NSArray *laneGuidances;
@end

@class IOSVehicleGuidance;
@interface IOSVehicleNavigation ()
@property(nonatomic,copy) NSArray<CPTrip *> *trips;
@property(nonatomic,retain) CPTripPreviewTextConfiguration *text;
@property(nonatomic,retain) NSMutableDictionary<NSUUID *,CPTravelEstimates *> *estimates;
@property(nonatomic) NSUInteger tripIndex,routeIndex;
@property(nonatomic) BOOL routesOnly;
@property(nonatomic,retain) IOSVehicleGuidance *session;
- (void)endSession:(IOSVehicleGuidance *)session;
@end

// Each start has its own manager. Late updates from a finished trip cannot
// replace the maneuvers of the trip that is on screen now.
@interface IOSVehicleGuidance : NSObject
@property(nonatomic,weak) IOSVehicleNavigation *navigation;
@property(nonatomic,retain) CPTrip *trip;
@property(nonatomic) BOOL sendsNavigationMetadata,supportsRouteSharing;
@property(nonatomic,copy) NSArray<NSString *> *destinationNameVariants,*currentRoadNameVariants;
@property(nonatomic,copy) NSArray<CPManeuver *> *maneuvers,*upcoming;
@property(nonatomic,copy) NSArray *laneGuidances,*styles;
@property(nonatomic,retain) id currentLaneGuidance;
@property(nonatomic) NSInteger maneuverState;
@property(nonatomic,retain) CPTravelEstimates *tripEstimates;
@property(nonatomic,retain) NSMutableDictionary<NSUUID *,CPTravelEstimates *> *distances;
@property(nonatomic,copy) NSString *pauseText;
@property(nonatomic,retain) UIColor *turnColor;
@end

@implementation IOSVehicleGuidance
- (instancetype)init {
  if ((self=[super init])) _distances=[NSMutableDictionary new];
  return self;
}
- (void)dealloc {
  [_trip release]; [_destinationNameVariants release]; [_currentRoadNameVariants release];
  [_maneuvers release]; [_upcoming release]; [_styles release];
  [_laneGuidances release]; [_currentLaneGuidance release]; [_tripEstimates release];
  [_distances release]; [_pauseText release]; [_turnColor release];
  [super dealloc];
}
- (void)setCurrentLaneGuidance:(id)guidance {
  if (_currentLaneGuidance==guidance) return;
  [_currentLaneGuidance release];
  _currentLaneGuidance=[guidance retain];
  [self.navigation.presenter refresh];
}
- (void)updateLaneGuidance:(id)guidance {
  self.currentLaneGuidance=guidance;
}
- (void)updateLaneGuidances:(NSArray *)guidances {
  self.laneGuidances=guidances;
  self.currentLaneGuidance=guidances.lastObject;
}
- (void)pauseTripForReason:(NSUInteger)reason description:(NSString *)text turnCardColor:(UIColor *)color {
  NSArray *titles=@[@"", @"已到达", @"正在加载路线", @"正在定位", @"正在重新规划", @"请前往路线"];
  self.pauseText=text.length ? text : (reason<titles.count ? titles[reason] : nil);
  self.turnColor=color;
  [self.navigation.presenter refresh];
}
- (void)pauseTripForReason:(NSUInteger)reason description:(NSString *)text {
  [self pauseTripForReason:reason description:text turnCardColor:nil];
}
- (void)startRerouting {
  // The client sends the pause description and color before this message.
  self.upcoming=nil;
  self.tripEstimates=nil;
  [self.distances removeAllObjects];
  [self.navigation.presenter refresh];
}
- (void)updateTripForReroute:(CPTrip *)trip {
  self.trip=trip;
  self.destinationNameVariants=[(id<IOSVehicleDestination>)trip destinationNameVariants];
  self.tripEstimates=nil;
  [self.distances removeAllObjects];
  [self.navigation.presenter refresh];
}
- (void)showManeuvers:(NSArray<CPManeuver *> *)next usingDisplayStyles:(NSArray *)styles {
  self.pauseText=nil;
  self.turnColor=nil;
  self.upcoming=next;
  self.styles=styles;
  [self.navigation.presenter refresh];
}
- (void)addManeuvers:(NSArray *)items {
  self.maneuvers=[(self.maneuvers ?: @[]) arrayByAddingObjectsFromArray:items];
}
- (void)addLaneGuidances:(NSArray *)items {
  if (!items.count) return;
  self.laneGuidances=[(self.laneGuidances ?: @[]) arrayByAddingObjectsFromArray:items];
  self.currentLaneGuidance=items.lastObject;
}
- (void)clearCurrentLaneGuidance {
  self.laneGuidances=nil;
  self.currentLaneGuidance=nil;
}
- (void)startNavigationWithRouteInfo:(id<IOSVehicleRouteInfo>)info {
  self.maneuvers=info.maneuvers;
  self.laneGuidances=info.laneGuidances;
  self.currentLaneGuidance=info.laneGuidances.lastObject;
  [self showManeuvers:self.maneuvers usingDisplayStyles:nil];
}
- (void)routeChangedWithReason:(NSInteger)reason routeInfo:(id<IOSVehicleRouteInfo>)info {
  [self.distances removeAllObjects];
  [self startNavigationWithRouteInfo:info];
}
- (void)updateTripTravelEstimates:(CPTravelEstimates *)estimates {
  self.tripEstimates=estimates;
  [self.navigation.presenter refresh];
}
- (void)updateTravelEstimates:(CPTravelEstimates *)estimates forManeuver:(CPManeuver *)turn {
  self.distances[turn.identifier]=estimates;
  [self.navigation.presenter refresh];
}
- (void)finishTrip { [self.navigation endSession:self]; }
- (void)cancelTrip { [self.navigation endSession:self]; }
@end

@implementation IOSVehicleNavigation
- (instancetype)init {
  if ((self=[super init])) _estimates=[NSMutableDictionary new];
  return self;
}
- (void)dealloc {
  [_trips release]; [_text release]; [_estimates release]; [_session release];
  [super dealloc];
}
- (CPTrip *)selectedTrip {
  return self.tripIndex<self.trips.count ? self.trips[self.tripIndex] : nil;
}
- (CPRouteChoice *)selectedRoute {
  NSArray *routes=self.selectedTrip.routeChoices;
  return self.routeIndex<routes.count ? routes[self.routeIndex] : nil;
}
- (void)setHostTripPreviews:(NSArray<CPTrip *> *)trips textConfiguration:(CPTripPreviewTextConfiguration *)text
    previewOnlyRouteChoices:(BOOL)routes selectedIndex:(NSUInteger)index {
  self.trips=trips;
  self.text=text;
  self.routesOnly=routes;
  self.tripIndex=index<trips.count ? index : 0;
  self.routeIndex=0;
  if (!trips.count) [self.estimates removeAllObjects];
  [self.presenter refresh];
}
- (void)hostUpdateTravelEstimates:(CPTravelEstimates *)estimates forTripIdentifier:(NSUUID *)identifier {
  if ([self.session.trip.identifier isEqual:identifier])
    [self.session updateTripTravelEstimates:estimates];
  else {
    self.estimates[identifier]=estimates;
    [self.presenter refresh];
  }
}
- (void)hostStartNavigationSessionForTrip:(CPTrip *)trip sendsNavigationMetadata:(BOOL)send
                     supportsRouteSharing:(BOOL)share reply:(void (^)(id))reply {
  IOSVehicleGuidance *session=[[[IOSVehicleGuidance alloc] init] autorelease];
  session.navigation=self;
  session.trip=trip;
  session.sendsNavigationMetadata=send;
  session.supportsRouteSharing=share;
  session.destinationNameVariants=[(id<IOSVehicleDestination>)trip destinationNameVariants];
  session.tripEstimates=self.estimates[trip.identifier];
  self.session=session;
  [self setHostTripPreviews:nil textConfiguration:nil previewOnlyRouteChoices:NO selectedIndex:0];
  reply(session);
}
- (void)endSession:(IOSVehicleGuidance *)session {
  if (session!=self.session) return;
  self.session=nil;
  [self.presenter refresh];
}
- (void)preview {
  [self.map previewTripIdentifier:self.selectedTrip.identifier usingRouteIdentifier:self.selectedRoute.identifier];
  [self.presenter refresh];
}
- (void)nextTrip {
  if (!self.trips.count) return;
  self.tripIndex=(self.tripIndex+1)%self.trips.count;
  self.routeIndex=0;
  [self preview];
}
- (void)nextRoute {
  NSUInteger count=self.selectedTrip.routeChoices.count;
  if (!count) return;
  self.routeIndex=(self.routeIndex+1)%count;
  [self preview];
}
- (void)start {
  if (self.selectedRoute)
    [self.map startTripIdentifier:self.selectedTrip.identifier usingRouteIdentifier:self.selectedRoute.identifier];
}
- (void)stop {
  if (!self.session) return;
  [self.map clientTripCanceledByExternalNavigation];
  [self.session cancelTrip];
}
- (NSString *)summary:(CPTravelEstimates *)estimates {
  if (!estimates) return nil;
  NSMeasurement *distance=estimates.distanceRemaining;
  if ([distance.unit isEqual:NSUnitLength.meters] && distance.doubleValue>=1000)
    distance=[distance measurementByConvertingToUnit:NSUnitLength.kilometers];
  NSInteger minutes=ceil(estimates.timeRemaining/60);
  return [NSString stringWithFormat:@"%@ %@  ·  %ld 分钟", @(round(distance.doubleValue*10)/10),
          distance.unit.symbol,(long)minutes];
}
- (void)button:(NSString *)text action:(SEL)action frame:(CGRect)frame inView:(UIView *)card {
  UIButton *button=[[UIButton alloc] initWithFrame:frame];
  button.backgroundColor=action==@selector(start) ? [UIColor colorWithRed:.09 green:.39 blue:.84 alpha:1] :
                                               [UIColor colorWithWhite:.27 alpha:1];
  button.titleLabel.font=[UIFont boldSystemFontOfSize:15];
  button.layer.cornerRadius=9;
  button.layer.masksToBounds=YES;
  [button setTitle:text forState:UIControlStateNormal];
  [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
  [card addSubview:button];
  [button release];
}
- (NSArray *)laneObjectsForGuidance:(id)guidance {
  if (!guidance) return nil;
  id lanes=nil;
  @try { lanes=[guidance valueForKey:@"lanes"]; } @catch (__unused NSException *e) {}
  return [lanes isKindOfClass:NSArray.class] ? lanes : nil;
}
- (NSString *)laneArrowForAngles:(id)anglesValue {
  NSArray *angles=[anglesValue isKindOfClass:NSArray.class] ? anglesValue : nil;
  if (!angles.count) return @"↑";
  NSNumber *first=angles.firstObject;
  if (![first isKindOfClass:NSNumber.class]) return @"↑";
  double angle=first.doubleValue;
  while (angle>180) angle-=360;
  while (angle<-180) angle+=360;
  BOOL left=angle<0;
  double magnitude=fabs(angle);
  if (magnitude<25) return @"↑";
  if (magnitude<65) return left ? @"↖" : @"↗";
  if (magnitude<115) return left ? @"←" : @"→";
  return left ? @"↙" : @"↘";
}
- (UIView *)laneRowForGuidance:(id)guidance frame:(CGRect)rect {
  NSArray *lanes=[self laneObjectsForGuidance:guidance];
  if (!lanes.count) return nil;
  UIView *row=[[UIView alloc] initWithFrame:rect];
  row.backgroundColor=UIColor.clearColor;
  NSUInteger count=lanes.count;
  CGFloat gap=4;
  CGFloat width=(rect.size.width-gap*(count-1))/count;
  for (NSUInteger i=0;i<count;i++) {
    id lane=lanes[i];
    NSInteger status=1;
    id angles=nil;
    @try { status=[[lane valueForKey:@"status"] integerValue]; } @catch (__unused NSException *e) {}
    @try { angles=[lane valueForKey:@"angles"]; } @catch (__unused NSException *e) {}
    UIColor *laneColor=status==2 ? [UIColor colorWithRed:.20 green:.78 blue:.35 alpha:1] :
                       status==1 ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:.38];
    UILabel *arrow=[[UILabel alloc] initWithFrame:CGRectMake(i*(width+gap),0,width,rect.size.height)];
    arrow.text=[self laneArrowForAngles:angles];
    arrow.textAlignment=NSTextAlignmentCenter;
    arrow.font=[UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    arrow.textColor=laneColor;
    arrow.backgroundColor=UIColor.clearColor;
    [row addSubview:arrow];
    [arrow release];
  }
  row.accessibilityIdentifier=@"IOSVehicleLaneGuidance";
  return [row autorelease];
}

- (void)drawInView:(UIView *)view guidanceColor:(UIColor *)color {
  IOSVehicleGuidance *session=self.session;
  CPTrip *trip=session.trip ?: self.selectedTrip;
  if (!trip) return;
  CGFloat width=MIN(310,view.bounds.size.width-90);
  id laneGuidance=session ? session.currentLaneGuidance ?: session.laneGuidances.lastObject : nil;
  NSArray *lanes=[self laneObjectsForGuidance:laneGuidance];
  CGFloat laneHeight=lanes.count ? 34 : 0;
  CGFloat cardHeight=156+laneHeight;
  CGFloat buttonY=104+laneHeight;
  UIView *card=[[UIView alloc] initWithFrame:CGRectMake(12,64,width,cardHeight)];
  card.layer.cornerRadius=16;
  card.backgroundColor=session.turnColor ?: (session ? color : nil) ?: [UIColor colorWithWhite:.105 alpha:.97];
  NSString *destination=session.destinationNameVariants.firstObject ?:
                        [(id<IOSVehicleDestination>)trip destinationNameVariants].firstObject ?: trip.destination.name;
  NSString *title,*detail,*estimate;
  if (session) {
    CPManeuver *turn=session.upcoming.firstObject;
    CPTravelEstimates *remaining=turn ? session.distances[turn.identifier] ?: turn.initialTravelEstimates : nil;
    title=session.pauseText ?: turn.instructionVariants.firstObject ?: session.currentRoadNameVariants.firstObject ?: destination;
    detail=session.pauseText ? destination : [self summary:remaining] ?: session.currentRoadNameVariants.firstObject;
    estimate=[self summary:session.tripEstimates];
    [self button:@"结束导航" action:@selector(stop) frame:CGRectMake(12,buttonY,width-24,42) inView:card];
  } else {
    CPRouteChoice *choice=self.selectedRoute;
    title=destination ?: choice.summaryVariants.firstObject;
    detail=choice.selectionSummaryVariants.firstObject ?: choice.summaryVariants.firstObject;
    estimate=[self summary:self.estimates[trip.identifier] ?: [(id)choice travelEstimates]] ?:
               choice.additionalInformationVariants.firstObject;
    BOOL trips=!self.routesOnly && self.trips.count>1,routes=trip.routeChoices.count>1;
    CGFloat step=(width-18)/(1+trips+routes);
    CGFloat x=12;
    if (trips) {
      [self button:@"下一目的地" action:@selector(nextTrip) frame:CGRectMake(x,buttonY,step-6,42) inView:card];
      x+=step;
    }
    if (routes) {
      [self button:self.text.additionalRoutesButtonTitle ?: @"其他路线" action:@selector(nextRoute)
             frame:CGRectMake(x,buttonY,step-6,42) inView:card];
      x+=step;
    }
    [self button:self.text.startButtonTitle ?: @"开始" action:@selector(start)
           frame:CGRectMake(x,buttonY,step-6,42) inView:card];
  }
  [self.presenter label:title frame:CGRectMake(14,8,width-28,34) size:21 bold:YES inView:card];
  [self.presenter label:detail frame:CGRectMake(14,42,width-28,26) size:16 bold:NO inView:card];
  if (lanes.count) {
    UIView *laneRow=[self laneRowForGuidance:laneGuidance frame:CGRectMake(14,68,width-28,laneHeight-4)];
    if (laneRow) [card addSubview:laneRow];
  }
  [self.presenter label:estimate frame:CGRectMake(14,69+laneHeight,width-28,26) size:16 bold:YES inView:card];
  [view addSubview:card];
  [card release];
}
@end
