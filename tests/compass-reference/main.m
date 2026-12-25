// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <CoreLocation/CoreLocation.h>
#import <CoreMotion/CoreMotion.h>

@interface CompassController : UIViewController <CLLocationManagerDelegate>
@property(nonatomic) CLLocationManager *location;
@property(nonatomic) CMMotionManager *motion;
@property(nonatomic) NSFileHandle *output;
@property(nonatomic) NSURL *logURL;
@property(nonatomic) UITextView *status;
@property(nonatomic) NSUInteger headings;
@end

@implementation CompassController
- (void)record:(NSString *)kind fields:(NSDictionary *)fields {
    if (!self.output) return;
    NSMutableDictionary *event = [fields mutableCopy];
    event[@"event"] = kind;
    event[@"wallTime"] = @(NSDate.date.timeIntervalSince1970);
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:event options:0 error:&error];
    if (!data) { self.status.text = error.localizedDescription; return; }
    [self.output writeData:data];
    [self.output writeData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.location = [CLLocationManager new];
    self.location.delegate = self;
    self.location.headingFilter = kCLHeadingFilterNone;
    self.motion = [CMMotionManager new];
    self.motion.magnetometerUpdateInterval = 0.1;
    UIStackView *stack = [[UIStackView alloc] initWithFrame:CGRectZero];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-16]]];
    NSArray *titles = @[@"开始采集", @"记录已看到校准提示", @"记录已完成手动转动", @"停止采集", @"分享采集记录"];
    SEL actions[] = {@selector(start), @selector(markPrompt), @selector(markRotation), @selector(stop), @selector(share)};
    for (NSUInteger i = 0; i < titles.count; ++i) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:titles[i] forState:UIControlStateNormal];
        [button addTarget:self action:actions[i] forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }
    self.status = [UITextView new];
    self.status.editable = NO;
    self.status.text = @"采集公开 CLHeading、校准提示回调与 CoreMotion 磁力计字段。开始后按现场系统提示操作；停止后分享 JSONL。";
    [stack addArrangedSubview:self.status];
}
- (void)start {
    if (self.output) return;
    NSString *name = [NSString stringWithFormat:@"compass-%@.jsonl", NSUUID.UUID.UUIDString];
    self.logURL = [[NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:name];
    if (![NSFileManager.defaultManager createFileAtPath:self.logURL.path contents:nil attributes:nil]) {
        self.status.text = @"无法创建采集文件"; return;
    }
    self.output = [NSFileHandle fileHandleForWritingAtPath:self.logURL.path];
    self.headings = 0;
    [self record:@"start" fields:@{@"systemVersion": UIDevice.currentDevice.systemVersion,
        @"headingAvailable": @(CLLocationManager.headingAvailable),
        @"magnetometerAvailable": @(self.motion.magnetometerAvailable),
        @"authorization": @(self.location.authorizationStatus)}];
    [self.location requestWhenInUseAuthorization];
    [self.location startUpdatingHeading];
    __weak CompassController *weakSelf = self;
    if (self.motion.magnetometerAvailable) {
        [self.motion startMagnetometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMMagnetometerData *data, NSError *error) {
            CompassController *controller = weakSelf;
            if (error) [controller record:@"magnetometerError" fields:@{@"domain": error.domain, @"code": @(error.code)}];
            if (data) [controller record:@"magnetometer" fields:@{@"uptime": @(data.timestamp),
                @"x": @(data.magneticField.x), @"y": @(data.magneticField.y), @"z": @(data.magneticField.z)}];
        }];
    }
    self.status.text = self.logURL.lastPathComponent;
}
- (void)markPrompt { [self record:@"operatorObservedCalibrationPrompt" fields:@{}]; }
- (void)markRotation { [self record:@"operatorCompletedRotation" fields:@{}]; }
- (void)stop {
    if (!self.output) return;
    [self.location stopUpdatingHeading];
    [self.motion stopMagnetometerUpdates];
    [self record:@"stop" fields:@{@"headingCount": @(self.headings)}];
    [self.output closeFile];
    self.output = nil;
    self.status.text = [NSString stringWithFormat:@"已停止，航向回调 %lu 次\n%@", (unsigned long)self.headings, self.logURL.lastPathComponent];
}
- (void)share {
    [self stop];
    if (!self.logURL) return;
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[self.logURL] applicationActivities:nil];
    activity.popoverPresentationController.sourceView = self.view;
    [self presentViewController:activity animated:YES completion:nil];
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    [self record:@"authorization" fields:@{@"status": @(manager.authorizationStatus)}];
}
- (void)locationManager:(CLLocationManager *)manager didUpdateHeading:(CLHeading *)heading {
    (void)manager;
    if (!self.output) return;
    ++self.headings;
    NSMutableDictionary *fields = [@{@"timestamp": @(heading.timestamp.timeIntervalSince1970),
        @"magneticHeading": @(heading.magneticHeading), @"trueHeading": @(heading.trueHeading),
        @"headingAccuracy": @(heading.headingAccuracy), @"x": @(heading.x), @"y": @(heading.y), @"z": @(heading.z)} mutableCopy];
    Ivar internal = class_getInstanceVariable(CLHeading.class, "_internal");
    id storage = internal ? object_getIvar(heading, internal) : nil;
    Ivar record = storage ? class_getInstanceVariable(object_getClass(storage), "fHeading") : NULL;
    const char *layout = record ? ivar_getTypeEncoding(record) : NULL;
    if (layout && !strcmp(layout, "{?=\"x\"d\"y\"d\"z\"d\"magneticHeading\"d\"trueHeading\"d\"accuracy\"d\"timestamp\"d\"temperature\"d\"magnitude\"d\"inclination\"d\"calibration\"i\"headingMode\"i}")) {
        const uint8_t *bytes = (const uint8_t *)(__bridge const void *)storage + ivar_getOffset(record);
        int32_t modes[2];
        memcpy(modes, bytes + 80, sizeof modes);
        fields[@"calibration"] = @(modes[0]);
        fields[@"headingMode"] = @(modes[1]);
    }
    [self record:@"heading" fields:fields];
    self.status.text = [NSString stringWithFormat:@"航向 %lu 次\n磁北 %.2f° 真北 %.2f° 精度 %.2f°\n%@", (unsigned long)self.headings,
        heading.magneticHeading, heading.trueHeading, heading.headingAccuracy, self.logURL.lastPathComponent];
}
- (BOOL)locationManagerShouldDisplayHeadingCalibration:(CLLocationManager *)manager {
    (void)manager;
    [self record:@"calibrationPromptRequested" fields:@{@"allowDisplay": @YES}];
    return YES;
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    (void)manager;
    [self record:@"locationError" fields:@{@"domain": error.domain, @"code": @(error.code)}];
}
@end

@interface CompassApp : UIResponder <UIApplicationDelegate>
@property(nonatomic) UIWindow *window;
@end
@implementation CompassApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application; (void)options;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [CompassController new];
    [self.window makeKeyAndVisible];
    return YES;
}
- (void)applicationDidEnterBackground:(UIApplication *)application {
    (void)application;
    [(CompassController *)self.window.rootViewController stop];
}
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(CompassApp.class)); }
}
