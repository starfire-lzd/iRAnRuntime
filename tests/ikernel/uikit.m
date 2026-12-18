// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import "../../guest/runtime-manager/running-board.h"
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/CALayer.h>
#import <xpc/xpc.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static BOOL connected, activated;
static __weak UIWindow *probeWindow;
static NSUInteger drawCount, sequenceCount;
static BOOL externalSceneHost;
static xpc_connection_t sceneHost;
static uint32_t reportedContext;
static BOOL acknowledgedContext;
static __weak UIApplication *externalSceneApplication;
static xpc_object_t encodedSceneEndpoint;

static const char *const frameColors[] = {"red", "green", "blue"};
static const unsigned frameRGB[][3] = {{220, 50, 47}, {37, 171, 80}, {40, 109, 224}};
static BOOL offscreenCapture;
static NSUInteger captureCount;
static uint16_t bridgePort;
static dispatch_queue_t bridgeQueue;
static dispatch_semaphore_t bridgeSlots;
// Accessed on bridgeQueue until finishBridge drains it.
static int bridgeFD = -1;
static uint32_t bridgeDelivered;
static BOOL bridgeFailed;
static const NSUInteger frameColorCount = sizeof frameColors / sizeof frameColors[0];

static void probeLog(const char *format, ...) {
    char line[512];
    va_list args;
    va_start(args, format);
    int size = vsnprintf(line, sizeof line, format, args);
    va_end(args);
    if (size <= 0 || size >= (int)sizeof line)
        return;
    const char *home = getenv("HOME");
    char path[1024];
    if (!home || snprintf(path, sizeof path, "%s/UIKitProbe.log", home) >= (int)sizeof path)
        return;
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) {
        write(fd, line, (size_t)size);
        close(fd);
    }
}

#ifdef PROBE_LOCAL_SCENE
extern int RuntimeObserveScenes(void);

void RuntimeWindowLog(const char *text) {
    probeLog("UIKitProbe runtime scene: %s\n", text);
}
#endif

@protocol ProbeContext <NSObject>
@property(nonatomic, readonly) uint32_t contextId;
@property(nonatomic, readonly) uint32_t displayId;
@property(nonatomic, readonly) uint32_t commitId;
@end

@interface CALayer (ProbeContextAccess)
@property(nonatomic, readonly) id<ProbeContext> context;
@end

@protocol ProbeSceneEndpoint <NSObject>
- (instancetype)initWithXPCDictionary:(xpc_object_t)dictionary;
- (BOOL)isNullEndpoint;
@end

@protocol ProbeSceneOptions <NSObject>
@property(nonatomic, copy) NSString *workspaceIdentifier;
@property(nonatomic, strong) id specification;
@end

@interface NSObject (ProbeSceneInterfaces)
+ (id)specification;
- (id)_workspace;
- (id)serviceForEndpoint:(id)endpoint withIdentifier:(NSString *)identifier;
- (void)requestSceneWithOptions:(id)options
                     completion:(void (^)(id scene, NSError *error))completion;
@end

static void requestNativeScene(void) {
    UIApplication *app = externalSceneApplication;
    if (!app || !encodedSceneEndpoint)
        return;
    xpc_object_t encoded = encodedSceneEndpoint;
    encodedSceneEndpoint = nil;
    id<ProbeSceneEndpoint> endpoint =
        [[NSClassFromString(@"BSServiceConnectionEndpoint") alloc] initWithXPCDictionary:encoded];
    id<ProbeSceneOptions> options = [NSClassFromString(@"FBSWorkspaceSceneRequestOptions") new];
    Class specClass = NSClassFromString(@"UIApplicationSceneSpecification");
    id workspace = [app respondsToSelector:@selector(_workspace)] ? [app _workspace] : nil;
    if (!endpoint || endpoint.isNullEndpoint || !options ||
        ![specClass respondsToSelector:@selector(specification)] ||
        ![workspace respondsToSelector:@selector(serviceForEndpoint:withIdentifier:)]) {
        probeLog("UIKitProbe native external workspace endpoint or interface unavailable\n");
        return;
    }
    options.workspaceIdentifier = NSBundle.mainBundle.bundleIdentifier;
    options.specification = [specClass specification];
    id service = [workspace serviceForEndpoint:endpoint withIdentifier:options.workspaceIdentifier];
    if (![service respondsToSelector:@selector(requestSceneWithOptions:completion:)]) {
        probeLog("UIKitProbe native external workspace service unavailable\n");
        return;
    }
    probeLog("UIKitProbe requesting native scene from owned workspace endpoint workspace=%s\n",
             options.workspaceIdentifier.UTF8String);
    [service requestSceneWithOptions:options completion:^(id scene, NSError *error) {
        probeLog("UIKitProbe native external scene completion scene=%s error=%s\n",
                 scene ? NSStringFromClass([scene class]).UTF8String : "(nil)",
                 error ? error.description.UTF8String : "(none)");
    }];
}

static void logContext(UIWindow *window, const char *phase) {
    CALayer *layer = window.layer;
    id<ProbeContext> context = [layer respondsToSelector:@selector(context)] ? layer.context : nil;
    probeLog("UIKitProbe CA context phase=%s present=%d id=%u display=%u commit=%u\n",
             phase, context != nil,
             [context respondsToSelector:@selector(contextId)] ? context.contextId : 0,
             [context respondsToSelector:@selector(displayId)] ? context.displayId : 0,
             [context respondsToSelector:@selector(commitId)] ? context.commitId : 0);
}

static void requestForegroundScene(void) {
    // Same native libxpc entry point used by guest/runtime-xpc.
    typedef xpc_connection_t (*NamedConnection)(const char *, dispatch_queue_t, uint64_t);
    NamedConnection connectNamed = (NamedConnection)dlsym(
        RTLD_DEFAULT, "xpc_connection_create_mach_service");
    const char *bundleID = NSBundle.mainBundle.bundleIdentifier.UTF8String;
    if (connectNamed && bundleID)
        sceneHost = connectNamed(RB_SCENE_SERVICE, dispatch_get_main_queue(), 0);
    if (!sceneHost) {
        probeLog("UIKitProbe external foreground request unavailable\n");
        return;
    }
    xpc_connection_set_event_handler(sceneHost, ^(xpc_object_t event) {
        if (xpc_get_type(event) == XPC_TYPE_ERROR)
            probeLog("UIKitProbe external scene host connection ended\n");
    });
    xpc_connection_resume(sceneHost);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "op", "foreground-request");
    xpc_dictionary_set_string(request, "bundle-id", bundleID);
    dispatch_semaphore_t replied = dispatch_semaphore_create(0);
    probeLog("UIKitProbe external foreground request bundle=%s\n", bundleID);
    xpc_connection_send_message_with_reply(sceneHost, request,
                                          dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                          ^(xpc_object_t reply) {
        if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY) {
            pid_t (*peerPID)(xpc_connection_t) = dlsym(RTLD_DEFAULT, "xpc_connection_get_pid");
            RBRecord app = {.role = RB_APP}, host = {.role = RB_HOST};
            int result = rb_call(RB_QUERY, &app, MACH_PORT_NULL);
            if (!result)
                result = rb_call(RB_QUERY, &host, MACH_PORT_NULL);
            if (result || app.pid != getpid() || app.state != RB_FOREGROUND ||
                app.generation != xpc_dictionary_get_uint64(reply, "app-generation") ||
                !peerPID || host.pid != peerPID(sceneHost)) {
                probeLog("UIKitProbe RuntimeBoard foreground mismatch error=%d app=%d host=%d\n",
                         result, app.pid, host.pid);
                dispatch_semaphore_signal(replied);
                return;
            }
            probeLog("UIKitProbe RuntimeBoard foreground pid=%d generation=%u host=%d\n",
                     app.pid, app.generation, host.pid);
            const char *sceneID = xpc_dictionary_get_string(reply, "scene-id");
            probeLog("UIKitProbe external foreground response scene=%s display=%llu "
                     "size=%.0fx%.0f foreground=%d accepted=%d error=%lld\n",
                     sceneID ? sceneID : "", xpc_dictionary_get_uint64(reply, "display-id"),
                     xpc_dictionary_get_double(reply, "width"), xpc_dictionary_get_double(reply, "height"),
                     xpc_dictionary_get_bool(reply, "foreground"),
                     xpc_dictionary_get_bool(reply, "accepted"), xpc_dictionary_get_int64(reply, "error"));
            xpc_object_t endpoint = xpc_dictionary_get_value(reply, "workspace-endpoint");
            if (endpoint && xpc_get_type(endpoint) == XPC_TYPE_DICTIONARY &&
                xpc_dictionary_get_bool(reply, "foreground")) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    encodedSceneEndpoint = endpoint;
                    requestNativeScene();
                });
            }
        } else {
            probeLog("UIKitProbe external foreground request failed\n");
        }
        dispatch_semaphore_signal(replied);
    });
    if (dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)))
        probeLog("UIKitProbe external foreground request timed out\n");
}

static void reportSceneContext(UIWindow *window) {
    if (!sceneHost || !connected || !activated || !window.isKeyWindow || window.isHidden)
        return;
    CALayer *layer = window.layer;
    id<ProbeContext> context = [layer respondsToSelector:@selector(context)] ? layer.context : nil;
    uint32_t contextID = [context respondsToSelector:@selector(contextId)] ? context.contextId : 0;
    uint32_t commitID = [context respondsToSelector:@selector(commitId)] ? context.commitId : 0;
    if (!contextID || !commitID || contextID == reportedContext)
        return;
    uint32_t displayID = [context respondsToSelector:@selector(displayId)] ? context.displayId : 0;
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(message, "op", "window-context");
    xpc_dictionary_set_uint64(message, "context-id", contextID);
    xpc_dictionary_set_uint64(message, "display-id", displayID);
    xpc_dictionary_set_uint64(message, "commit-id", commitID);
    xpc_dictionary_set_double(message, "scale", UIScreen.mainScreen.scale);
    reportedContext = contextID;
    xpc_connection_send_message_with_reply(sceneHost, message, dispatch_get_main_queue(),
                                           ^(xpc_object_t reply) {
        if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY ||
            xpc_dictionary_get_uint64(reply, "context-id") != contextID ||
            !xpc_dictionary_get_bool(reply, "accepted")) {
            probeLog("UIKitProbe external scene host rejected context id=%u\n", contextID);
            return;
        }
        acknowledgedContext = YES;
        probeLog("UIKitProbe external scene host accepted context id=%u\n", contextID);
    });
    probeLog("UIKitProbe external scene window context id=%u display=%u commit=%u\n",
             contextID, displayID, commitID);
}

static BOOL sendAll(int fd, const void *bytes, size_t length) {
    const unsigned char *cursor = bytes;
    while (length) {
        ssize_t sent = send(fd, cursor, length, 0);
        if (sent < 0 && errno == EINTR)
            continue;
        if (sent <= 0)
            return NO;
        cursor += sent;
        length -= (size_t)sent;
    }
    return YES;
}

static BOOL connectBridge(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0)
        return NO;
    struct timeval timeout = {.tv_sec = 1};
    int noSignal = 1;
    struct sockaddr_in address = {
        .sin_len = sizeof address,
        .sin_family = AF_INET,
        .sin_port = htons(bridgePort),
        .sin_addr = {.s_addr = htonl(INADDR_LOOPBACK)},
    };
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof noSignal) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) ||
        connect(fd, (struct sockaddr *)&address, sizeof address)) {
        int error = errno;
        close(fd);
        errno = error;
        return NO;
    }
    bridgeFD = fd;
    return YES;
}

static BOOL submitBridgeFrame(const unsigned char *base, size_t stride, size_t width,
                              size_t height, NSUInteger index) {
    if (dispatch_semaphore_wait(bridgeSlots, DISPATCH_TIME_NOW))
        return NO;
    const size_t rowBytes = width * 4;
    NSMutableData *pixels = [NSMutableData dataWithLength:rowBytes * height];
    unsigned char *packed = pixels.mutableBytes;
    for (size_t y = 0; y < height; ++y)
        memcpy(packed + y * rowBytes, base + y * stride, rowBytes);
    struct timespec time = {0};
    clock_gettime(CLOCK_MONOTONIC, &time);
    const uint64_t timestamp = (uint64_t)time.tv_sec * 1000000000 + (uint64_t)time.tv_nsec;
    dispatch_async(bridgeQueue, ^{
        @autoreleasepool {
            struct {
                char magic[4];
                uint32_t width, height, sequence;
                uint64_t timestamp;
            } header = {
                .magic = {'I', 'R', 'S', 'F'},
                .width = CFSwapInt32HostToLittle((uint32_t)width),
                .height = CFSwapInt32HostToLittle((uint32_t)height),
                .sequence = CFSwapInt32HostToLittle(bridgeDelivered + 1),
                .timestamp = CFSwapInt64HostToLittle(timestamp),
            };
            _Static_assert(sizeof header == 24, "IRSF bridge header");
            if (!bridgeFailed) {
                if ((bridgeFD >= 0 || connectBridge()) &&
                    sendAll(bridgeFD, &header, sizeof header) &&
                    sendAll(bridgeFD, pixels.bytes, pixels.length)) {
                    ++bridgeDelivered;
                    probeLog("UIKitProbe live bridge frame=%u color=%s size=%zux%zu\n",
                             bridgeDelivered, frameColors[index], width, height);
                } else {
                    probeLog("UIKitProbe live bridge send failed: %s\n", strerror(errno));
                    bridgeFailed = YES;
                }
            }
            dispatch_semaphore_signal(bridgeSlots);
        }
    });
    return YES;
}

static BOOL finishBridge(void) {
    dispatch_sync(bridgeQueue, ^{
        if (bridgeFD >= 0) {
            shutdown(bridgeFD, SHUT_WR);
            close(bridgeFD);
            bridgeFD = -1;
        }
    });
    return bridgeDelivered > frameColorCount && !bridgeFailed;
}

static BOOL writeOffscreenFrame(IOSurfaceRef surface, size_t width, size_t height,
                                NSUInteger index) {
    const unsigned char *base = IOSurfaceGetBaseAddress(surface);
    const size_t stride = IOSurfaceGetBytesPerRow(surface);
    for (size_t y = 1; y <= 3; ++y) {
        for (size_t x = 1; x <= 3; ++x) {
            const unsigned char *pixel = base + (height * y / 4) * stride + 4 * (width * x / 4);
            if (abs(pixel[2] - (int)frameRGB[index][0]) > 5 ||
                abs(pixel[1] - (int)frameRGB[index][1]) > 5 ||
                abs(pixel[0] - (int)frameRGB[index][2]) > 5 || pixel[3] < 250) {
                probeLog("UIKitProbe offscreen mismatch color=%s rgba=%u,%u,%u,%u\n",
                         frameColors[index], pixel[2], pixel[1], pixel[0], pixel[3]);
                return NO;
            }
        }
    }
    if (bridgePort)
        return submitBridgeFrame(base, stride, width, height, index);
    char path[1024];
    const char *home = getenv("HOME");
    if (!home || snprintf(path, sizeof path, "%s/UIKitOffscreen-%lu.ppm",
                          home, (unsigned long)captureCount) >= (int)sizeof path)
        return NO;
    FILE *file = fopen(path, "wb");
    if (!file)
        return NO;
    unsigned char *row = malloc(width * 3);
    BOOL saved = row && fprintf(file, "P6\n%zu %zu\n255\n", width, height) > 0;
    for (size_t y = 0; saved && y < height; ++y) {
        const unsigned char *pixels = base + y * stride;
        for (size_t x = 0; x < width; ++x) {
            row[3 * x] = pixels[4 * x + 2];
            row[3 * x + 1] = pixels[4 * x + 1];
            row[3 * x + 2] = pixels[4 * x];
        }
        saved = fwrite(row, 3, width, file) == width;
    }
    free(row);
    return fclose(file) == 0 && saved;
}

static void captureWindow(UIWindow *window, NSUInteger frame) {
    const NSUInteger index = frame % frameColorCount;
    if (!window || window.isHidden ||
        (!bridgePort && captureCount > frameColorCount) ||
        (captureCount <= frameColorCount && index != captureCount % frameColorCount))
        return;
    const size_t width = (size_t)CGRectGetWidth(window.bounds);
    const size_t height = (size_t)CGRectGetHeight(window.bounds);
    if (!width || !height)
        return;
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @(width),
        (__bridge NSString *)kIOSurfaceHeight: @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfacePixelFormat: @((uint32_t)0x42475241),
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (!surface)
        return;
    if (IOSurfaceLock(surface, 0, NULL) == KERN_SUCCESS) {
        CGColorSpaceRef color = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef context = CGBitmapContextCreate(IOSurfaceGetBaseAddress(surface),
            width, height, 8, IOSurfaceGetBytesPerRow(surface), color,
            kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
        CGColorSpaceRelease(color);
        if (context) {
            CGContextTranslateCTM(context, 0, height);
            CGContextScaleCTM(context, 1, -1);
            [window.layer renderInContext:context];
            CGContextRelease(context);
            if (writeOffscreenFrame(surface, width, height, index)) {
                probeLog("UIKitProbe offscreen IOSurface=%u frame=%lu color=%s sample=%lu\n",
                         IOSurfaceGetID(surface), (unsigned long)frame, frameColors[index],
                         (unsigned long)captureCount);
                ++captureCount;
            }
        }
        IOSurfaceUnlock(surface, 0, NULL);
    }
    CFRelease(surface);
}

@interface ProbeView : UIView
- (void)startFrames;
@end

@implementation ProbeView {
    NSUInteger _frame;
    NSUInteger _lastDrawnFrame;
    BOOL _running;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = YES;
        self.contentMode = UIViewContentModeRedraw;
        _lastDrawnFrame = NSNotFound;
    }
    return self;
}

- (void)startFrames {
    if (_running)
        return;
    _running = YES;
    [self requestFrame];
}

- (void)requestFrame {
    if (!self.window || self.window.isHidden) {
        _running = NO;
        return;
    }
    [self setNeedsDisplay];
    __weak ProbeView *view = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        ProbeView *next = view;
        if (next) {
            ++next->_frame;
            [next requestFrame];
        }
    });
}

- (void)drawRect:(CGRect)rect {
    const NSUInteger index = _frame % frameColorCount;
    UIColor *color = [UIColor colorWithRed:frameRGB[index][0] / 255.0
                                     green:frameRGB[index][1] / 255.0
                                      blue:frameRGB[index][2] / 255.0
                                     alpha:1];
    [color setFill];
    UIRectFill(rect);
    [UIColor.whiteColor setFill];
    for (NSUInteger mark = 0; mark <= index; ++mark)
        UIRectFill(CGRectMake(12 + mark * 24, 80, 16, 38));
    if (_lastDrawnFrame == _frame)
        return;
    _lastDrawnFrame = _frame;
    ++drawCount;
    if (sequenceCount <= frameColorCount) {
        if (index == sequenceCount % frameColorCount)
            ++sequenceCount;
        else
            sequenceCount = index == 0 ? 1 : 0;
    }
    probeLog("UIKitProbe draw callback frame=%lu color=%s rect=%.0fx%.0f uptime=%.3f\n",
             (unsigned long)_frame, frameColors[index], rect.size.width, rect.size.height,
             NSProcessInfo.processInfo.systemUptime);
    if (externalSceneHost && !reportedContext) {
        __weak UIWindow *window = self.window;
        dispatch_async(dispatch_get_main_queue(), ^{ reportSceneContext(window); });
    }
    if (offscreenCapture && (bridgePort || captureCount <= frameColorCount)) {
        __weak UIWindow *window = self.window;
        NSUInteger frame = _frame;
        dispatch_async(dispatch_get_main_queue(), ^{ captureWindow(window, frame); });
    }
}
@end

static UIWindow *createWindow(UIWindowScene *scene) {
    UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                              : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [UIViewController new];
    controller.view = [[ProbeView alloc] initWithFrame:window.bounds];
    window.rootViewController = controller;
    probeLog("UIKitProbe window initialized class=%s hidden=%d bounds=%.0fx%.0f scene=%d\n",
             NSStringFromClass(window.class).UTF8String, window.isHidden,
             window.bounds.size.width, window.bounds.size.height, window.windowScene != nil);
    return window;
}

static void showWindow(UIWindow *window) {
    if (!window)
        return;
    probeLog("UIKitProbe makeKeyAndVisible begin sceneState=%ld\n",
             (long)window.windowScene.activationState);
    [window makeKeyAndVisible];
    probeWindow = window;
    logContext(window, "visible");
    probeLog("UIKitProbe window visible key=%d hidden=%d\n", window.isKeyWindow, window.isHidden);
    [(ProbeView *)window.rootViewController.view startFrames];
}

@interface ProbeSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation ProbeSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    (void)options;
    connected = YES;
    probeLog("UIKitProbe scene connected class=%s role=%s\n",
            NSStringFromClass(scene.class).UTF8String, session.role.UTF8String);
    if ([scene isKindOfClass:UIWindowScene.class]) {
        self.window = createWindow((UIWindowScene *)scene);
        __weak UIWindow *window = self.window;
        dispatch_async(dispatch_get_main_queue(), ^{ showWindow(window); });
    }
}

- (void)sceneWillEnterForeground:(UIScene *)scene {
    probeLog("UIKitProbe scene foreground state=%ld\n", (long)scene.activationState);
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    probeLog("UIKitProbe scene disconnected state=%ld\n", (long)scene.activationState);
    connected = NO;
    activated = NO;
    self.window = nil;
}

- (void)sceneWillResignActive:(UIScene *)scene {
    activated = NO;
    probeLog("UIKitProbe scene resign active state=%ld\n", (long)scene.activationState);
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    activated = YES;
    probeLog("UIKitProbe scene active state=%ld\n", (long)scene.activationState);
}
@end

@interface ProbeAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation ProbeAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)app;
    (void)options;
    probeLog("UIKitProbe app delegate\n");
    if (externalSceneHost) {
        externalSceneApplication = app;
        dispatch_async(dispatch_get_main_queue(), ^{ requestNativeScene(); });
    }
    UIScreen *screen = UIScreen.mainScreen;
    probeLog("UIKitProbe screen class=%s bounds=%.0fx%.0f scale=%.2f\n",
            screen ? NSStringFromClass(screen.class).UTF8String : "nil",
            screen.bounds.size.width, screen.bounds.size.height, screen.scale);
    BOOL usesScenes = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UIApplicationSceneManifest"] != nil;
    if (!usesScenes) {
        self.window = createWindow(nil);
        __weak UIWindow *window = self.window;
        dispatch_async(dispatch_get_main_queue(), ^{ showWindow(window); });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        UIWindow *window = probeWindow;
        BOOL visible = window.isKeyWindow && !window.isHidden;
        probeLog("UIKitProbe sample connected=%d active=%d visible=%d drawCallback=%d drawCount=%lu sequenceCount=%lu\n",
                 connected, activated, visible, drawCount > 0, (unsigned long)drawCount,
                 (unsigned long)sequenceCount);
        BOOL passed = (!usesScenes || (connected && activated)) && visible &&
                      sequenceCount > frameColorCount;
        logContext(window, "sample");
        if (passed)
            probeLog("UIKitProbe PASS native window and red green blue red draw sequence\n");
        BOOL captured = captureCount > frameColorCount;
        if (bridgePort) {
            captured = finishBridge();
            if (captured)
                probeLog("UIKitProbe PASS live bridge red green blue red pixels\n");
        } else if (offscreenCapture && captured) {
            probeLog("UIKitProbe PASS offscreen IOSurface red green blue red pixels\n");
        }
        if (sceneHost)
            xpc_connection_cancel(sceneHost);
        exit(passed && (!offscreenCapture || captured) &&
             (!externalSceneHost || acknowledgedContext) ? 0 : 1);
    });
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *external = getenv("IOSRUNTIME_EXTERNAL_SCENE_HOST");
        externalSceneHost = external && !strcmp(external, "1");
        const char *offscreen = getenv("IOSRUNTIME_OFFSCREEN_CAPTURE");
        offscreenCapture = offscreen && !strcmp(offscreen, "1");
        const char *port = getenv("IOSRUNTIME_OFFSCREEN_PORT");
        if (port) {
            char *end;
            long value = strtol(port, &end, 10);
            if (end == port || *end || value < 1 || value > UINT16_MAX)
                return 2;
            bridgePort = (uint16_t)value;
            bridgeQueue = dispatch_queue_create("dev.iosruntime.offscreen-bridge", DISPATCH_QUEUE_SERIAL);
            bridgeSlots = dispatch_semaphore_create(2);
            offscreenCapture = YES;
        }
        probeLog("UIKitProbe credentials uid=%u gid=%u\n", getuid(), getgid());
#ifdef PROBE_LOCAL_SCENE
        if (externalSceneHost)
            return 2;
        int error = RuntimeObserveScenes();
        if (error) {
            probeLog("UIKitProbe RuntimeObserveScenes error=%d\n", error);
            return 1;
        }
#endif
        if (externalSceneHost)
            requestForegroundScene();
        probeLog("UIKitProbe UIApplicationMain entry\n");
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeAppDelegate.class));
    }
}
