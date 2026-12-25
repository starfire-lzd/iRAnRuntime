// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <unistd.h>
#import <dlfcn.h>
#import <pthread.h>
#import <sys/resource.h>
#import <time.h>
#import <notify.h>

@interface NSObject (BoardProbeInterfaces)
+ (id)currentProcess;
+ (id)attributeWithReason:(unsigned)reason flags:(unsigned)flags;
+ (id)attributeWithDuration:(NSTimeInterval)duration warningDuration:(NSTimeInterval)warning
               startPolicy:(NSUInteger)start endPolicy:(NSUInteger)end;
+ (id)limitationForRole:(NSUInteger)role withPercentage:(NSUInteger)percentage
             duration:(NSTimeInterval)duration violationPolicy:(NSUInteger)policy;
- (id)initWithExplanation:(NSString *)name target:(id)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (void)invalidate;
- (BOOL)invalidateSyncWithError:(NSError **)error;
- (void)setExpirationWarningHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(id assertion, NSError *error))handler;
@end

static double mainWall, mainCPU;

static double monotonicSeconds(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return value.tv_sec + value.tv_nsec / 1e9;
}

static double cpuSeconds(void) {
    struct rusage usage = {0};
    getrusage(RUSAGE_SELF, &usage);
    return usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1e6 +
        usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1e6;
}

static void *compute(void *context) {
    double end = *(double *)context;
    volatile uint64_t value = 1;
    while (monotonicSeconds() < end)
        for (unsigned i = 0; i < 10000; ++i) value = value * 1664525 + 1013904223;
    return NULL;
}

static void sampleCPU(NSString *phase) {
    double wall = monotonicSeconds(), cpu = cpuSeconds(), end = wall + 1.5;
    pthread_t workers[2];
    int first = pthread_create(&workers[0], NULL, compute, &end);
    int second = pthread_create(&workers[1], NULL, compute, &end);
    if (!first) pthread_join(workers[0], NULL);
    if (!second) pthread_join(workers[1], NULL);
    double elapsed = monotonicSeconds() - wall, consumed = cpuSeconds() - cpu;
    NSLog(@"BoardProbe cpu phase=%@ wall=%.3f cpu=%.3f ratio=%.3f threads=%d,%d",
        phase, elapsed, consumed, consumed / elapsed, first, second);
}

static id assertionFor(NSString *name, NSArray *attributes) {
    return [[NSClassFromString(@"RBSAssertion") alloc] initWithExplanation:name
        target:[NSClassFromString(@"RBSTarget") currentProcess] attributes:attributes];
}

#ifdef BOARD_HARDWARE
#include "board-motion.m"
#include "board-extension.m"
#include "board-call.m"
#endif

@interface ProbeSceneDelegate : UIResponder <UIWindowSceneDelegate, CLLocationManagerDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) CLLocationManager *manager;
@property(nonatomic, strong) CLLocationManager *controlManager;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic) UIBackgroundTaskIdentifier task;
@property(nonatomic) NSUInteger updates;
@property(nonatomic, strong) id deadlineAssertion;
@property(nonatomic) BOOL nativeRunning;
@property(nonatomic) BOOL cpuRunning;
@property(nonatomic, copy) NSString *locationScene;
@property(nonatomic) int locationStartedToken;
@property(nonatomic) BOOL observingLocationStarted;
@property(nonatomic) BOOL locationSubscribed;
@property(nonatomic) BOOL awaitingLocationAfterStart;
@property(nonatomic) NSUInteger locationStartedCount;
@property(nonatomic) NSUInteger locationCallbackCount;
@end

@implementation ProbeSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    self.task = UIBackgroundTaskInvalid;
    self.manager = [CLLocationManager new];
    self.manager.delegate = self;
    self.locationScene = session.persistentIdentifier;
    __weak ProbeSceneDelegate *owner = self;
    uint32_t registration = notify_register_dispatch("com.apple.locationd.started",
        &_locationStartedToken, dispatch_get_main_queue(), ^(int token) {
            (void)token;
            ProbeSceneDelegate *sceneOwner = owner;
            if (!sceneOwner || !sceneOwner.observingLocationStarted) return;
            ++sceneOwner.locationStartedCount;
            sceneOwner.awaitingLocationAfterStart = YES;
            [sceneOwner logLocation:@"service-started"];
        });
    self.observingLocationStarted = registration == NOTIFY_STATUS_OK;
    if (!self.observingLocationStarted)
        NSLog(@"BoardProbe location observer-failed pid=%d scene=%@ manager=%p status=%u",
            getpid(), self.locationScene, (__bridge void *)self.manager, registration);
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.systemBackgroundColor;
    self.status = [UILabel new];
    self.status.text = @"BoardProbe";
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.numberOfLines = 3;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.status]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 24;
    NSArray *titles = @[@"开始后台定位", @"停止定位", @"申请短任务", @"结束短任务", @"原生断言与到期回调", @"CPU 上限对比", @"切换屏幕常亮", @"同进程新定位管理器"];
    if ([NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"])
        titles = [titles arrayByAddingObject:@"硬件权限与撤销（20 秒）"];
#ifdef BOARD_HARDWARE
    stack.spacing = 5;
    titles = [titles arrayByAddingObjectsFromArray:@[@"运动采集", @"分享扩展", @"麦克风输入", @"本机语音回环"]];
#endif
    for (NSString *title in titles) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:title forState:UIControlStateNormal];
        button.tag = [titles indexOfObject:title];
        [button addTarget:self action:@selector(run:) forControlEvents:UIControlEventTouchUpInside];
        [button.heightAnchor constraintEqualToConstant:52].active = YES;
        [stack addArrangedSubview:button];
    }
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor],
        [stack.widthAnchor constraintEqualToAnchor:controller.view.widthAnchor multiplier:0.9]]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    struct rusage usage = {0};
    getrusage(RUSAGE_SELF, &usage);
    NSLog(@"BoardProbe main-to-window pid=%d wall_ms=%.1f cpu_ms=%.1f maxrss_bytes=%ld",
        getpid(), (monotonicSeconds() - mainWall) * 1000, (cpuSeconds() - mainCPU) * 1000,
        usage.ru_maxrss);
}
- (void)endTask {
    if (self.task == UIBackgroundTaskInvalid) return;
    [UIApplication.sharedApplication endBackgroundTask:self.task];
    self.task = UIBackgroundTaskInvalid;
}
- (void)logLocation:(NSString *)event {
    NSLog(@"BoardProbe location event=%@ pid=%d scene=%@ manager=%p started=%lu subscribed=%d callbacks=%lu updates=%lu",
        event, getpid(), self.locationScene, (__bridge void *)self.manager,
        (unsigned long)self.locationStartedCount, self.locationSubscribed,
        (unsigned long)self.locationCallbackCount, (unsigned long)self.updates);
}
- (void)run:(UIButton *)button {
    switch (button.tag) {
        case 0:
            [self.manager requestWhenInUseAuthorization];
            self.manager.allowsBackgroundLocationUpdates = YES;
            self.locationSubscribed = YES;
            [self logLocation:@"start"];
            [self.manager startUpdatingLocation];
            break;
        case 1:
            [self stopControl];
            [self.manager stopUpdatingLocation];
            self.locationSubscribed = NO;
            [self logLocation:@"stop"];
            break;
        case 2:
            if (self.task == UIBackgroundTaskInvalid) {
                __weak ProbeSceneDelegate *owner = self;
                self.task = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"BoardProbe"
                    expirationHandler:^{ NSLog(@"BoardProbe expired"); [owner endTask]; }];
            }
            break;
        case 3: [self endTask]; break;
        case 4: [self runNativeAssertions]; break;
        case 5: [self runCPU]; break;
        case 7:
            if (!self.controlManager) {
                self.controlManager = [CLLocationManager new];
                self.controlManager.delegate = self;
                self.controlManager.allowsBackgroundLocationUpdates = YES;
                NSLog(@"BoardProbe control start pid=%d original=%p manager=%p", getpid(),
                    (__bridge void *)self.manager, (__bridge void *)self.controlManager);
                [self.controlManager startUpdatingLocation];
            }
            break;
#ifdef BOARD_HARDWARE
        case 9: runBoardMotion(); break;
        case 10: runBoardExtension(self.window.rootViewController); break;
        case 11: runBoardCall(NO); break;
        case 12: runBoardCall(YES); break;
#endif
        case 8:
            [self runHardwareAssertions:button];
            break;
        case 6: {
            UIApplication *app = UIApplication.sharedApplication;
            app.idleTimerDisabled = !app.idleTimerDisabled;
            NSLog(@"BoardProbe idleTimerDisabled=%d", app.idleTimerDisabled);
            break;
        }
    }
    NSLog(@"BoardProbe pid=%d action=%ld task=%lu", getpid(), (long)button.tag, (unsigned long)self.task);
    self.status.text = button.currentTitle;
}
- (void)runHardwareAssertions:(UIButton *)button {
    button.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void (*request)(CFStringRef, CFDictionaryRef, void (^)(bool)) = dlsym(RTLD_DEFAULT, "TCCAccessRequest");
        for (NSString *name in @[@"kTCCServiceMicrophone", @"kTCCServiceMotion"]) {
            CFStringRef *key = dlsym(RTLD_DEFAULT, name.UTF8String);
            if (request && key) request(*key, NULL, ^(bool allowed) {
                NSLog(@"BoardProbe hardware TCC=%@ allowed=%d", name, allowed);
            });
            else NSLog(@"BoardProbe hardware missing=%@", name);
        }
        NSMutableDictionary *held = [NSMutableDictionary dictionary];
        for (NSNumber *reason in @[@3, @4, @5, @7, @8, @9, @12, @13, @19, @23]) {
            id attribute = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:reason.unsignedIntValue flags:1];
            id assertion = assertionFor([NSString stringWithFormat:@"BoardProbe hardware %@", reason], @[attribute]);
            [assertion setInvalidationHandler:^(id invalidated, NSError *error) {
                (void)invalidated;
                NSLog(@"BoardProbe hardware reason=%@ invalidated=%@", reason, error);
            }];
            NSError *error = nil;
            BOOL acquired = [assertion acquireWithError:&error];
            if (acquired) held[reason] = assertion;
            NSLog(@"BoardProbe hardware reason=%@ acquired=%d error=%@", reason, acquired, error);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC),
                dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSNumber *reason in held) {
                NSError *error = nil;
                BOOL released = [held[reason] invalidateSyncWithError:&error];
                NSLog(@"BoardProbe hardware reason=%@ release=%d error=%@", reason, released, error);
            }
            dispatch_async(dispatch_get_main_queue(), ^{ button.enabled = YES; });
        });
    });
}
- (void)runNativeAssertions {
    if (self.nativeRunning) return;
    self.nativeRunning = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSNumber *reason in @[@2, @3, @4, @5, @7, @8, @9, @12, @13, @19, @21, @23]) {
            id attribute = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:reason.unsignedIntValue flags:1];
            id assertion = assertionFor([NSString stringWithFormat:@"BoardProbe legacy %@", reason], @[attribute]);
            NSError *error = nil;
            BOOL acquired = [assertion acquireWithError:&error];
            NSLog(@"BoardProbe legacy reason=%@ acquired=%d error=%@", reason, acquired, error);
            if (acquired) {
                error = nil;
                BOOL revoked = [assertion invalidateSyncWithError:&error];
                NSLog(@"BoardProbe legacy reason=%@ revoked=%d error=%@", reason, revoked, error);
            }
        }
        id legacy = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:4 flags:1];
        id duration = [NSClassFromString(@"RBSDurationAttribute") attributeWithDuration:6
            warningDuration:2 startPolicy:1 endPolicy:1];
        id assertion = assertionFor(@"BoardProbe duration6 warning2", @[legacy, duration]);
        double start = monotonicSeconds();
        __block NSUInteger warnings = 0, invalidations = 0;
        NSObject *callbackLock = [NSObject new];
        __weak ProbeSceneDelegate *owner = self;
        [assertion setExpirationWarningHandler:^{
            @synchronized (callbackLock) { ++warnings; }
            NSLog(@"BoardProbe duration warning elapsed=%.3f count=%lu", monotonicSeconds() - start,
                (unsigned long)warnings);
        }];
        [assertion setInvalidationHandler:^(id invalidated, NSError *failure) {
            (void)invalidated;
            @synchronized (callbackLock) { ++invalidations; }
            NSLog(@"BoardProbe duration invalidated elapsed=%.3f count=%lu error=%@",
                monotonicSeconds() - start, (unsigned long)invalidations, failure);
        }];
        NSError *error = nil;
        BOOL acquired = [assertion acquireWithError:&error];
        NSLog(@"BoardProbe duration acquired=%d error=%@", acquired, error);
        dispatch_async(dispatch_get_main_queue(), ^{
            owner.deadlineAssertion = acquired ? assertion : nil;
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            @synchronized (callbackLock) {
                NSLog(@"BoardProbe duration result acquired=%d warnings=%lu invalidations=%lu",
                    acquired, (unsigned long)warnings, (unsigned long)invalidations);
                owner.status.text = [NSString stringWithFormat:@"原生到期：预警 %lu，失效 %lu",
                    (unsigned long)warnings, (unsigned long)invalidations];
            }
            [assertion invalidate];
            owner.deadlineAssertion = nil;
            owner.nativeRunning = NO;
        });
    });
}
- (void)runCPU {
    if (self.cpuRunning) return;
    self.cpuRunning = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        sampleCPU(@"baseline");
        id limitation = [NSClassFromString(@"RBSCPUMaximumUsageLimitation") limitationForRole:4
            withPercentage:20 duration:0.1 violationPolicy:0];
        id assertion = assertionFor(@"BoardProbe CPU20", @[limitation]);
        NSError *error = nil;
        BOOL acquired = [assertion acquireWithError:&error];
        NSLog(@"BoardProbe cpu acquired=%d error=%@", acquired, error);
        if (acquired) {
            sampleCPU(@"limit20");
            error = nil;
            BOOL revoked = [assertion invalidateSyncWithError:&error];
            NSLog(@"BoardProbe cpu revoked=%d error=%@", revoked, error);
            if (revoked) sampleCPU(@"restored");
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.cpuRunning = NO;
            self.status.text = acquired ? @"CPU 对比完成，查看日志" : @"CPU 上限申请失败，查看日志";
        });
    });
}
- (void)stopControl {
    self.controlManager.delegate = nil;
    [self.controlManager stopUpdatingLocation];
    self.controlManager = nil;
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    if (manager != self.manager) {
        if (manager == self.controlManager) {
            NSLog(@"BoardProbe control first-update pid=%d manager=%p", getpid(), (__bridge void *)manager);
            [self stopControl];
        }
        return;
    }
    ++self.locationCallbackCount;
    self.updates += locations.count;
    if (self.locationCallbackCount == 1 || self.awaitingLocationAfterStart) {
        [self logLocation:@"first-update"];
        self.awaitingLocationAfterStart = NO;
    }
    self.status.text = [NSString stringWithFormat:@"位置回调 %lu", (unsigned long)self.updates];
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    if (manager != self.manager) {
        NSLog(@"BoardProbe control failed pid=%d manager=%p code=%ld", getpid(),
            (__bridge void *)manager, (long)error.code);
        return;
    }
    [self logLocation:@"failed"];
    NSLog(@"BoardProbe location failure pid=%d scene=%@ manager=%p domain=%@ code=%ld",
        getpid(), self.locationScene, (__bridge void *)self.manager, error.domain, (long)error.code);
}
- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager {
    NSLog(@"BoardProbe authorization=%d manager=%p", manager.authorizationStatus, (__bridge void *)manager);
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    (void)scene;
    [self stopControl];
    [self.manager stopUpdatingLocation];
    self.locationSubscribed = NO;
    [self logLocation:@"disconnect"];
    if (self.observingLocationStarted) {
        self.observingLocationStarted = NO;
        notify_cancel(self.locationStartedToken);
    }
    self.manager.delegate = nil;
    [self endTask];
    [self.deadlineAssertion invalidate];
    self.deadlineAssertion = nil;
}
- (void)dealloc {
    if (_observingLocationStarted) notify_cancel(_locationStartedToken);
}
@end

@interface ProbeDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation ProbeDelegate
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        mainWall = monotonicSeconds();
        mainCPU = cpuSeconds();
        dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW);
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeDelegate.class));
    }
}
