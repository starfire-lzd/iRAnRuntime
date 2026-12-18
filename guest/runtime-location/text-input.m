// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdio.h>

static UIResponder *inputResponder;
// Accessed only on the main run loop, including connection setup and teardown.
static int focusSocket = -1;
static int lastFocusState = -1;
static UIResponder *lastFocusResponder;
static BOOL focusUpdatePending;

static UIResponder *findInputResponder(UIView *view) {
    if (view.isFirstResponder && [view conformsToProtocol:@protocol(UIKeyInput)]) return view;
    for (UIView *child in view.subviews) {
        UIResponder *responder = findInputResponder(child);
        if (responder) return responder;
    }
    return nil;
}

static void notifyFocus(void) {
    inputResponder = nil;
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        inputResponder = findInputResponder(window);
        if (inputResponder) break;
    }
    int focused = [inputResponder conformsToProtocol:@protocol(UIKeyInput)] ? 1 : 0;
    if (focusSocket >= 0 && (focused != lastFocusState || (focused && inputResponder != lastFocusResponder))) {
        uint32_t state[5] = {0x46494449, (uint32_t)focused, 0, 0, 0};
        if (send(focusSocket, state, sizeof state, 0) == sizeof state) {
            lastFocusState = focused;
            lastFocusResponder = inputResponder;
        }
    }
}

static void scheduleFocusUpdate(void) {
    if (focusUpdatePending) return;
    focusUpdatePending = YES;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        focusUpdatePending = NO;
        notifyFocus();
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
@interface UIResponder (RuntimeTextInput)
- (BOOL)runtime_becomeFirstResponder;
- (BOOL)runtime_resignFirstResponder;
@end
@implementation UIResponder (RuntimeTextInput)
- (BOOL)runtime_becomeFirstResponder {
    if ([self conformsToProtocol:@protocol(UIKeyInput)] &&
            [self respondsToSelector:@selector(setInputView:)]) {
        UIView *keyboard = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 0, 0)];
        [(UITextField *)self setInputView:keyboard];
        [keyboard release];
    }
    BOOL accepted = [self runtime_becomeFirstResponder];
    if (accepted) scheduleFocusUpdate();
    return accepted;
}
- (BOOL)runtime_resignFirstResponder {
    BOOL accepted = [self runtime_resignFirstResponder];
    if (accepted) scheduleFocusUpdate();
    return accepted;
}
@end

static UIViewController *frontController(UIViewController *controller) {
    if (controller.presentedViewController)
        return frontController(controller.presentedViewController);
    if ([controller isKindOfClass:[UINavigationController class]])
        return frontController([(UINavigationController *)controller visibleViewController]);
    if ([controller isKindOfClass:[UITabBarController class]])
        return frontController([(UITabBarController *)controller selectedViewController]);
    return controller;
}

@protocol RuntimeBackNavigation
- (BOOL)canGoBack;
- (void)hardwareBack;
@end

static BOOL backInView(UIView *view) {
    if (view.hidden || view.alpha == 0) return NO;
    for (UIView *child in view.subviews.reverseObjectEnumerator)
        if (backInView(child)) return YES;
    if ([view respondsToSelector:@selector(canGoBack)] &&
            [view respondsToSelector:@selector(hardwareBack)]) {
        CGPoint center = CGPointMake(view.bounds.origin.x + view.bounds.size.width / 2,
                                     view.bounds.origin.y + view.bounds.size.height / 2);
        UIView *hit = [view.window hitTest:[view convertPoint:center toView:view.window] withEvent:nil];
        if (![hit isDescendantOfView:view]) return NO;
        id<RuntimeBackNavigation> navigation = (id)view;
        if ([navigation canGoBack]) {
            [navigation hardwareBack];
            return YES;
        }
    }
    return NO;
}

static BOOL navigateBack(void) {
    UIApplication *app = [UIApplication sharedApplication];
    notifyFocus();
    if (inputResponder) {
        [inputResponder resignFirstResponder];
        notifyFocus();
        return YES;
    }
    NSArray<UIWindow *> *windows = [app.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *left, UIWindow *right) {
        if (left.windowLevel < right.windowLevel) return NSOrderedAscending;
        if (left.windowLevel > right.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    for (UIWindow *window in windows.reverseObjectEnumerator) {
        if (window.hidden || window.alpha == 0 || !window.rootViewController) continue;
        if (backInView(window)) return YES;
        UIViewController *top = frontController(window.rootViewController);
        UINavigationController *navigation = top.navigationController;
        if (navigation.viewControllers.count > 1) {
            [navigation popViewControllerAnimated:YES];
            return YES;
        }
        UIViewController *presented = top;
        while (presented.parentViewController) presented = presented.parentViewController;
        if (presented.presentingViewController) {
            [presented dismissViewControllerAnimated:YES completion:nil];
            return YES;
        }
        UITabBarController *tabs = top.tabBarController;
        if (tabs && tabs.selectedIndex != 0) {
            tabs.selectedIndex = 0;
            return YES;
        }
    }
    return NO;
}

static BOOL readBytes(int fd, void *buffer, size_t size) {
    char *p = buffer;
    while (size) {
        ssize_t n = read(fd, p, size);
        if (n <= 0) return NO;
        p += n;
        size -= (size_t)n;
    }
    return YES;
}

// Android owns keyboard controls and dictation. The guest keyboard dock is unused.
static void updateGuestKeyboardDock(id self, SEL selector, id action) {
    (void)self;
    (void)selector;
    (void)action;
}

__attribute__((constructor)) static void startTextInput(void) {
    const char *portValue = getenv("IOSRUNTIME_PANEL_PORT");
    int port = portValue ? atoi(portValue) : 0;
    if (port <= 0) return;
    Method dock = class_getInstanceMethod(NSClassFromString(@"UISystemKeyboardDockController"),
        NSSelectorFromString(@"updateDockItemsVisibilityWithCustomDictationAction:"));
    if (dock) method_setImplementation(dock, (IMP)updateGuestKeyboardDock);
    method_exchangeImplementations(class_getInstanceMethod([UIResponder class], @selector(becomeFirstResponder)),
        class_getInstanceMethod([UIResponder class], @selector(runtime_becomeFirstResponder)));
    method_exchangeImplementations(class_getInstanceMethod([UIResponder class], @selector(resignFirstResponder)),
        class_getInstanceMethod([UIResponder class], @selector(runtime_resignFirstResponder)));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            int noSignal = 1;
            if (fd >= 0) setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof noSignal);
            struct sockaddr_in address = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            if (fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof address) == 0) {
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                    focusSocket = fd;
                    lastFocusState = -1;
                    notifyFocus();
                });
                CFRunLoopWakeUp(CFRunLoopGetMain());
                uint32_t header[4];
                while (readBytes(fd, header, sizeof header)) {
                    if (header[0] == 0x42464449) {
                        size_t remaining = (size_t)header[1] * header[2] * 4;
                        char discard[4096];
                        while (remaining) {
                            size_t count = MIN(remaining, sizeof discard);
                            if (!readBytes(fd, discard, count)) break;
                            remaining -= count;
                        }
                        if (remaining) break;
                        continue;
                    }
                    if (header[0] == 0x4b424449) {
                        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                            uint32_t reply[5] = {0x52424449, navigateBack(), 0, 0, 0};
                            if (focusSocket == fd) send(fd, reply, sizeof reply, 0);
                        });
                        CFRunLoopWakeUp(CFRunLoopGetMain());
                        continue;
                    }
                    if (header[0] != 0x58544449) continue;
                    uint32_t length = header[1];
                    if (length > 1024 * 1024) break;
                    NSMutableData *data = [NSMutableData dataWithLength:length];
                    if (!readBytes(fd, data.mutableBytes, length)) break;
                    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    if (!text) break;
                    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                        notifyFocus();
                        UIResponder *responder = inputResponder;
                        if ([responder conformsToProtocol:@protocol(UIKeyInput)]) {
                            id<UIKeyInput> target = (id<UIKeyInput>)responder;
                            if (length == 0) [target deleteBackward];
                            else [target insertText:text];
                        }
                    });
                    CFRunLoopWakeUp(CFRunLoopGetMain());
                    [text release];
                }
                CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
                    if (focusSocket == fd) {
                        focusSocket = -1;
                        lastFocusState = -1;
                    }
                });
                CFRunLoopWakeUp(CFRunLoopGetMain());
            }
            if (fd >= 0) close(fd);
            sleep(1);
        }
    });
}
