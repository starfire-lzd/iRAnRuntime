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

static const char *const kRuntimeTouchPath = "/private/var/tmp/runtime-panel-touch";
static const char *const kRuntimeForegroundPath = "/private/var/tmp/runtime-foreground-bundle";
static UIEvent *gEvent;
static UITouch *gTouch;
static uint64_t gOffset;
static dispatch_source_t gTimer;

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
    NSString *foreground = [NSString stringWithContentsOfFile:@(kRuntimeForegroundPath)
                                                     encoding:NSUTF8StringEncoding error:nil];
    foreground = [foreground stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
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
    if (![bundle isEqualToString:@"com.autonavi.amap"]) return;
    struct stat st;
    if (stat(kRuntimeTouchPath, &st) == 0 && st.st_size > 0)
        gOffset = (uint64_t)st.st_size;
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 16 * NSEC_PER_MSEC, 4 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(gTimer, ^{
        int fd = open(kRuntimeTouchPath, O_RDONLY);
        if (fd < 0) return;
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_size <= 0) { close(fd); return; }
        if ((uint64_t)st.st_size < gOffset) gOffset = 0;
        while (gOffset + 16 <= (uint64_t)st.st_size) {
            struct __attribute__((packed)) { uint32_t finger, phase; float x, y; } record;
            ssize_t got = pread(fd, &record, sizeof record, (off_t)gOffset);
            if (got != (ssize_t)sizeof record) break;
            gOffset += sizeof record;
            if (record.finger < 5 && record.phase <= 3)
                injectTouch(record.phase, record.finger, record.x, record.y);
        }
        close(fd);
    });
    dispatch_resume(gTimer);
    report([NSString stringWithFormat:@"loaded bundle=%@", bundle]);
}
