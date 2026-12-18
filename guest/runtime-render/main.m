// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <signal.h>
#import <spawn.h>
#import <sys/wait.h>

// QuartzCore interfaces exercised by support/quartz-native on firmware 24B156.
@interface NSObject (RuntimeRender)
+ (instancetype)serverWithOptions:(NSDictionary *)options;
+ (instancetype)serverIfRunning;
+ (void)stopServer;
+ (void)updateDisplays;
+ (NSArray *)displays;
- (NSArray *)displays;
- (void)addDisplay:(id)display;
- (void)removeDisplay:(id)display;
- (uint32_t)displayId;
- (CGRect)bounds;
- (CGSize)nativeSize;
- (NSString *)name;
- (BOOL)enabled;
- (void)setEnabled:(BOOL)enabled;
- (BOOL)isBlanked;
- (void)setBlanked:(BOOL)blanked;
- (BOOL)disablesUpdates;
- (BOOL)allowsDisplayCompositing;
- (BOOL)needsUpdate;
- (void)update;
- (uint32_t)contextIdAtPosition:(CGPoint)position;
@end

@interface RuntimeVirtualDisplay : NSObject
- (instancetype)initWithOptions:(NSDictionary *)options;
@end

static NSString *option(const char *name) {
    NSString *const __unsafe_unretained *symbol = (NSString *const __unsafe_unretained *)dlsym(RTLD_DEFAULT, name);
    return symbol ? *symbol : nil;
}


// CAContext remote initializer and options exported by QuartzCore 24B156.
@protocol RuntimeRenderContext <NSObject>
+ (instancetype)remoteContextWithOptions:(NSDictionary *)options;
@property(nonatomic, strong) CALayer *layer;
@property(nonatomic, readonly) uint32_t contextId;
@property(nonatomic, readonly) uint32_t displayId;
@property(nonatomic) float level;
- (BOOL)waitForCommitId:(uint32_t)commit timeout:(double)seconds;
- (BOOL)waitForRenderingWithTimeout:(double)seconds;
@property(nonatomic, readonly) uint32_t commitId;
@property(nonatomic, readonly) BOOL valid;
- (void)invalidate;
@end

static bool snapshot(const unsigned char *base, size_t pitch, int color, bool save) {
    const int width = 320, height = 240;
    unsigned char blue = color ? 0 : 255, red = color ? 255 : 0;
    size_t count = 0;
    for (int y = 0; y < height; ++y) {
        const unsigned char *pixel = base + y * pitch;
        for (int x = 0; x < width; ++x, pixel += 4) {
            count += pixel[0] == blue && pixel[1] == 0 && pixel[2] == red && pixel[3] == 255;
        }
    }
    dprintf(STDERR_FILENO, "RuntimeRender display %s pixels=%zu/%d\n",
            color ? "red" : "blue", count, width * height);
    if (count < (size_t)(width * height * 9 / 10)) {
        return false;
    }
    if (!save) {
        return true;
    }

    const char *path = color ? "/tmp/runtime-render-red.ppm" : "/tmp/runtime-render-blue.ppm";
    FILE *image = fopen(path, "wb");
    if (!image) {
        perror(path);
        return false;
    }
    fprintf(image, "P6\n%d %d\n255\n", width, height);
    for (int y = 0; y < height; ++y) {
        unsigned char row[320 * 3];
        const unsigned char *pixel = base + y * pitch;
        for (int x = 0; x < width; ++x, pixel += 4) {
            row[x * 3] = pixel[2];
            row[x * 3 + 1] = pixel[1];
            row[x * 3 + 2] = pixel[0];
        }
        if (fwrite(row, 1, sizeof row, image) != sizeof row) {
            fclose(image);
            return false;
        }
    }
    if (fclose(image) != 0) {
        return false;
    }
    dprintf(STDERR_FILENO, "RuntimeRender saved %s\n", path);
    return true;
}

// Use the display name explicitly when selecting the remote context on 24B156.
static bool inspectDisplay(mach_port_t port, uint32_t context, CALayer *root, int color, bool save) {
    bool (*render)(mach_port_t, CFStringRef, IOSurfaceRef, int, int) =
        dlsym(RTLD_DEFAULT, "CARenderServerRenderDisplay");
    bool (*renderLayer)(mach_port_t, CFStringRef, uint32_t, CALayer *, IOSurfaceRef,
                        int, int, const CATransform3D *, uint32_t) =
        dlsym(RTLD_DEFAULT, "CARenderServerRenderLayerWithTransform");
    if (!render || !renderLayer) {
        dprintf(STDERR_FILENO, "RuntimeRender display renderer unavailable\n");
        return false;
    }

    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @320,
        (__bridge NSString *)kIOSurfaceHeight: @240,
        (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfacePixelFormat: @((uint32_t)0x42475241)
    };
    IOSurfaceRef surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (!surface) {
        dprintf(STDERR_FILENO, "RuntimeRender capture IOSurface unavailable\n");
        return false;
    }

    bool matched = false;
    for (int target = 0; target < 2; ++target) {
        const char *kind = target ? "layer" : "display";
        bool rendered = target
            ? renderLayer(port, CFSTR("iOSRuntime"), context, root, surface,
                          0, 0, &CATransform3DIdentity, 0)
            : render(port, CFSTR("iOSRuntime"), surface, 0, 0);
        if (IOSurfaceLock(surface, 0, NULL) == KERN_SUCCESS) {
            unsigned char *base = IOSurfaceGetBaseAddress(surface);
            const unsigned char *center = base + 120 * IOSurfaceGetBytesPerRow(surface) + 160 * 4;
            bool pixel = rendered && center[0] == (color ? 0 : 255) && center[1] == 0 &&
                         center[2] == (color ? 255 : 0) && center[3] == 255;
            dprintf(STDERR_FILENO, "RuntimeRender %s capture returned=%d center BGRA=%u,%u,%u,%u match=%d\n",
                    kind, rendered, center[0], center[1], center[2], center[3], pixel);
            if (!target && rendered) {
                matched = snapshot(base, IOSurfaceGetBytesPerRow(surface), color, save);
            }
            memset(base, 0, IOSurfaceGetAllocSize(surface));
            IOSurfaceUnlock(surface, 0, NULL);
        }
    }
    CFRelease(surface);
    return matched;
}

static int drawRemote(mach_port_t port, uint32_t displayID, bool requirePixels) {
    NSString *portKey = option("kCAContextPortNumber");
    NSString *displayKey = option("kCAContextDisplayId");
    NSString *visibleKey = option("kCAContextDisplayable");
    NSString *nameKey = option("kCAContextDisplayName");
    NSString *boundsKey = option("kCAContextDefinesDisplayBounds");
    Class<RuntimeRenderContext> cls = (Class<RuntimeRenderContext>)NSClassFromString(@"CAContext");
    if (![cls respondsToSelector:@selector(remoteContextWithOptions:)] ||
        !portKey || !displayKey || !visibleKey || !nameKey || !boundsKey) {
        dprintf(STDERR_FILENO, "RuntimeRender client remote context interface unavailable\n");
        return 1;
    }

    dprintf(STDERR_FILENO, "RuntimeRender client pid=%d port=%#x display=%u\n",
            getpid(), port, displayID);
    id<RuntimeRenderContext> context = [cls remoteContextWithOptions:@{
        portKey: @(port), displayKey: @(displayID), visibleKey: @YES,
        nameKey: @"iOSRuntime", boundsKey: @YES
    }];
    dprintf(STDERR_FILENO, "RuntimeRender remote context=%u valid=%d display=%u level=%.1f\n",
            context.contextId, context.valid, context.displayId, context.level);
    if (!context.contextId || !context.valid) {
        return 1;
    }
    context.level = 1;
    CALayer *root = [CALayer layer];
    root.frame = CGRectMake(0, 0, 320, 240);
    uint32_t previous = context.commitId;
    bool pixels = true;
    for (int i = 0; i < 2; ++i) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        CGColorRef color = CGColorCreateSRGB(i, 0, 1 - i, 1);
        root.backgroundColor = color;
        CGColorRelease(color);
        context.layer = root;
        [CATransaction commit];
        [CATransaction flush];
        dprintf(STDERR_FILENO, "RuntimeRender remote commit=%u->%u\n", previous, context.commitId);
        if (context.commitId <= previous) {
            return 1;
        }
        previous = context.commitId;
        bool committed = [context waitForCommitId:previous timeout:0.25];
        bool rendered = [context waitForRenderingWithTimeout:0.25];
        dprintf(STDERR_FILENO, "RuntimeRender remote commit acknowledged=%d rendered=%d\n",
                committed, rendered);
        pixels &= inspectDisplay(port, context.contextId, root, i, requirePixels);
    }

    [context invalidate];
    return requirePixels && !pixels ? 2 : 0;
}

static int client(uint32_t displayID, bool requirePixels) {
    mach_port_array_t ports = NULL;
    mach_msg_type_number_t count = 0;
    kern_return_t error = mach_ports_lookup(mach_task_self(), &ports, &count);
    if (error != KERN_SUCCESS || count < 1 || !MACH_PORT_VALID(ports[0])) {
        dprintf(STDERR_FILENO, "RuntimeRender client lookup error=%#x count=%u\n", error, count);
        return 1;
    }

    int status = drawRemote(ports[0], displayID, requirePixels);
    for (mach_msg_type_number_t i = 0; i < count; ++i) {
        if (MACH_PORT_VALID(ports[i])) {
            mach_port_deallocate(mach_task_self(), ports[i]);
        }
    }
    vm_deallocate(mach_task_self(), (vm_address_t)ports, count * sizeof(*ports));
    return status;
}

extern char **environ;

static int spawnClient(const char *executable, mach_port_t port, uint32_t displayID, id display, bool requirePixels) {
    mach_port_t ports[3] = {port, MACH_PORT_NULL, MACH_PORT_NULL};
    kern_return_t error = mach_ports_register(mach_task_self(), ports, 3);
    if (error != KERN_SUCCESS) {
        dprintf(STDERR_FILENO, "RuntimeRender register client port error=%#x\n", error);
        return 1;
    }

    char id[16];
    snprintf(id, sizeof(id), "%u", displayID);
    char *args[] = {(char *)executable, "--client", id,
                    requirePixels ? "--require-pixels" : NULL, NULL};
    pid_t pid;
    int spawnError = posix_spawn(&pid, executable, NULL, NULL, args, environ);
    if (spawnError) {
        dprintf(STDERR_FILENO, "RuntimeRender spawn: %s\n", strerror(spawnError));
        return 1;
    }
    dprintf(STDERR_FILENO, "RuntimeRender server pid=%d spawned client=%d\n", getpid(), pid);
    int status;
    pid_t waited;
    uint32_t lastContext = 0;
    for (;;) {
        waited = waitpid(pid, &status, WNOHANG);
        if (waited != 0 && (waited > 0 || errno != EINTR)) {
            break;
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        if ([display needsUpdate]) {
            [display update];
        }
        uint32_t context = [display contextIdAtPosition:CGPointMake(160, 120)];
        if (context && context != lastContext) {
            dprintf(STDERR_FILENO, "RuntimeRender display hit test context=%u\n", context);
            lastContext = context;
        }
    }
    if (waited != pid || !WIFEXITED(status)) {
        dprintf(STDERR_FILENO, "RuntimeRender client did not exit normally\n");
        return 1;
    }
    dprintf(STDERR_FILENO, "RuntimeRender client exit=%d\n", WEXITSTATUS(status));
    return WEXITSTATUS(status);
}

static const char serviceName[] = "com.apple.CARenderServer";
static volatile sig_atomic_t stopping;

static void stopProvider(int signalNumber) {
    (void)signalNumber;
    stopping = 1;
}

static int lookupProvider(bool requirePixels) {
    kern_return_t (*lookup)(mach_port_t, const char *, mach_port_t *) =
        dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    uint64_t (*frame)(mach_port_t, uint32_t) =
        dlsym(RTLD_DEFAULT, "CARenderServerGetFrameCounterByIndex");
    if (!lookup || !frame) {
        dprintf(STDERR_FILENO, "RuntimeRender lookup probe interface unavailable\n");
        return 1;
    }
    mach_port_t manager = MACH_PORT_NULL;
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t result = task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &manager);
    if (result == KERN_SUCCESS) {
        result = lookup(manager, serviceName, &port);
        mach_port_deallocate(mach_task_self(), manager);
    }
    if (result != KERN_SUCCESS || !MACH_PORT_VALID(port)) {
        dprintf(STDERR_FILENO, "RuntimeRender lookup %s failed: %#x\n", serviceName, result);
        return 1;
    }
    Class displays = NSClassFromString(@"CADisplay");
    uint32_t displayID = 0;
    int status = 1;
    for (int attempt = 0; attempt < 20 && status; ++attempt) {
        @autoreleasepool {
            [displays updateDisplays];
            NSArray *list = [displays displays];
            for (NSUInteger index = 0; index < list.count; ++index) {
                id display = list[index];
                if ([[display name] isEqualToString:@"iOSRuntime"]) {
                    uint64_t counter = frame(port, (uint32_t)index);
                    displayID = [display displayId];
                    dprintf(STDERR_FILENO, "RuntimeRender lookup %s port=%#x display=%u frame=%llu\n",
                            serviceName, port, displayID, (unsigned long long)counter);
                    status = 0;
                    break;
                }
            }
        }
        if (status) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
    }
    if (status) {
        dprintf(STDERR_FILENO, "RuntimeRender remote virtual display unavailable\n");
    } else {
        status = drawRemote(port, displayID, requirePixels);
    }
    mach_port_deallocate(mach_task_self(), port);
    return status;
}

static int run(const char *executable, bool requirePixels, bool provider) {
    if (provider) {
        struct sigaction action = {.sa_handler = stopProvider};
        sigemptyset(&action.sa_mask);
        if (sigaction(SIGTERM, &action, NULL) != 0) {
            perror("RuntimeRender sigaction");
            return 1;
        }
    }
    if ((provider ? unsetenv("CA_FORCE_LOCAL_SERVER") : setenv("CA_FORCE_LOCAL_SERVER", "1", 1)) != 0) {
        perror("RuntimeRender setenv");
        return 1;
    }
    bool (*start)(void) = dlsym(RTLD_DEFAULT, "CARenderServerStart");
    bool (*running)(void) = dlsym(RTLD_DEFAULT, "CARenderServerIsRunning");
    void (*shutdown)(void) = dlsym(RTLD_DEFAULT, "CARenderServerShutdown");
    mach_port_t (*getPort)(const char *) = dlsym(RTLD_DEFAULT, "CARenderServerGetServerPort");
    uint64_t (*frame)(mach_port_t, uint32_t) =
        dlsym(RTLD_DEFAULT, "CARenderServerGetFrameCounterByIndex");
    Class serverClass = NSClassFromString(@"CAWindowServer");
    Class virtualClass = NSClassFromString(@"CAWindowServerVirtualDisplay");
    Class clientClass = NSClassFromString(@"CADisplay");
    NSString *local = option("kCAWindowServerLocal");
    NSString *noObserver = option("kCAWindowServerDisableOutOfProcessDisplayObservation");
    NSString *width = option("kCAVirtualDisplayWidth");
    NSString *height = option("kCAVirtualDisplayHeight");
    NSString *rate = option("kCAVirtualDisplayUpdateRate");
    if (!start || !running || !shutdown || !getPort || !frame ||
        !serverClass || !virtualClass || !clientClass || !local || !noObserver ||
        !width || !height || !rate) {
        dprintf(STDERR_FILENO, "RuntimeRender missing QuartzCore interface\n");
        return 1;
    }

    dprintf(STDERR_FILENO, "RuntimeRender starting %s render server\n", provider ? "bootstrap" : "local");
    bool started = provider && start();
    mach_port_t port = getPort(NULL);
    if (!MACH_PORT_VALID(port)) {
        dprintf(STDERR_FILENO, "RuntimeRender invalid render port %#x\n", port);
        return 1;
    }
    if (!provider) {
        started = start();
    }
    bool active = running();
    dprintf(STDERR_FILENO, "RuntimeRender port=%#x start=%d running=%d\n", port, started, active);
    int result = 1;
    id server = nil;
    id display = nil;
    bool added = false;
    NSArray *clients = nil;
    if (!started || !active) {
        goto cleanup;
    }

    dprintf(STDERR_FILENO, "RuntimeRender creating CAWindowServer\n");
    server = [serverClass serverWithOptions:provider ? @{} : @{local: @YES, noObserver: @YES}];
    if (!server || server != [serverClass serverIfRunning]) {
        dprintf(STDERR_FILENO, "RuntimeRender CAWindowServer unavailable\n");
        goto cleanup;
    }

    NSUInteger originalCount = [[server displays] count];
    display = [(RuntimeVirtualDisplay *)[virtualClass alloc] initWithOptions:@{
        width: @320, height: @240, rate: @60, @"kCAVirtualDisplayName": @"iOSRuntime"
    }];
    if (!display) {
        dprintf(STDERR_FILENO, "RuntimeRender virtual display unavailable\n");
        goto cleanup;
    }
    [server addDisplay:display];
    added = true;
    uint32_t displayID = [display displayId];
    CGRect bounds = [display bounds];
    CGSize native = [display nativeSize];
    bool registered = [[server displays] count] == originalCount + 1 &&
        [[server displays] containsObject:display];
    dprintf(STDERR_FILENO,
            "RuntimeRender display=%u registered=%d bounds=%.0fx%.0f native=%.0fx%.0f\n",
            displayID, registered, bounds.size.width, bounds.size.height, native.width, native.height);
    if (!registered || !CGSizeEqualToSize(bounds.size, CGSizeMake(320, 240)) ||
        !CGSizeEqualToSize(native, CGSizeMake(320, 240))) {
        goto cleanup;
    }

    [clientClass updateDisplays];
    clients = [clientClass displays];
    NSUInteger index = NSNotFound;
    for (NSUInteger i = 0; i < clients.count; i++) {
        if ([clients[i] displayId] == displayID) {
            index = i;
            break;
        }
    }
    dprintf(STDERR_FILENO, "RuntimeRender client displays=%lu matched=%d\n",
            (unsigned long)clients.count, index != NSNotFound);
    if (index == NSNotFound) {
        goto cleanup;
    }
    uint64_t before = frame(port, (uint32_t)index);
    [display setEnabled:YES];
    [display setBlanked:NO];
    dprintf(STDERR_FILENO, "RuntimeRender display enabled=%d blanked=%d compositing=%d updates=%d\n",
            [display enabled], [display isBlanked], [display allowsDisplayCompositing],
            ![display disablesUpdates]);
    if (provider) {
        result = 0;
        dprintf(STDERR_FILENO, "RuntimeRender service %s ready\n", serviceName);
        while (!stopping && running()) {
            @autoreleasepool {
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
                if ([display needsUpdate]) {
                    [display update];
                }
            }
        }
        goto cleanup;
    }
    int clientResult = spawnClient(executable, port, displayID, display, requirePixels);
    uint64_t after = frame(port, (uint32_t)index);
    dprintf(STDERR_FILENO, "RuntimeRender frame counter=%llu->%llu\n",
            (unsigned long long)before, (unsigned long long)after);
    result = clientResult;

cleanup:
    if (added) {
        [server removeDisplay:display];
    }
    if (server) {
        [serverClass stopServer];
    }
    mach_port_deallocate(mach_task_self(), port);
    if (active) {
        shutdown();
    }
    if (running()) {
        dprintf(STDERR_FILENO, "RuntimeRender server still running after shutdown\n");
        return 1;
    }
    return result;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc >= 3 && !strcmp(argv[1], "--client")) {
            return client((uint32_t)strtoul(argv[2], NULL, 10), argc == 4);
        }
        if (argc == 1 || (argc == 2 && !strcmp(argv[1], "--require-pixels"))) {
            return run(argv[0], argc == 2, false);
        }
        if (argc >= 2 && argc <= 3 && !strcmp(argv[1], "--lookup-probe") &&
            (argc == 2 || !strcmp(argv[2], "--require-pixels"))) {
            return lookupProvider(argc == 3);
        }
        if (argc == 2 && !strcmp(argv[1], serviceName)) {
            return run(argv[0], false, true);
        }
        dprintf(STDERR_FILENO, "usage: %s [--require-pixels | --lookup-probe]\n", argv[0]);
        return 1;
    }
}
