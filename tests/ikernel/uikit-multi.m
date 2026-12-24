// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <fcntl.h>
#import <stdarg.h>
#import <time.h>
#import <unistd.h>

#ifdef RUNTIME_SERVICE_PROBE
#import <signal.h>
extern void RuntimeServiceProbeStart(void);
extern pid_t RuntimeServiceProbePID(void);
extern void RuntimeServiceProbeSignal(int signal);
#endif

static atomic_uint_fast64_t heartbeatSequence;
static dispatch_source_t heartbeatTimer;
static NSHashTable<UIViewController *> *controllers;
static NSUInteger connectedScenes;
static BOOL requestedSecondScene;

static void multiLog(NSString *event, NSString *session, NSUInteger touches) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    NSString *line = [NSString stringWithFormat:
        @"RuntimeMulti event=%@ pid=%d scene=%@ touches=%lu heartbeat=%llu monotonic=%.3f\n",
        event, getpid(), session ?: @"process", (unsigned long)touches,
        (unsigned long long)atomic_load(&heartbeatSequence), now.tv_sec + now.tv_nsec / 1e9];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/RuntimeMulti.log"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        (void)write(fd, data.bytes, data.length);
        close(fd);
    }
}

@interface MultiController : UIViewController
@property(nonatomic, copy) NSString *sessionIdentifier;
@property(nonatomic) NSUInteger ordinal;
@property(nonatomic) NSUInteger touches;
@property(nonatomic, strong) UILabel *titleLabel;
@property(nonatomic, strong) UILabel *sceneLabel;
@property(nonatomic, strong) UILabel *heartbeatLabel;
@property(nonatomic, strong) UILabel *touchLabel;
@property(nonatomic, strong) UIButton *switchButton;
@property(nonatomic, strong) UIButton *backgroundButton;
@property(nonatomic, strong) UIButton *blockButton;
#ifdef RUNTIME_SERVICE_PROBE
@property(nonatomic, strong) UIButton *serviceUSRButton;
@property(nonatomic, strong) UIButton *serviceKillButton;
#endif
@property(nonatomic) UIBackgroundTaskIdentifier backgroundTask;
@property(nonatomic, strong) UIView *marker;
- (void)refreshHeartbeat;
@end

@implementation MultiController
- (UILabel *)labelWithSize:(CGFloat)size {
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    label.textColor = UIColor.whiteColor;
    label.numberOfLines = 0;
    [self.view addSubview:label];
    return label;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    BOOL second = self.ordinal == 2;
    self.view.backgroundColor = second ? [UIColor colorWithRed:0.68 green:0.25 blue:0.06 alpha:1]
                                      : [UIColor colorWithRed:0.08 green:0.23 blue:0.57 alpha:1];
    self.titleLabel = [self labelWithSize:30];
    self.titleLabel.text = second ? @"窗口 B · 橙色" : @"窗口 A · 蓝色";
    self.sceneLabel = [self labelWithSize:13];
    self.sceneLabel.text = [NSString stringWithFormat:@"进程 %d\n场景 %@", getpid(), self.sessionIdentifier];
    self.heartbeatLabel = [self labelWithSize:23];
    self.touchLabel = [self labelWithSize:22];
    self.touchLabel.text = @"点击此窗口，记录独立触控";
    self.switchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.switchButton setTitle:@"切换到另一个窗口" forState:UIControlStateNormal];
    [self.switchButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.switchButton.titleLabel.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    self.switchButton.layer.borderWidth = 2;
    self.switchButton.layer.borderColor = UIColor.whiteColor.CGColor;
    self.switchButton.layer.cornerRadius = 12;
    [self.switchButton addTarget:self action:@selector(switchWindow) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.switchButton];
    self.backgroundTask = UIBackgroundTaskInvalid;
    self.backgroundButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.backgroundButton setTitle:@"开启 8 秒后台任务" forState:UIControlStateNormal];
    [self.backgroundButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.backgroundButton addTarget:self action:@selector(beginBackgroundTask) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.backgroundButton];
    self.blockButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.blockButton setTitle:@"阻塞主线程 12 秒" forState:UIControlStateNormal];
    [self.blockButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [self.blockButton addTarget:self action:@selector(blockMainThread) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.blockButton];
#ifdef RUNTIME_SERVICE_PROBE
    self.serviceUSRButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.serviceKillButton = [UIButton buttonWithType:UIButtonTypeSystem];
    for (UIButton *button in @[self.serviceUSRButton, self.serviceKillButton]) {
        [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.titleLabel.numberOfLines = 2;
        button.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        button.layer.borderWidth = 1;
        button.layer.borderColor = UIColor.whiteColor.CGColor;
        [self.view addSubview:button];
    }
    [self.serviceUSRButton addTarget:self action:@selector(restartService) forControlEvents:UIControlEventTouchUpInside];
    [self.serviceKillButton addTarget:self action:@selector(killService) forControlEvents:UIControlEventTouchUpInside];
#endif
    self.marker = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
    self.marker.backgroundColor = UIColor.yellowColor;
    self.marker.layer.cornerRadius = 15;
    self.marker.userInteractionEnabled = NO;
    self.marker.hidden = YES;
    [self.view addSubview:self.marker];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapped:)];
    tap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tap];
    [controllers addObject:self];
    [self refreshHeartbeat];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    CGFloat top = self.view.safeAreaInsets.top + 24;
    self.titleLabel.frame = CGRectMake(24, top, width - 48, 48);
    self.sceneLabel.frame = CGRectMake(24, top + 64, width - 48, 90);
    self.heartbeatLabel.frame = CGRectMake(24, top + 174, width - 48, 48);
    self.touchLabel.frame = CGRectMake(24, top + 240, width - 48, 80);
    self.switchButton.frame = CGRectMake(24, top + 334, width - 48, 58);
    self.backgroundButton.frame = CGRectMake(24, top + 410, width - 48, 58);
    self.blockButton.frame = CGRectMake(24, top + 486, width - 48, 58);
#ifdef RUNTIME_SERVICE_PROBE
    self.serviceUSRButton.frame = CGRectMake(24, top + 562, width - 48, 58);
    self.serviceKillButton.frame = CGRectMake(24, top + 638, width - 48, 58);
#endif
}
- (void)refreshHeartbeat {
    self.heartbeatLabel.text = [NSString stringWithFormat:@"进程心跳 %llu",
                               (unsigned long long)atomic_load(&heartbeatSequence)];
#ifdef RUNTIME_SERVICE_PROBE
    pid_t pid = RuntimeServiceProbePID();
    self.serviceUSRButton.enabled = self.serviceKillButton.enabled = pid > 1;
    [self.serviceUSRButton setTitle:pid > 1 ? [NSString stringWithFormat:@"SIGUSR1 重建服务（PID %d）", pid] : @"等待验证服务 PID"
                           forState:UIControlStateNormal];
    [self.serviceKillButton setTitle:pid > 1 ? [NSString stringWithFormat:@"SIGKILL 重建服务（PID %d）", pid] : @"等待验证服务 PID"
                            forState:UIControlStateNormal];
#endif
}
#ifdef RUNTIME_SERVICE_PROBE
- (void)restartService {
    RuntimeServiceProbeSignal(SIGUSR1);
    self.touchLabel.text = @"已请求 SIGUSR1，3 秒后复测双服务";
}
- (void)killService {
    RuntimeServiceProbeSignal(SIGKILL);
    self.touchLabel.text = @"已请求 SIGKILL，3 秒后复测双服务";
}
#endif
- (void)tapped:(UITapGestureRecognizer *)gesture {
    CGPoint location = [gesture locationInView:self.view];
    ++self.touches;
    self.marker.center = location;
    self.marker.hidden = NO;
    self.touchLabel.text = [NSString stringWithFormat:@"窗口 %@ · 触控 %lu\n坐标 %.0f, %.0f",
        self.ordinal == 2 ? @"B" : @"A", (unsigned long)self.touches, location.x, location.y];
    multiLog(@"touch", self.sessionIdentifier, self.touches);
}
- (void)finishBackgroundTask:(NSString *)reason {
    UIBackgroundTaskIdentifier identifier;
    @synchronized (self) {
        identifier = self.backgroundTask;
        self.backgroundTask = UIBackgroundTaskInvalid;
    }
    if (identifier == UIBackgroundTaskInvalid) return;
    multiLog([NSString stringWithFormat:@"%@ task=%lu", reason, (unsigned long)identifier], self.sessionIdentifier, self.touches);
    [UIApplication.sharedApplication endBackgroundTask:identifier];
    dispatch_async(dispatch_get_main_queue(), ^{ self.backgroundButton.enabled = YES; });
}
- (void)beginBackgroundTask {
    self.backgroundButton.enabled = NO;
    __weak MultiController *controller = self;
    self.backgroundTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"RuntimeMultiEightSeconds"
        expirationHandler:^{ [controller finishBackgroundTask:@"background-expired"]; }];
    multiLog([NSString stringWithFormat:@"background-begin task=%lu", (unsigned long)self.backgroundTask], self.sessionIdentifier, self.touches);
    if (self.backgroundTask == UIBackgroundTaskInvalid) { self.backgroundButton.enabled = YES; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        [self finishBackgroundTask:@"background-end"];
    });
}
- (void)blockMainThread {
    multiLog(@"main-block-begin", self.sessionIdentifier, self.touches);
    sleep(12);
    multiLog(@"main-block-end", self.sessionIdentifier, self.touches);
}
- (void)switchWindow {
    UISceneSession *other = nil;
    for (UISceneSession *session in UIApplication.sharedApplication.openSessions)
        if (![session.persistentIdentifier isEqual:self.sessionIdentifier]) { other = session; break; }
    multiLog(@"switch-request", self.sessionIdentifier, self.touches);
    [UIApplication.sharedApplication requestSceneSessionActivation:other userActivity:nil options:nil
        errorHandler:^(NSError *error) { multiLog([@"switch-error:" stringByAppendingString:error.description], self.sessionIdentifier, self.touches); }];
}
@end

@interface MultiSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation MultiSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)options;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    ++connectedScenes;
    NSNumber *saved = session.userInfo[@"windowOrdinal"];
    NSUInteger ordinal = saved ? saved.unsignedIntegerValue : connectedScenes;
    session.userInfo = @{@"windowOrdinal": @(ordinal)};
    MultiController *controller = [MultiController new];
    controller.sessionIdentifier = session.persistentIdentifier;
    controller.ordinal = ordinal;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    multiLog(@"scene-connected", session.persistentIdentifier, ordinal);
    if (!requestedSecondScene && UIApplication.sharedApplication.openSessions.count < 2) {
        requestedSecondScene = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            NSUserActivity *activity = [[NSUserActivity alloc] initWithActivityType:@"dev.iosruntime.probe.multi.second"];
            [UIApplication.sharedApplication requestSceneSessionActivation:nil userActivity:activity options:nil
                errorHandler:^(NSError *error) { multiLog([@"second-scene-error:" stringByAppendingString:error.description], nil, 0); }];
        });
    }
}
- (void)sceneDidBecomeActive:(UIScene *)scene { multiLog(@"scene-active", scene.session.persistentIdentifier, 0); }
- (void)sceneWillResignActive:(UIScene *)scene { multiLog(@"scene-inactive", scene.session.persistentIdentifier, 0); }
- (void)sceneWillEnterForeground:(UIScene *)scene { multiLog(@"scene-foreground", scene.session.persistentIdentifier, 0); }
- (void)sceneDidEnterBackground:(UIScene *)scene { multiLog(@"scene-background", scene.session.persistentIdentifier, 0); }
- (void)sceneDidDisconnect:(UIScene *)scene {
    multiLog(@"scene-disconnected", scene.session.persistentIdentifier, 0);
    self.window = nil;
}
@end

@interface MultiAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation MultiAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application; (void)options;
    controllers = [NSHashTable weakObjectsHashTable];
#ifdef RUNTIME_SERVICE_PROBE
    RuntimeServiceProbeStart();
#endif
    multiLog([@"process-start version=" stringByAppendingString:[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]], nil, 0);
    heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                            dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    dispatch_source_set_timer(heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, 0);
    dispatch_source_set_event_handler(heartbeatTimer, ^{
        atomic_fetch_add(&heartbeatSequence, 1);
        multiLog(@"heartbeat", nil, 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (MultiController *controller in controllers) [controller refreshHeartbeat];
        });
    });
    dispatch_resume(heartbeatTimer);
    return YES;
}
- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    multiLog(@"application-will-terminate", nil, 0);
}
- (UISceneConfiguration *)application:(UIApplication *)application
 configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)application; (void)options;
    return [UISceneConfiguration configurationWithName:@"RuntimeMulti" sessionRole:session.role];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(MultiAppDelegate.class));
    }
}
