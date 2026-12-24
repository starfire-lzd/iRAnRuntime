// SPDX-License-Identifier: GPL-3.0-or-later
// Injects host panel touches into a CarPlay foreground application process.
// The CarPlay desktop dylib keeps handling the dock region (first 10% of width).
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <dlfcn.h>
#include "../runtime-panel-input/panel-input.h"

@interface UIApplication (RuntimeTouch)
- (UIEvent *)_touchesEventForWindow:(UIWindow *)window;
@end
@interface UIEvent (RuntimeTouch)
- (void)_setTimestamp:(NSTimeInterval)time;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_removeTouch:(UITouch *)touch;
@end
@interface UITouch (RuntimeTouch)
- (void)setWindow:(UIWindow *)window;
- (void)setView:(UIView *)view;
- (void)setPhase:(UITouchPhase)phase;
- (void)setTapCount:(NSUInteger)count;
- (void)setTimestamp:(NSTimeInterval)time;
- (void)setInitialTouchTimestamp:(NSTimeInterval)time;
- (void)_setLocationInWindow:(CGPoint)location resetPrevious:(BOOL)reset;
- (void)_setPathIndex:(NSInteger)index;
- (void)_setPathIdentity:(unsigned char)identity;
- (void)_setIsFirstTouchForView:(BOOL)first;
@end

static UIEvent *gEvent;
static UITouch *gTouch;

static void report(NSString *message) {
    fprintf(stderr, "[CarPlayTouch] %s\n", message.UTF8String);
}

static UIWindow *currentWindow(UIApplication *app) {
    UIWindow *(*carplayWindow)(void) = (UIWindow *(*)(void))dlsym(RTLD_DEFAULT, "RuntimeCarPlayCurrentWindow");
    if (carplayWindow) {
        UIWindow *window = carplayWindow();
        if (window && !window.hidden && window.alpha > 0.01) return window;
    }
    UIWindow *fallback = nil;
    UIWindow *templateWindow = nil;
    NSArray<UIWindow *> *allWindows = ((id (*)(id, SEL))objc_msgSend)(app, @selector(windows));
    for (UIWindow *window in allWindows) {
        if (window.hidden || window.alpha <= 0.01) continue;
        NSString *sceneClass = NSStringFromClass(window.windowScene.class);
        NSString *windowClass = NSStringFromClass(window.class);
        NSString *rootClass = NSStringFromClass(window.rootViewController.class);
        if ([sceneClass rangeOfString:@"TemplateApplicationScene"].location != NSNotFound ||
            [windowClass isEqualToString:@"CPWindow"] ||
            [rootClass rangeOfString:@"WINCarPlay"].location != NSNotFound)
            templateWindow = window;
        if (!fallback || window.windowLevel < fallback.windowLevel) fallback = window;
    }
    if (templateWindow) return templateWindow;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (!window.hidden && window.alpha > 0.01 && window.isKeyWindow) return window;
        }
    }
    return fallback;
}

static void injectTouch(uint32_t phase, uint32_t finger, float nx, float ny) {
    if (CFRunLoopGetCurrent() != CFRunLoopGetMain()) return;
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
    NSString *foreground = runtimePanelForeground;
    if (!foreground.length || ![foreground isEqualToString:bundle]) return;
    if (nx < 0.1f) return;

    UIApplication *app = UIApplication.sharedApplication;
    UIWindow *window = currentWindow(app);
    if (!window) return;
    NSTimeInterval time = CACurrentMediaTime();
    CGRect bounds = window.bounds;
    CGPoint point = CGPointMake(bounds.origin.x + nx * bounds.size.width,
                                bounds.origin.y + ny * bounds.size.height);
    if (phase == 0) {
        if (gTouch) {
            [gEvent _setTimestamp:time];
            [gTouch setTimestamp:time];
            [gTouch setPhase:UITouchPhaseCancelled];
            [app sendEvent:gEvent];
            [gEvent _removeTouch:gTouch];
            gTouch = nil;
            gEvent = nil;
        }
        UIEvent *packet = [app _touchesEventForWindow:window];
        if (!packet) {
            NSArray<UIWindow *> *allWindows = ((id (*)(id, SEL))objc_msgSend)(app, @selector(windows));
            for (UIWindow *candidate in allWindows) {
                packet = [app _touchesEventForWindow:candidate];
                if (packet) break;
            }
        }
        if (!packet) {
            report(@"touch.event-unavailable");
            return;
        }
        [packet _setTimestamp:time];
        UIView *view = [window hitTest:point withEvent:packet];
        if (!view || view.userInteractionEnabled == NO) return;
        UITouch *touch = [[UITouch alloc] init];
        [touch setPhase:UITouchPhaseBegan];
        [touch setInitialTouchTimestamp:time];
        [touch setTimestamp:time];
        [touch setTapCount:1];
        [touch setWindow:window];
        [touch setView:view];
        [touch _setLocationInWindow:point resetPrevious:YES];
        [touch _setPathIndex:(NSInteger)finger + 1];
        [touch _setPathIdentity:(unsigned char)(finger + 1)];
        [touch _setIsFirstTouchForView:YES];
        gEvent = packet;
        gTouch = touch;
        [packet _addTouch:touch forDelayedDelivery:NO];
        [app sendEvent:packet];
        report([NSString stringWithFormat:@"touch.down bundle=%@ window=%@ scene=%@ view=%@ p=%.0f,%.0f", bundle,
                NSStringFromClass(window.class), NSStringFromClass(window.windowScene.class),
                NSStringFromClass(view.class), point.x, point.y]);
    } else if (phase == 1) {
        if (!gTouch || !gEvent) return;
        [gEvent _setTimestamp:time];
        [gTouch _setLocationInWindow:point resetPrevious:NO];
        [gTouch setTimestamp:time];
        [gTouch setPhase:UITouchPhaseMoved];
        [app sendEvent:gEvent];
    } else if (phase == 2 || phase == 3) {
        if (!gTouch || !gEvent) return;
        [gEvent _setTimestamp:time];
        [gTouch _setLocationInWindow:point resetPrevious:NO];
        [gTouch setTimestamp:time];
        [gTouch setPhase:phase == 3 ? UITouchPhaseCancelled : UITouchPhaseEnded];
        [app sendEvent:gEvent];
        [gEvent _removeTouch:gTouch];
        gTouch = nil;
        gEvent = nil;
    }
}

__attribute__((constructor)) static void startTouchBridge(void) {
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
    NSDictionary *manifest = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
    NSDictionary *configurations = manifest[@"UISceneConfigurations"];
    BOOL supportsCarPlay = NO;
    for (NSString *role in configurations) {
        if ([role hasPrefix:@"CPTemplateApplication"] && [configurations[role] isKindOfClass:NSArray.class] &&
            [configurations[role] count]) supportsCarPlay = YES;
    }
    if (!supportsCarPlay) return;
    runtimePanelStart(^(uint32_t phase, uint32_t finger, float x, float y) {
        injectTouch(phase, finger, x, y);
    }, ^{
        if (gTouch && gEvent) {
            [gTouch setPhase:UITouchPhaseCancelled];
            [UIApplication.sharedApplication sendEvent:gEvent];
            [gEvent _removeTouch:gTouch];
        }
        gTouch = nil;
        gEvent = nil;
    });
    report([NSString stringWithFormat:@"loaded bundle=%@", bundle]);
}
