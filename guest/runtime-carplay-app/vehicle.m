// SPDX-License-Identifier: GPL-3.0-or-later
// UIKit and scene-host contracts used by the CarPlay framework. Private
// selector signatures follow the local arm64e cache's Objective-C metadata.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
extern void (*iosruntime_vehicle_log)(const char *step,const char *value);

@interface IOSVehicleScreen : UIScreen
@property(nonatomic) CGSize pixels;
@property(nonatomic) CGFloat pixelScale;
@property(nonatomic) NSInteger refreshRate;
@end
@implementation IOSVehicleScreen
- (instancetype)init {
  static IMP baseInit;
  if (!baseInit)
    baseInit=method_getImplementation(class_getInstanceMethod([NSObject class], @selector(init)));
  return ((id(*)(id,SEL))baseInit)(self,@selector(init));
}
- (UITraitCollection *)traitCollection {
  return [UIScreen.mainScreen.traitCollection traitCollectionByModifyingTraits:^(id<UIMutableTraits> traits) {
    traits.displayScale=self.scale;
    traits.userInterfaceIdiom=UIUserInterfaceIdiomCarPlay;
  }];
}
- (CGFloat)scale { return self.pixelScale; }
- (CGFloat)nativeScale { return self.pixelScale; }
- (CGRect)bounds {
  return CGRectMake(0,0,self.pixels.width/self.scale,self.pixels.height/self.scale);
}
- (CGRect)nativeBounds { return (CGRect){CGPointZero,self.pixels}; }
- (NSInteger)maximumFramesPerSecond { return self.refreshRate; }
@end

// CarPlayUIServices and QuartzCore display timing interfaces.
const NSInteger CRSUIFrameRateLimitUnrestricted = -1;
NSString *const kCADisplayTimingRefreshRate = @"refreshRate";
@interface CADisplay : NSObject
@property(nonatomic,weak) IOSVehicleScreen *screen;
@property(nonatomic,readonly) unsigned displayID;
@property(nonatomic,readonly) CGFloat preferredFrameRate;
@end
@implementation CADisplay
static NSMapTable *displays;
- (instancetype)init {
  if ((self=[super init])) {
    static unsigned nextDisplay;
    if (!displays) displays=[[NSMapTable strongToWeakObjectsMapTable] retain];
    _displayID=++nextDisplay;
    [displays setObject:self forKey:@(_displayID)];
  }
  return self;
}
+ (instancetype)cp_displayWithID:(unsigned)identity { return [displays objectForKey:@(identity)]; }
- (BOOL)overrideDisplayTimings:(NSDictionary *)timings {
  // CADisplay passes seconds per frame in this timing dictionary.
  double interval=[timings[kCADisplayTimingRefreshRate] doubleValue];
  double hz=interval>0?1.0/interval:0;
  _preferredFrameRate=hz>0?MIN(hz,self.screen.maximumFramesPerSecond):self.screen.maximumFramesPerSecond;
  return self.screen!=nil;
}
- (void)dealloc { [displays removeObjectForKey:@(_displayID)]; [super dealloc]; }
@end

@protocol IOSVehicleObserver
- (void)scene:(UIScene *)scene didUpdateMapStyle:(NSInteger)style;
- (void)scene:(UIScene *)scene didUpdateFrameRateLimit:(NSInteger)hz;
@end

@interface UIApplicationSceneSettings : NSObject
@property(nonatomic,retain) CADisplay *displayIdentity;
@property(nonatomic,weak) UIScene *scene;
@property(nonatomic) UIUserInterfaceStyle mapStyle;
@property(nonatomic) NSInteger frameRateLimit;
@property(nonatomic,retain) NSHashTable *styleObservers;
@property(nonatomic,retain) NSHashTable *rateObservers;
@property(nonatomic,retain) IOSVehicleScreen *screen;
@end
@implementation UIApplicationSceneSettings
- (CGRect)bounds { return self.screen.bounds; }
- (UIUserInterfaceStyle)userInterfaceStyle {
  return self.screen.traitCollection.userInterfaceStyle==UIUserInterfaceStyleDark ?
      UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
}
- (BOOL)isUISubclass { return YES; }
- (UIInterfaceOrientation)interfaceOrientation {
  CGSize size=self.bounds.size;
  return size.width>size.height?UIInterfaceOrientationLandscapeLeft:UIInterfaceOrientationPortrait;
}
- (instancetype)init {
  if ((self=[super init])) {
    self.styleObservers=[NSHashTable weakObjectsHashTable];
    self.rateObservers=[NSHashTable weakObjectsHashTable];
  }
  return self;
}
- (void)addMapStyleObserver:(id)observer { [self.styleObservers addObject:observer]; }
- (void)removeMapStyleObserver:(id)observer { [self.styleObservers removeObject:observer]; }
- (void)addFrameRateLimitObserver:(id)observer { [self.rateObservers addObject:observer]; }
- (void)removeFrameRateLimitObserver:(id)observer { [self.rateObservers removeObject:observer]; }
- (void)setMapStyle:(UIUserInterfaceStyle)style {
  if (_mapStyle==style) return;
  _mapStyle=style;
  for (id<IOSVehicleObserver> o in self.styleObservers)
    [o scene:self.scene didUpdateMapStyle:style];
}
- (void)setFrameRateLimit:(NSInteger)limit {
  if (_frameRateLimit==limit) return;
  _frameRateLimit=limit;
  for (id<IOSVehicleObserver> o in self.rateObservers)
    [o scene:self.scene didUpdateFrameRateLimit:limit];
}
- (void)dealloc {
  [_displayIdentity release];
  [_styleObservers release];
  [_rateObservers release];
  [_screen release];
  [super dealloc];
}
@end

@interface IOSVehicleHost : NSObject
@property(nonatomic,retain) UIApplicationSceneSettings *settings;
@property(nonatomic,copy) NSString *identifier;
@property(nonatomic,retain) NSMutableDictionary *actions;
@end
@implementation IOSVehicleHost
- (void)dealloc {
  [_settings release];
  [_identifier release];
  [_actions release];
  [super dealloc];
}
@end

@interface IOSVehicleSubstrate : NSObject
@property(nonatomic,retain) IOSVehicleHost *scene;
- (instancetype)initWithScene:(IOSVehicleHost *)scene;
@end
@implementation IOSVehicleSubstrate
- (instancetype)initWithScene:(IOSVehicleHost *)scene {
  if ((self=[super init])) self.scene=scene;
  return self;
}
- (void)dealloc { [_scene release]; [super dealloc]; }
@end

@interface _UIContextBinder : NSObject
@property(nonatomic,retain) IOSVehicleSubstrate *substrate;
@property(nonatomic,weak) id contextCreationPolicyHolder;
@property(nonatomic,retain) NSHashTable *windows;
@end
@implementation _UIContextBinder
- (instancetype)initWithSubstrate:(IOSVehicleSubstrate *)substrate {
  if ((self=[super init])) {
    self.substrate=substrate;
    self.windows=[NSHashTable weakObjectsHashTable];
  }
  return self;
}
- (void)enrollBindable:(UIWindow *)window { [self.windows addObject:window]; }
- (void)attachBindable:(UIWindow *)window { [self.windows addObject:window]; }
- (void)detachBindable:(UIWindow *)window { [self.windows removeObject:window]; }
- (void)dealloc { [_substrate release]; [_windows release]; [super dealloc]; }
@end

@interface UIApplicationSceneSettingsDiffInspector : NSObject
@property(nonatomic,copy) void (^styleObserver)(UIUserInterfaceStyle);
@end
@implementation UIApplicationSceneSettingsDiffInspector
- (void)observeUserInterfaceStyleWithBlock:(void (^)(UIUserInterfaceStyle))block {
  self.styleObserver=block;
}
- (void)dealloc { [_styleObserver release]; [super dealloc]; }
@end

@interface IOSVehicleConnectionOptions : UISceneConnectionOptions
@property(nonatomic,retain) IOSVehicleHost *host;
- (void)configureWithSession:(UISceneSession *)session pixels:(CGSize)size scale:(CGFloat)scale refresh:(NSInteger)hz;
@end
static char sceneHostKey;
@implementation IOSVehicleConnectionOptions
- (void)configureWithSession:(UISceneSession *)session pixels:(CGSize)size scale:(CGFloat)scale refresh:(NSInteger)hz {
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "screen alloc");
  IOSVehicleScreen *screen=[[IOSVehicleScreen alloc] init];
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "screen created");
  screen.pixels=size;
  screen.pixelScale=scale;
  screen.refreshRate=hz;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "host alloc");
  self.host=[[[IOSVehicleHost alloc] init] autorelease];
  self.host.settings=[[[UIApplicationSceneSettings alloc] init] autorelease];
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "settings created");
  self.host.settings.screen=screen;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "display alloc");
  self.host.settings.displayIdentity=[[[CADisplay alloc] init] autorelease];
  self.host.settings.displayIdentity.screen=screen;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "mapStyle");
  self.host.settings.mapStyle=UIScreen.mainScreen.traitCollection.userInterfaceStyle==UIUserInterfaceStyleDark
                              ?UIUserInterfaceStyleDark:UIUserInterfaceStyleLight;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "frameRate");
  self.host.settings.frameRateLimit=hz;
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "identifier");
  self.host.identifier=session.persistentIdentifier ?: NSUUID.UUID.UUIDString;
  self.host.actions=[NSMutableDictionary dictionary];
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "associate");
  objc_setAssociatedObject(session,&sceneHostKey,self.host,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (iosruntime_vehicle_log) iosruntime_vehicle_log("cfg step", "screen release");
  [screen release];
}
- (id)_specification { return self; }
- (Class)sceneSubstrateClass { return IOSVehicleSubstrate.class; }
- (id)_FBSScene { return self.host; }
- (void)dealloc { [_host release]; [super dealloc]; }
@end

@interface UIScene (IOSRuntimeHost)
- (IOSVehicleHost *)_FBSScene;
@end
@implementation UIScene (IOSRuntimeHost)
- (IOSVehicleHost *)_FBSScene { return objc_getAssociatedObject(self.session,&sceneHostKey); }
- (UIApplicationSceneSettings *)crsui_mapStyleProvider {
  UIApplicationSceneSettings *settings=self._FBSScene.settings;
  settings.scene=self;
  return settings;
}
- (UIApplicationSceneSettings *)crsui_frameRateLimitProvider { return self.crsui_mapStyleProvider; }
- (void)_readySceneForConnection {
  self._FBSScene.settings.scene=self;
  [self.session setValue:self forKey:@"scene"];
}
- (void)_invalidate {
  self._FBSScene.settings.scene=nil;
  [self._FBSScene.actions removeAllObjects];
  [self.session setValue:nil forKey:@"scene"];
}
- (NSString *)_identifier { return self._FBSScene.identifier; }
- (void)_registerSettingsDiffActionArray:(NSArray *)actions forKey:(id)key {
  self._FBSScene.actions[key]=actions;
}
- (void)_unregisterSettingsDiffActionArrayForKey:(id)key {
  [self._FBSScene.actions removeObjectForKey:key];
}
@end

@implementation UIScreen (IOSRuntimeHost)
+ (UIScreen *)_screenForScene:(IOSVehicleHost *)host {
  return host.settings.screen ?: UIScreen.mainScreen;
}
@end

#import <objc/message.h>

// UIKit owns a session's identity and configuration. A second screen can
// coexist with Neo's initial application session without replacing it.
@interface IOSVehicleSession : UISceneSession
@property(nonatomic,copy) NSString *identity;
@property(nonatomic,copy) NSString *sessionRole;
@property(nonatomic,retain) UISceneConfiguration *selectedConfiguration;
@property(nonatomic,weak) UIScene *connectedScene;
@end
@implementation IOSVehicleSession
- (NSString *)persistentIdentifier { return self.identity; }
- (UISceneSessionRole)role { return self.sessionRole; }
- (UISceneConfiguration *)configuration { return [[self.selectedConfiguration copy] autorelease]; }
- (UIScene *)scene { return self.connectedScene; }
- (void)setScene:(UIScene *)scene { self.connectedScene=scene; }
- (void)dealloc {
  [_identity release]; [_sessionRole release]; [_selectedConfiguration release]; [super dealloc];
}
@end

@interface UIScene (WindowHost)
- (void)_readySceneForConnection;
- (void)_invalidate;
- (UIWindow *)carWindow;
- (id)interfaceController;
@end

static char windowHostKey;
@implementation UIWindow (IOSVehicleHost)
- (void)_setWindowHostingScene:(UIScene *)scene {
  IOSVehicleHost *host=scene._FBSScene;
  objc_setAssociatedObject(self,&windowHostKey,host,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  if (host) self.screen=host.settings.screen;
}
@end

UIApplication *UIApp;
NSString *iosruntime_vehicle_role;
void (*iosruntime_vehicle_log)(const char *step,const char *value);
static UIScene *vehicleScene;
BOOL iosruntime_vehicle_active(void) { return vehicleScene!=nil; }
static id<UISceneDelegate> vehicleDelegate;
void iosruntime_select_input_display(bool car);
void iosruntime_connect_templates(id controller, UIWindow *window);
void iosruntime_scene_event(UIScene *scene,NSNotificationName event);

static NSSet *(*originalScenes)(id,SEL);
static NSSet *(*originalSessions)(id,SEL);
static NSArray *(*originalScreens)(id,SEL);
static NSSet *connectedScenes(id app,SEL cmd) {
  NSSet *scenes=originalScenes(app,cmd);
  return vehicleScene?[scenes setByAddingObject:vehicleScene]:scenes;
}
static NSSet *openSessions(id app,SEL cmd) {
  NSSet *sessions=originalSessions(app,cmd);
  return vehicleScene?[sessions setByAddingObject:vehicleScene.session]:sessions;
}
static NSArray *connectedScreens(id cls,SEL cmd) {
  NSArray *screens=originalScreens(cls,cmd);
  UIScreen *screen=vehicleScene._FBSScene.settings.screen;
  return screen?[screens arrayByAddingObject:screen]:screens;
}
static void registerDisplayQueries(void) {
  if (originalScenes) return;
  originalScenes=(void *)method_setImplementation(
      class_getInstanceMethod(UIApplication.class,@selector(connectedScenes)),(IMP)connectedScenes);
  originalSessions=(void *)method_setImplementation(
      class_getInstanceMethod(UIApplication.class,@selector(openSessions)),(IMP)openSessions);
  originalScreens=(void *)method_setImplementation(
      class_getClassMethod(UIScreen.class,@selector(screens)),(IMP)connectedScreens);
}

static void record(const char *step,id value) {
  if (iosruntime_vehicle_log)
    iosruntime_vehicle_log(step,value?class_getName(object_getClass(value)):"nil");
}
@implementation UIApplication (VehicleLifecycle)
- (BOOL)_hasApplicationCalledLaunchDelegate {
  return self.delegate && self.applicationState!=UIApplicationStateBackground;
}
@end

static void connectVehicle(int width,int height,double scale,int rate) {
  UIApplication *app=UIApplication.sharedApplication;
  id<UIApplicationDelegate> delegate=app.delegate;
  if (!delegate || !iosruntime_vehicle_role || vehicleScene) return;
  UIApp=app;
  record("step session before",nil);
  IOSVehicleSession *session=((id(*)(id,SEL))objc_msgSend)(IOSVehicleSession.class,@selector(new));
  record("step session created",session);
  session.identity=NSUUID.UUID.UUIDString;
  session.sessionRole=iosruntime_vehicle_role;
  record("step options before",nil);
  IOSVehicleConnectionOptions *options=((id(*)(id,SEL))objc_msgSend)(IOSVehicleConnectionOptions.class,@selector(new));
  record("step options created",options);
  [options configureWithSession:session pixels:CGSizeMake(width,height) scale:scale refresh:rate];
  record("step options configured",options);
  record("configuration request",delegate);
  UISceneConfiguration *config=nil;
  if ([delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)])
    config=[delegate application:app configurationForConnectingSceneSession:session options:options];
  if (!config) config=[UISceneConfiguration configurationWithName:nil sessionRole:session.role];
  session.selectedConfiguration=config;
  record("configuration",config);
  if (iosruntime_vehicle_log) {
    NSString *detail=[NSString stringWithFormat:@"name=%@ role=%@ scene=%@ delegate=%@",
        config.name, config.role, NSStringFromClass(config.sceneClass), NSStringFromClass(config.delegateClass)];
    iosruntime_vehicle_log("configuration detail",detail.UTF8String);
  }
  Class cls=config.sceneClass ?: NSClassFromString(@"CPTemplateApplicationScene");
  if (![cls isSubclassOfClass:NSClassFromString(@"CPTemplateApplicationScene")] || !config.delegateClass) {
    Class carDelegate=nil;
    int count=objc_getClassList(NULL,0);
    Class *classes=(Class *)malloc(sizeof(Class)*count);
    if (classes) {
      count=objc_getClassList(classes,count);
      for (int i=0;i<count;i++) {
        const char *name=class_getName(classes[i]);
        if (!name || !strstr(name,"CarPlaySceneDelegate")) continue;
        if (class_getInstanceMethod(classes[i],@selector(templateApplicationScene:didConnectInterfaceController:toWindow:)) ||
            class_getInstanceMethod(classes[i],@selector(templateApplicationScene:didConnectInterfaceController:))) {
          carDelegate=classes[i];
          break;
        }
      }
      free(classes);
    }
    if (carDelegate) {
      if (iosruntime_vehicle_log) iosruntime_vehicle_log("fallback car delegate",class_getName(carDelegate));
      config=[UISceneConfiguration configurationWithName:nil sessionRole:session.role];
      config.sceneClass=NSClassFromString(@"CPTemplateApplicationScene");
      config.delegateClass=carDelegate;
      session.selectedConfiguration=config;
      cls=config.sceneClass;
    }
  }
  if (![cls isSubclassOfClass:NSClassFromString(@"CPTemplateApplicationScene")] || !config.delegateClass) {
    record("no car scene delegate",nil);
    [options release]; [session release];
    return;
  }
  vehicleDelegate=[config.delegateClass new];
  record("scene delegate",vehicleDelegate);
  vehicleScene=[[cls alloc] initWithSession:session connectionOptions:options];
  registerDisplayQueries();
  record("scene",vehicleScene);
  vehicleScene.delegate=vehicleDelegate;
  [vehicleScene _readySceneForConnection];
  record("controller",vehicleScene.interfaceController);
  record("window",vehicleScene.carWindow);
  iosruntime_connect_templates(vehicleScene.interfaceController,vehicleScene.carWindow);
  if ([vehicleDelegate respondsToSelector:@selector(scene:willConnectToSession:options:)])
    [vehicleDelegate scene:vehicleScene willConnectToSession:session options:options];
  [NSNotificationCenter.defaultCenter postNotificationName:UISceneWillConnectNotification object:vehicleScene];
  if (app.applicationState!=UIApplicationStateBackground)
    iosruntime_scene_event(vehicleScene,UISceneWillEnterForegroundNotification);
  if (app.applicationState==UIApplicationStateActive)
    iosruntime_scene_event(vehicleScene,UISceneDidActivateNotification);
  if (iosruntime_vehicle_log) {
    NSString *stats=[NSString stringWithFormat:@"scenes=%lu sessions=%lu screens=%lu active=%d",
        (unsigned long)app.connectedScenes.count,(unsigned long)app.openSessions.count,
        (unsigned long)UIScreen.screens.count,vehicleScene.activationState==UISceneActivationStateForegroundActive];
    iosruntime_vehicle_log("scene counts",stats.UTF8String);
  }
  record("connected",vehicleScene.carWindow.rootViewController);
  record("initial template",[vehicleScene.interfaceController valueForKey:@"rootTemplate"]);
  [session release];
  [options release];
}
void iosruntime_vehicle_display(int width,int height,double scale,int rate) {
  @autoreleasepool {
    if (width>0 && height>0)
      connectVehicle(width,height,scale,rate);
    else if (vehicleScene) {
      record("disconnect",vehicleScene.carWindow.rootViewController);
      if (vehicleScene.carWindow.isKeyWindow) iosruntime_select_input_display(false);
      if (vehicleScene.activationState==UISceneActivationStateForegroundActive)
        iosruntime_scene_event(vehicleScene,UISceneWillDeactivateNotification);
      if (vehicleScene.activationState==UISceneActivationStateForegroundInactive)
        iosruntime_scene_event(vehicleScene,UISceneDidEnterBackgroundNotification);
      [vehicleScene _invalidate];
      if ([vehicleDelegate respondsToSelector:@selector(sceneDidDisconnect:)])
        [vehicleDelegate sceneDidDisconnect:vehicleScene];
      [NSNotificationCenter.defaultCenter postNotificationName:UISceneDidDisconnectNotification object:vehicleScene];
      vehicleScene.delegate=nil;
      [vehicleScene release]; vehicleScene=nil;
      [vehicleDelegate release]; vehicleDelegate=nil;
      record("disconnected",UIApp.keyWindow.rootViewController);
    }
  }
}

// Neo's compositor consumes the visible UIWindow layers in z order. Keep
// both sets live and pass each set to its own Metal drawable.
int (*iosruntime_compose_display)(NSArray *,unsigned,unsigned,double,int);
int iosruntime_vehicle_compose(NSArray<CALayer *> *layers,unsigned width,unsigned height,double scale) {
  UIWindow *window=vehicleScene.carWindow;
  if (!window || window.hidden)
    return iosruntime_compose_display(layers,width,height,scale,0);
  NSMutableArray *phone=[NSMutableArray arrayWithCapacity:layers.count];
  NSMutableArray *car=[NSMutableArray array];
  for (CALayer *layer in layers) {
    if (layer==window.layer || ([layer.delegate isKindOfClass:UIWindow.class] &&
        objc_getAssociatedObject(layer.delegate,&windowHostKey)==vehicleScene._FBSScene))
      [car addObject:layer];
    else
      [phone addObject:layer];
  }
  if (!car.count) [car addObject:window.layer];
  IOSVehicleScreen *screen=vehicleScene._FBSScene.settings.screen;
  int ok=iosruntime_compose_display(car,screen.pixels.width,screen.pixels.height,screen.scale,1);
  static int status=-1;
  if (status!=ok) {
    record(ok?"frame":"composition failed",window.rootViewController);
    status=ok;
  }
  return iosruntime_compose_display(phone,width,height,scale,0);
}

// Neo routes new touches through the key window, then keeps the hit-tested
// view for the rest of the gesture. Change focus only on a new touch.
void iosruntime_select_input_display(bool car) {
  @autoreleasepool {
    UIWindow *vehicle=vehicleScene.carWindow;
    if (!vehicle) return;
    UIWindow *target=vehicle;
    if (!car) {
      target=UIApp.keyWindow;
      if (target==vehicle || target.hidden || !target)
        for (UIWindow *other in UIApp.windows.reverseObjectEnumerator)
          if (!other.hidden && other!=vehicle && other.rootViewController) {
            target=other;
            break;
          }
    }
    if (target && !target.isKeyWindow) [target makeKeyWindow];
    record("input",UIApp.keyWindow.rootViewController);
  }
}
