// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/runtime.h>

static id RawBytes(CLLocation *location) {
    Ivar internalIvar = class_getInstanceVariable(location.class, "_internal");
    if (!internalIvar || ivar_getTypeEncoding(internalIvar)[0] != '@') return NSNull.null;
    id internal = object_getIvar(location, internalIvar);
    if (!internal) return NSNull.null;
    Ivar start = class_getInstanceVariable(object_getClass(internal), "fLocation");
    Ivar end = class_getInstanceVariable(object_getClass(internal), "fMatchInfo");
    if (!start || !end) return NSNull.null;
    NSString *common = @"\"suitability\"i\"coordinate\"{?=\"latitude\"d\"longitude\"d}\"horizontalAccuracy\"d\"altitude\"d\"verticalAccuracy\"d";
    NSString *tail = @"\"speed\"d\"speedAccuracy\"d\"course\"d\"courseAccuracy\"d\"timestamp\"d\"confidence\"i\"lifespan\"d\"type\"i\"rawCoordinate\"{?=\"latitude\"d\"longitude\"d}\"rawCourse\"d\"floor\"i\"integrity\"I\"referenceFrame\"i\"rawReferenceFrame\"i\"signalEnvironmentType\"i\"ellipsoidalAltitude\"d\"fromSimulationController\"B}";
    NSString *type156 = [NSString stringWithFormat:@"{?=%@%@", common, tail];
    NSString *type176 = [NSString stringWithFormat:@"{?=\"padding1\"i%@\"padding2\"d\"padding3\"d%@", common, tail];
    NSString *actual = [NSString stringWithUTF8String:ivar_getTypeEncoding(start)];
    ptrdiff_t offset = ivar_getOffset(start);
    // fMatchInfo 是对象指针，156 字节记录末尾可有 4 字节对齐间隙。
    ptrdiff_t span = ivar_getOffset(end) - offset;
    ptrdiff_t size = span == 160 ? 156 : span;
    if (!((size == 156 && [actual isEqualToString:type156]) ||
          (size == 176 && [actual isEqualToString:type176]))) return NSNull.null;
    if (offset < 0 || (size_t)(offset + size) > class_getInstanceSize(object_getClass(internal))) return NSNull.null;
    const unsigned char *bytes = (const unsigned char *)(__bridge const void *)internal + offset;
    NSMutableString *hex = [NSMutableString stringWithCapacity:(NSUInteger)size * 2];
    for (ptrdiff_t i = 0; i < size; i++) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

@interface TraceController : UIViewController <CLLocationManagerDelegate, UITextFieldDelegate>
@property(nonatomic, strong) CLLocationManager *manager;
@property(nonatomic, strong) UITextField *scenario;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) NSFileHandle *trace;
@property(nonatomic) NSInteger batch;
@property(nonatomic) BOOL updating;
- (void)record:(NSString *)event fix:(CLLocation *)fix extra:(NSDictionary *)extra;
@end

@implementation TraceController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.manager = [CLLocationManager new];
    self.manager.desiredAccuracy = kCLLocationAccuracyBest;
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"trace.jsonl"];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) [NSFileManager.defaultManager createFileAtPath:path contents:nil attributes:nil];
    self.trace = [NSFileHandle fileHandleForWritingAtPath:path];
    [self.trace seekToEndOfFile];
    self.scenario = [UITextField new];
    self.scenario.placeholder = @"场景：GNSS/网络、精确/模糊、后台撤权";
    self.scenario.borderStyle = UITextBorderStyleRoundedRect;
    self.scenario.text = @"未标记";
    self.scenario.delegate = self;
    self.status = [UILabel new];
    self.status.numberOfLines = 0;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.scenario, self.status]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    NSArray *titles = @[@"申请使用时授权", @"申请始终授权", @"开始前台连续更新", @"开始后台连续更新", @"停止更新", @"读取原/新管理器缓存"];
    NSArray *actions = @[@"whenInUse", @"always", @"beginForeground", @"beginBackground", @"stop", @"snapshot"];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:titles[i] forState:UIControlStateNormal];
        [button addTarget:self action:NSSelectorFromString(actions[i]) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16]]];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(background:) name:UISceneDidEnterBackgroundNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(foreground:) name:UISceneWillEnterForegroundNotification object:nil];
    [self record:@"start" fix:nil extra:@{@"system": UIDevice.currentDevice.systemVersion}];
    self.manager.delegate = self;
}
- (BOOL)textFieldShouldReturn:(UITextField *)textField { [textField resignFirstResponder]; return YES; }
- (void)record:(NSString *)event fix:(CLLocation *)fix extra:(NSDictionary *)extra {
    id value = NSNull.null;
    if (fix) {
        CLLocationSourceInformation *source = fix.sourceInformation;
        value = @{@"timestamp": @(fix.timestamp.timeIntervalSinceReferenceDate),
                  @"coordinate": @[@(fix.coordinate.latitude), @(fix.coordinate.longitude)],
                  @"horizontalAccuracy": @(fix.horizontalAccuracy),
                  @"simulated": source ? @(source.isSimulatedBySoftware) : NSNull.null,
                  @"accessory": source ? @(source.isProducedByAccessory) : NSNull.null,
                  @"bytes": RawBytes(fix)};
    }
    NSMutableDictionary *row = [@{@"event": event, @"time": @(CFAbsoluteTimeGetCurrent()),
        @"auth": @(self.manager.authorizationStatus), @"accuracy": @(self.manager.accuracyAuthorization),
        @"scenario": self.scenario.text ?: @"", @"batch": @(self.batch), @"fix": value} mutableCopy];
    [row addEntriesFromDictionary:extra ?: @{}];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:row options:0 error:&error];
    if (data && self.trace) {
        [self.trace writeData:data];
        [self.trace writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
        [self.trace synchronizeFile];
    }
    self.status.text = [NSString stringWithFormat:@"%@  batch=%ld\nauth=%d accuracy=%ld 更新=%@\n%@", event, (long)self.batch,
        self.manager.authorizationStatus, (long)self.manager.accuracyAuthorization, self.updating ? @"开" : @"关",
        !self.trace ? @"无法打开 Documents/trace.jsonl" : (error.localizedDescription ?: @"Documents/trace.jsonl")];
}
- (void)whenInUse { [self.manager requestWhenInUseAuthorization]; }
- (void)always { [self.manager requestAlwaysAuthorization]; }
- (void)beginForeground { [self begin:NO]; }
- (void)beginBackground { [self begin:YES]; }
- (void)begin:(BOOL)background {
    self.manager.allowsBackgroundLocationUpdates = background;
    self.manager.pausesLocationUpdatesAutomatically = NO;
    self.manager.showsBackgroundLocationIndicator = background;
    self.updating = YES;
    [self record:@"begin" fix:nil extra:@{@"backgroundUpdates": @(background)}];
    [self.manager startUpdatingLocation];
}
- (void)stop {
    [self.manager stopUpdatingLocation];
    self.updating = NO;
    [self record:@"stop" fix:nil extra:nil];
}
- (void)background:(NSNotification *)notification { [self record:@"background" fix:nil extra:nil]; }
- (void)foreground:(NSNotification *)notification { [self record:@"foreground" fix:nil extra:nil]; }
- (void)snapshot { self.batch++; [self caches]; }
- (void)caches {
    [self record:@"cache" fix:self.manager.location extra:nil];
    CLLocationManager *fresh = [CLLocationManager new];
    [self record:@"new" fix:fresh.location extra:nil];
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager { [self record:@"authorization" fix:nil extra:nil]; }
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    [self record:@"error" fix:nil extra:@{@"code": @(error.code), @"domain": error.domain}];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    self.batch++;
    CLLocation *cached = manager.location;
    CLLocation *fresh = [CLLocationManager new].location;
    for (CLLocation *fix in locations) [self record:@"callback" fix:fix extra:nil];
    [self record:@"cache" fix:cached extra:nil];
    [self record:@"new" fix:fresh extra:nil];
}
@end

@interface TraceScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation TraceScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [TraceController new];
    [self.window makeKeyAndVisible];
}
@end
@interface TraceApp : UIResponder <UIApplicationDelegate>
@end
@implementation TraceApp
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(TraceApp.class)); }
}
