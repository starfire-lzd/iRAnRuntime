// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>

// Observe the existing UIKit client without requesting or creating a session.
@interface NSObject (TextProbeState)
- (id)keyboardStateManager;

- (id)keyboardSceneDelegate;
- (id)responder;
- (BOOL)automaticAppearanceEnabled;
- (BOOL)hasActiveKeyboardResponder;
- (BOOL)keyboardVisible;
- (id)inputDelegate;
- (BOOL)isRTIClient;
- (id)currentSessionIdentifier;
- (BOOL)applicationStateIsActiveForRTI;
+ (BOOL)inputUIOOP;
+ (NSInteger)serviceRole;
+ (id)activeInstance;
- (id)remoteTextInputPartnerPrivate;
- (id)rtiClient;
- (BOOL)isEnvironmentEnabled;
- (BOOL)inputSystemClientEnabled;
@end

static void reportClient(UIWindowScene *scene) {
    void *flags = dlopen("/usr/lib/system/libsystem_featureflags.dylib", RTLD_NOW);
    bool (*enabled)(const char *, const char *) = flags ? dlsym(flags, "_os_feature_enabled_impl") : NULL;
    if (enabled) NSLog(@"TextProbe flags oneness=%d deferring=%d", enabled("RemoteTextInput", "rti_oneness"),
        enabled("KeyboardArbiter", "DeferringGraph"));
    if (flags) dlclose(flags);
    Class keyboard = NSClassFromString(@"UIKeyboard");
    id impl = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
    id delegate = [scene keyboardSceneDelegate];
    NSLog(@"TextProbe keyboard key=%d delegate=%d auto=%d active=%d visible=%d responder=%@",
        scene != nil, delegate != nil, [delegate automaticAppearanceEnabled],
        [delegate hasActiveKeyboardResponder], [delegate keyboardVisible], NSStringFromClass([[delegate responder] class]));
    id manager = [impl keyboardStateManager];
    id partner = [manager remoteTextInputPartnerPrivate] ?: [impl remoteTextInputPartnerPrivate];
    NSLog(@"TextProbe RTI manager=%d delegate=%@ idiom=%ld", [manager isRTIClient],
        NSStringFromClass([[manager inputDelegate] class]), (long)UIDevice.currentDevice.userInterfaceIdiom);
    id client = [partner rtiClient];
    NSLog(@"TextProbe RTI=%d active=%d session=%@", [impl isRTIClient],
        [partner applicationStateIsActiveForRTI], [partner currentSessionIdentifier]);
    NSLog(@"TextProbe OOP=%d role=%ld partner=%d enabled=%d client=%@ environment=%d",
        [keyboard inputUIOOP], (long)[keyboard serviceRole], partner != nil,
        [partner inputSystemClientEnabled], NSStringFromClass([client class]), [client isEnvironmentEnabled]);
}

@interface ProbeSceneDelegate : UIResponder <UIWindowSceneDelegate, UITextFieldDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UILabel *status;
@end

@implementation ProbeSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(__unused UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.systemBackgroundColor;
    self.window.rootViewController = root;
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.frame = CGRectMake(22, 100, self.window.bounds.size.width - 44, 420);
    stack.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [root.view addSubview:stack];
    UILabel *header = [UILabel new];
    header.text = @"UIKit · no Runtime library";
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (strstr(_dyld_get_image_name(i), "/libRuntime")) header.text = @"Runtime library loaded";
    [stack addArrangedSubview:header];
    NSLog(@"TextProbe scene=%@ %@", session.persistentIdentifier, header.text);
    for (NSString *name in @[@"First", @"Second", @"Password"]) {
        UITextField *field = [UITextField new];
        field.placeholder = name;
        field.borderStyle = UITextBorderStyleRoundedRect;
        field.delegate = self;
        field.secureTextEntry = [name isEqual:@"Password"];
        field.returnKeyType = [name isEqual:@"First"] ? UIReturnKeySearch : UIReturnKeyDone;
        [stack addArrangedSubview:field];
    }
    UITextView *multi = [UITextView new];
    multi.backgroundColor = UIColor.secondarySystemBackgroundColor;
    multi.font = [UIFont systemFontOfSize:18];
    [multi.heightAnchor constraintEqualToConstant:96].active = YES;
    [stack addArrangedSubview:multi];
    self.status = [UILabel new];
    self.status.numberOfLines = 2;
    [stack addArrangedSubview:self.status];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"End editing" forState:UIControlStateNormal];
    [done addTarget:self action:@selector(endEditing) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:done];
    for (NSString *name in @[UITextFieldTextDidBeginEditingNotification, UITextFieldTextDidChangeNotification,
            UITextFieldTextDidEndEditingNotification, UITextViewTextDidBeginEditingNotification,
            UITextViewTextDidChangeNotification, UITextViewTextDidEndEditingNotification])
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(change:) name:name object:nil];
    [self.window makeKeyAndVisible];
}
- (void)change:(NSNotification *)notification {
    UIView<UITextInput> *field = notification.object;
    if (field.window != self.window) return;
    if ([notification.name isEqual:UITextFieldTextDidBeginEditingNotification])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ reportClient(field.window.windowScene); });
    UITextRange *range = field.selectedTextRange;
    NSInteger start = range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.start] : -1;
    NSInteger end = range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.end] : -1;
    NSString *name = [field isKindOfClass:UITextField.class] ? ((UITextField *)field).placeholder : @"Multi";
    self.status.text = [NSString stringWithFormat:@"%@ · %ld…%ld", name, (long)start, (long)end];
    NSLog(@"TextProbe %@ %@ expected=%d", notification.name, self.status.text,
        !field.secureTextEntry && [[(UITextField *)field text] isEqual:@"Hello AndroidRuntime"]);
}
- (BOOL)textFieldShouldReturn:(UITextField *)field { return [field resignFirstResponder]; }
- (void)endEditing { [self.window endEditing:YES]; }
@end
@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class)); }
}
