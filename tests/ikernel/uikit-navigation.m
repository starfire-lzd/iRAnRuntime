// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>

static void LogNavigation(NSString *event, UIScene *scene, UIWindow *window, UINavigationController *navigation) {
    NSLog(@"NavigationProbe event=%@ session=%@ scene=%p window=%p nav=%p depth=%lu top=%@",
          event, scene.session.persistentIdentifier ?: @"none", scene, window, navigation,
          (unsigned long)navigation.viewControllers.count, navigation.topViewController.title ?: @"none");
}

@interface Page : UIViewController
@end
@implementation Page
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.frame = CGRectInset(self.view.bounds, 20, 150);
    stack.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:stack];
    UILabel *status = [UILabel new];
    status.text = @"No Runtime injection";
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        if (strstr(_dyld_get_image_name(i), "/libRuntime")) status.text = @"Runtime library loaded";
    }
#ifdef CATALOG_PROBE
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/first-version"];
    NSString *first = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!first) [version writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    status.text = [NSString stringWithFormat:@"Version %@ / first %@", version, first ?: version];
#endif
    [stack addArrangedSubview:status];
    for (NSString *name in @[@"Push", @"Present", @"Escape", @"Locked"]) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:name forState:UIControlStateNormal];
        [button addTarget:self action:@selector(action:) forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    LogNavigation(@"pageDidAppear", self.view.window.windowScene, self.view.window, self.navigationController);
}
- (void)action:(UIButton *)sender {
    if ([sender.currentTitle isEqual:@"Escape"]) {
        BOOL handled = [self accessibilityPerformEscape];
        [sender setTitle:handled ? @"Handled" : @"Unhandled" forState:UIControlStateNormal];
        sender.enabled = NO;
        return;
    }
    Page *next = [Page new];
    next.title = sender.currentTitle;
    if ([next.title isEqual:@"Push"]) {
        [self.navigationController pushViewController:next animated:YES];
        LogNavigation(@"push", self.view.window.windowScene, self.view.window, self.navigationController);
    }
    else {
        UINavigationController *sheet = [[UINavigationController alloc] initWithRootViewController:next];
        if ([next.title isEqual:@"Locked"]) {
            sheet.modalInPresentation = YES;
            next.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
                initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:next action:@selector(close)];
        }
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface ProbeSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation ProbeSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(__unused UISceneConnectionOptions *)options {
    LogNavigation(@"willConnect", scene, self.window, (UINavigationController *)self.window.rootViewController);
    NSLog(@"NavigationProbe connectSession=%@ delegate=%p", session.persistentIdentifier, self);
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    Page *root = [Page new];
    root.title = @"Root";
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:root];
    [self.window makeKeyAndVisible];
    LogNavigation(@"connected", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    LogNavigation(@"didBecomeActive", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
- (void)sceneWillResignActive:(UIScene *)scene {
    LogNavigation(@"willResignActive", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
- (void)sceneWillEnterForeground:(UIScene *)scene {
    LogNavigation(@"willEnterForeground", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
- (void)sceneDidEnterBackground:(UIScene *)scene {
    LogNavigation(@"didEnterBackground", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
- (void)sceneDidDisconnect:(UIScene *)scene {
    LogNavigation(@"didDisconnect", scene, self.window, (UINavigationController *)self.window.rootViewController);
}
@end
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
