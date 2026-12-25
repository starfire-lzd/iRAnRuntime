// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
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

@interface ProbeTextField : UITextField
@property(nonatomic) NSUInteger tapCount;
@property(nonatomic) NSUInteger passwordChanges;
@property(nonatomic) NSUInteger passwordEmptyChanges;
@property(nonatomic) BOOL passwordEmptyPending;
@property(nonatomic) NSUInteger passwordRecoveries;
@end
@implementation ProbeTextField
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.tapCount++;
    NSLog(@"TextProbe tap field=%@ count=%lu focusedBefore=%d", self.placeholder,
        (unsigned long)self.tapCount, self.isFirstResponder);
    [super touchesBegan:touches withEvent:event];
}
@end

@interface ProbeWebObserver : NSObject <WKScriptMessageHandler>
@end
@implementation ProbeWebObserver
- (void)userContentController:(__unused WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    NSDictionary *body = message.body;
    NSLog(@"TextProbe web event=%@ target=%@ length=%@ start=%@ end=%@", body[@"event"],
        body[@"target"], body[@"length"], body[@"start"], body[@"end"]);
}
@end

@interface ProbeSceneDelegate : UIResponder <UIWindowSceneDelegate, UITextFieldDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) UILabel *validation;
@property(nonatomic, strong) UITextField *first;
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
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:root.view.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root.view addSubview:scroll];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:22],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-22],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-44],
    ]];
    UILabel *header = [UILabel new];
    header.text = @"UIKit · no Runtime library";
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if (strstr(_dyld_get_image_name(i), "/libRuntime")) header.text = @"Runtime library loaded";
    [stack addArrangedSubview:header];
    NSLog(@"TextProbe scene=%@ %@", session.persistentIdentifier, header.text);
    for (NSString *name in @[@"First", @"Second", @"Password"]) {
        UITextField *field = [ProbeTextField new];
        field.placeholder = name;
        field.borderStyle = UITextBorderStyleRoundedRect;
        field.delegate = self;
        field.secureTextEntry = [name hasPrefix:@"Password"];
        field.returnKeyType = [name isEqual:@"First"] ? UIReturnKeySearch : UIReturnKeyDone;
        [stack addArrangedSubview:field];
        if ([name isEqual:@"First"]) self.first = field;
    }
    UIButton *pairedPassword = [UIButton buttonWithType:UIButtonTypeSystem];
    [pairedPassword setTitle:@"Add second password field (paired test)" forState:UIControlStateNormal];
    [pairedPassword addTarget:self action:@selector(addPassword:) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:pairedPassword];
    self.validation = [UILabel new];
    self.validation.numberOfLines = 0;
    self.validation.text = @"Password validation: not edited";
    [stack addArrangedSubview:self.validation];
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
    UIButton *prepareSelection = [UIButton buttonWithType:UIButtonTypeSystem];
    [prepareSelection setTitle:@"Prepare First: a😀b, select emoji" forState:UIControlStateNormal];
    [prepareSelection addTarget:self action:@selector(prepareSelection) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:prepareSelection];
    UIButton *openWeb = [UIButton buttonWithType:UIButtonTypeSystem];
    [openWeb setTitle:@"Open Web editing sample" forState:UIControlStateNormal];
    [openWeb addTarget:self action:@selector(openWeb:) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:openWeb];
    for (NSString *name in @[UITextFieldTextDidBeginEditingNotification, UITextFieldTextDidChangeNotification,
            UITextFieldTextDidEndEditingNotification, UITextViewTextDidBeginEditingNotification,
            UITextViewTextDidChangeNotification, UITextViewTextDidEndEditingNotification])
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(change:) name:name object:nil];
    [self.window makeKeyAndVisible];
}
- (void)addPassword:(UIButton *)button {
    button.enabled = NO;
    UIStackView *stack = (UIStackView *)button.superview;
    ProbeTextField *field = [ProbeTextField new];
    field.placeholder = @"Password 2";
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.delegate = self;
    field.secureTextEntry = YES;
    field.returnKeyType = UIReturnKeyDone;
    NSUInteger index = [stack.arrangedSubviews indexOfObject:button];
    [stack insertArrangedSubview:field atIndex:index];
    NSLog(@"TextProbe paired password field added");
}
- (void)prepareSelection {
    self.first.text = @"a😀b";
    [self.first becomeFirstResponder];
    UITextPosition *start = [self.first positionFromPosition:self.first.beginningOfDocument offset:1];
    UITextPosition *end = [self.first positionFromPosition:self.first.beginningOfDocument offset:3];
    self.first.selectedTextRange = [self.first textRangeFromPosition:start toPosition:end];
    UITextRange *selected = self.first.selectedTextRange;
    NSLog(@"TextProbe prepared First length=%lu selection=%ld…%ld; awaiting IME replacement",
        (unsigned long)self.first.text.length,
        (long)[self.first offsetFromPosition:self.first.beginningOfDocument toPosition:selected.start],
        (long)[self.first offsetFromPosition:self.first.beginningOfDocument toPosition:selected.end]);
}
- (void)openWeb:(UIButton *)button {
    button.enabled = NO;
    UIStackView *stack = (UIStackView *)button.superview;
    WKUserContentController *content = [WKUserContentController new];
    [content addScriptMessageHandler:[ProbeWebObserver new] name:@"probe"];
    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.userContentController = content;
    WKWebView *web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    [web.heightAnchor constraintEqualToConstant:320].active = YES;
    [stack addArrangedSubview:web];
    NSString *online = NSProcessInfo.processInfo.environment[@"TEXT_PROBE_WEB_URL"];
    if (online.length) {
        [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:online]]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [web evaluateJavaScript:@"[location.href, document.title, document.body.innerText]"
                completionHandler:^(id value, NSError *error) { NSLog(@"TextProbe HTTPS result=%@ error=%@", value, error); }];
        });
        return;
    }
    [web loadHTMLString:@"<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'>"
        "<style>body{font:16px sans-serif}input,textarea,[contenteditable]{box-sizing:border-box;width:100%;margin:8px 0;padding:8px;border:1px solid #888}</style>"
        "<label>Web input<input id='web-input' placeholder='Tap to edit'></label>"
        "<label>Web multiline<textarea id='web-multi' rows='2'></textarea></label>"
        "<div id='web-rich' contenteditable='true' role='textbox' aria-label='Web rich text'>Select and replace this text</div>"
        "<script>const ids=['web-input','web-multi','web-rich'];"
        "function report(type,e){if(!e||!ids.includes(e.id))return;"
        "let start=e.selectionStart,end=e.selectionEnd;"
        "if(e.isContentEditable){const s=getSelection();start=end=-1;"
        "if(s.rangeCount&&e.contains(s.anchorNode)&&e.contains(s.focusNode)){"
        "const a=document.createRange();a.selectNodeContents(e);a.setEnd(s.anchorNode,s.anchorOffset);start=a.toString().length;"
        "const b=document.createRange();b.selectNodeContents(e);b.setEnd(s.focusNode,s.focusOffset);end=b.toString().length;}}"
        "window.webkit.messageHandlers.probe.postMessage({event:type,target:e.id,length:(e.isContentEditable?e.textContent:e.value).length,start:start,end:end});}"
        "for(const type of ['pointerdown','focusin','focusout','input','select'])document.addEventListener(type,e=>report(type,e.target));"
        "document.addEventListener('selectionchange',()=>report('selectionchange',document.activeElement));</script>" baseURL:nil];
}
- (void)change:(NSNotification *)notification {
    UIView<UITextInput> *field = notification.object;
    if (field.window != self.window || (![field isKindOfClass:ProbeTextField.class] &&
            ![field isKindOfClass:UITextView.class])) return;
    ProbeTextField *password = [field isKindOfClass:ProbeTextField.class] && field.secureTextEntry ? (ProbeTextField *)field : nil;
    if (password && ([notification.name isEqual:UITextFieldTextDidBeginEditingNotification]
            || [notification.name isEqual:UITextFieldTextDidEndEditingNotification]))
        password.passwordEmptyPending = NO;
    if ([notification.name isEqual:UITextFieldTextDidBeginEditingNotification])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ reportClient(field.window.windowScene); });
    UITextRange *range = field.selectedTextRange;
    NSInteger start = range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.start] : -1;
    NSInteger end = range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.end] : -1;
    NSString *name = [field isKindOfClass:UITextField.class] ? ((UITextField *)field).placeholder : @"Multi";
    if (password && [notification.name isEqual:UITextFieldTextDidChangeNotification]) {
        NSUInteger length = [(UITextField *)field text].length;
        password.passwordChanges++;
        if (length == 0) {
            password.passwordEmptyChanges++;
            password.passwordEmptyPending = YES;
        } else if (password.passwordEmptyPending) {
            password.passwordRecoveries++;
            password.passwordEmptyPending = NO;
        }
        self.validation.text = [NSString stringWithFormat:@"%@ %@ · length=%lu changes=%lu empty=%lu recovered=%lu",
            name, length ? @"PASS (nonempty)" : @"FAIL (empty)", (unsigned long)length,
            (unsigned long)password.passwordChanges, (unsigned long)password.passwordEmptyChanges,
            (unsigned long)password.passwordRecoveries];
        NSLog(@"TextProbe validation %@", self.validation.text);
    }
    self.status.text = [NSString stringWithFormat:@"%@ · %ld…%ld", name, (long)start, (long)end];
    NSLog(@"TextProbe %@ %@ expected=%d", notification.name, self.status.text,
        !field.secureTextEntry && [[(UITextField *)field text] isEqual:@"Hello AndroidRuntime"]);
}
- (void)textFieldDidBeginEditing:(UITextField *)field {
    NSLog(@"TextProbe focus field=%@ taps=%lu", field.placeholder,
        (unsigned long)((ProbeTextField *)field).tapCount);
}
- (void)textFieldDidChangeSelection:(UITextField *)field {
    UITextRange *range = field.selectedTextRange;
    NSLog(@"TextProbe selection field=%@ start=%ld end=%ld", field.placeholder,
        (long)(range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.start] : -1),
        (long)(range ? [field offsetFromPosition:field.beginningOfDocument toPosition:range.end] : -1));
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
