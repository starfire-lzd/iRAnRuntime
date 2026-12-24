// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <CarPlay/CarPlay.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>

extern int RuntimeInstallCarPlayHost(void);

static UIWindow *gCarPlayWindow;
UIWindow *RuntimeCarPlayCurrentWindow(void) { return gCarPlayWindow; }
static void carPlayFileLog(const char *line) {
    char path[512];
    const char *home = getenv("HOME");
    if (home && *home)
        snprintf(path, sizeof path, "%s/carplay-app-scene.log", home);
    else
        snprintf(path, sizeof path, "/private/var/tmp/carplay-app-scene.log");
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) { write(fd, line, strlen(line)); close(fd); }
}

void RuntimeWindowLog(const char *text) {
    char line[4096];
    snprintf(line, sizeof line, "[CarPlayApp] %s\n", text ? text : "(nil)");
    fprintf(stderr, "%s", line);
    fflush(stderr);
    carPlayFileLog(line);
}

static void carPlayAppLog(const char *step, const char *value) {
    char line[4096];
    snprintf(line, sizeof line, "[CarPlayApp] %s: %s\n", step, value ? value : "(nil)");
    fprintf(stderr, "%s", line);
    fflush(stderr);
    carPlayFileLog(line);
}


extern void iosruntime_connect_templates(id, id);
extern void iosruntime_templates_refresh(void);

static void carPlayFileLog(const char *line);
static IMP gOriginalSetRootIMP;
static void RuntimeSetRootTemplateFallback(id self, SEL _cmd, id template, BOOL animated, void (^completion)(NSError *)) {
    if (!gOriginalSetRootIMP) return;
    @try {
        ((void (*)(id, SEL, id, BOOL, id))gOriginalSetRootIMP)(self, _cmd, template, animated, completion);
        return;
    } @catch (NSException *e) {
        carPlayAppLog("carplay.setRoot.exception", e.reason.UTF8String);
    }
    if (template) {
        @try { [self setValue:template forKey:@"rootTemplate"]; } @catch (__unused NSException *e) {}
    }
    id provider = nil;
    @try { provider = [self valueForKey:@"templateProvider"]; } @catch (__unused NSException *e) {}
    SEL replySel = NSSelectorFromString(@"setRootTemplate:animated:reply:");
    if (provider && [provider respondsToSelector:replySel]) {
        ((void (*)(id, SEL, id, NSNumber *, void (^)(id)))(void *)objc_msgSend)(provider, replySel, template, @(animated), ^(id result) {});
        carPlayAppLog("carplay.setRoot.fallback", [NSString stringWithFormat:@"provider=%s sel=%d root=%s",
            class_getName(object_getClass(provider)), [provider respondsToSelector:replySel],
            [self valueForKey:@"rootTemplate"] ? class_getName(object_getClass([self valueForKey:@"rootTemplate"])) : "nil"].UTF8String);
    }
}

static void InstallSetRootTemplateFallback(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"CPInterfaceController");
        SEL sel = NSSelectorFromString(@"setRootTemplate:animated:completion:");
        Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (method) {
            gOriginalSetRootIMP = method_getImplementation(method);
            method_setImplementation(method, (IMP)RuntimeSetRootTemplateFallback);
            carPlayAppLog("carplay.setRoot.hook", "installed");
        }
    });
}



static IMP gOriginalPushTemplateIMP;
static void RuntimePushTemplateFallback(id self, SEL _cmd, id template, BOOL animated, void (^completion)(BOOL)) {
    id provider = nil;
    @try { provider = [self valueForKey:@"templateProvider"]; } @catch (__unused NSException *e) {}
    SEL sel = NULL;
    if ([template isKindOfClass:NSClassFromString(@"CPSearchTemplate")])
        sel = NSSelectorFromString(@"pushSearchTemplate:withProxyDelegate:animated:presentationStyle:reply:");
    else if ([template isKindOfClass:NSClassFromString(@"CPListTemplate")])
        sel = NSSelectorFromString(@"pushListTemplate:withProxyDelegate:animated:presentationStyle:reply:");
    else if ([template isKindOfClass:NSClassFromString(@"CPMapTemplate")])
        sel = NSSelectorFromString(@"pushMapTemplate:withProxyDelegate:animated:presentationStyle:reply:");
    if (provider && sel && [provider respondsToSelector:sel]) {
        carPlayAppLog("carplay.push.fallback", class_getName(object_getClass(template)));
        ((void (*)(id, SEL, id, id, id, NSUInteger, id))(void *)objc_msgSend)(provider, sel, template, nil, @(animated), 0,
            ^(id result) { if (completion) completion(YES); });
        return;
    }
    if (gOriginalPushTemplateIMP)
        ((void (*)(id, SEL, id, BOOL, id))gOriginalPushTemplateIMP)(self, _cmd, template, animated, completion);
}

static void InstallPushTemplateFallback(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"CPInterfaceController");
        SEL sel = NSSelectorFromString(@"pushTemplate:animated:completion:");
        Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (method) {
            gOriginalPushTemplateIMP = method_getImplementation(method);
            method_setImplementation(method, (IMP)RuntimePushTemplateFallback);
            carPlayAppLog("carplay.push.hook", "installed");
        }
    });
}


static void RuntimeUpdateSectionsFallback(id self, SEL _cmd, NSArray *sections) {
    @try { [self setValue:sections forKey:@"sections"]; } @catch (__unused NSException *e) {}
    carPlayAppLog("carplay.list.updateSections", [NSString stringWithFormat:@"count=%lu", (unsigned long)sections.count].UTF8String);
    iosruntime_templates_refresh();
}

static void InstallUpdateSectionsFallback(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"CPListTemplate");
        SEL sel = NSSelectorFromString(@"updateSections:");
        Method method = cls ? class_getInstanceMethod(cls, sel) : NULL;
        if (method) {
            method_setImplementation(method, (IMP)RuntimeUpdateSectionsFallback);
            carPlayAppLog("carplay.list.updateSections.hook", "installed");
        }
    });
}

static void RuntimeCallSceneLifecycle(id scene) {
    SEL willConnect = NSSelectorFromString(@"_sceneWillConnect");
    SEL ready = NSSelectorFromString(@"_readySceneForConnection");
    @try {
        if ([scene respondsToSelector:willConnect])
            ((void (*)(id, SEL))objc_msgSend)(scene, willConnect);
    } @catch (NSException *e) {
        carPlayAppLog("carplay.scene.willConnect.exception", e.reason.UTF8String);
    }
    @try {
        if ([scene respondsToSelector:ready])
            ((void (*)(id, SEL))objc_msgSend)(scene, ready);
    } @catch (NSException *e) {
        carPlayAppLog("carplay.scene.ready.exception", e.reason.UTF8String);
    }
}

static id RuntimeCreateAuxWindow(id scene) {
    Class windowClass = NSClassFromString(@"UIWindow");
    if (!windowClass) return nil;
    id window = nil;
    @try {
        window = [[windowClass alloc] initWithFrame:UIScreen.mainScreen.bounds];
        [window setValue:scene forKey:@"windowScene"];
        SEL attach = NSSelectorFromString(@"_attachWindow:");
        if ([scene respondsToSelector:attach])
            ((void (*)(id, SEL, id))objc_msgSend)(scene, attach, window);
    } @catch (NSException *e) {
        carPlayAppLog("carplay.aux.window.exception", e.reason.UTF8String);
    }
    return window;
}

static void RuntimeProbeAuxScene(UIScene *scene, BOOL dashboard) {
    if ([objc_getAssociatedObject(scene, "runtime.carplay.aux.connected") boolValue])
        return;
    NSString *role = scene.session.role;
    id delegate = scene.delegate;
    NSString *ctrlKey = dashboard ? @"dashboardController" : @"instrumentClusterController";
    NSString *winKey = dashboard ? @"dashboardWindow" : @"instrumentClusterWindow";
    NSString *kind = dashboard ? @"dashboard" : @"cluster";
    id controller = nil, window = nil;
    @try { controller = [scene valueForKey:ctrlKey]; } @catch (__unused NSException *e) {}
    @try { window = [scene valueForKey:winKey]; } @catch (__unused NSException *e) {}
    carPlayAppLog([NSString stringWithFormat:@"carplay.%@.scene.found", kind].UTF8String,
        [NSString stringWithFormat:@"role=%@ scene=%s delegate=%s ctrl=%s win=%s",
            role, class_getName(object_getClass(scene)),
            delegate ? class_getName(object_getClass(delegate)) : "nil",
            controller ? class_getName(object_getClass(controller)) : "nil",
            window ? class_getName(object_getClass(window)) : "nil"].UTF8String);
    if (!controller || !window) {
        RuntimeCallSceneLifecycle(scene);
        @try { controller = [scene valueForKey:ctrlKey]; } @catch (__unused NSException *e) {}
        @try { window = [scene valueForKey:winKey]; } @catch (__unused NSException *e) {}
    }
    if (!controller) {
        Class controllerClass = NSClassFromString(dashboard ? @"CPDashboardController" : @"CPInstrumentClusterController");
        if (controllerClass) {
            @try {
                controller = [[controllerClass alloc] init];
                [scene setValue:controller forKey:ctrlKey];
                SEL setter = NSSelectorFromString(dashboard ? @"setDashboardController:" : @"setInstrumentClusterController:");
                if ([scene respondsToSelector:setter])
                    ((void (*)(id, SEL, id))objc_msgSend)(scene, setter, controller);
            } @catch (NSException *e) {
                carPlayAppLog([NSString stringWithFormat:@"carplay.%@.controller.exception", kind].UTF8String, e.reason.UTF8String);
            }
        }
    }
    if (!window) {
        window = RuntimeCreateAuxWindow(scene);
        if (window) {
            @try { [scene setValue:window forKey:winKey]; } @catch (__unused NSException *e) {}
            SEL setter = NSSelectorFromString(dashboard ? @"setDashboardWindow:" : @"setInstrumentClusterWindow:");
            if ([scene respondsToSelector:setter])
                ((void (*)(id, SEL, id))objc_msgSend)(scene, setter, window);
        }
    }
    if (!dashboard) {
        @try {
            if ([controller respondsToSelector:@selector(setInstrumentClusterWindow:)])
                ((void (*)(id, SEL, id))objc_msgSend)(controller, @selector(setInstrumentClusterWindow:), window);
        } @catch (__unused NSException *e) {}
    }
    carPlayAppLog([NSString stringWithFormat:@"carplay.%@.ready", kind].UTF8String,
        [NSString stringWithFormat:@"ctrl=%s win=%s",
            controller ? class_getName(object_getClass(controller)) : "nil",
            window ? class_getName(object_getClass(window)) : "nil"].UTF8String);
    if (!controller || !window) return;
    SEL connect = dashboard
        ? @selector(templateApplicationDashboardScene:didConnectDashboardController:toWindow:)
        : @selector(templateApplicationInstrumentClusterScene:didConnectInstrumentClusterController:);
    if (![objc_getAssociatedObject(scene, "runtime.carplay.aux.connected") boolValue]) {
        objc_setAssociatedObject(scene, "runtime.carplay.aux.connected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if ([delegate respondsToSelector:connect]) {
            carPlayAppLog([NSString stringWithFormat:@"carplay.%@.delegate.call", kind].UTF8String, "manual");
            @try {
                if (dashboard)
                    ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, connect, scene, controller, window);
                else
                    ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, connect, scene, controller);
            } @catch (NSException *e) {
                carPlayAppLog([NSString stringWithFormat:@"carplay.%@.delegate.exception", kind].UTF8String, e.reason.UTF8String);
                carPlayAppLog("carplay.aux.delegate.stack", [[e.callStackSymbols componentsJoinedByString:@" || "] UTF8String]);
            }
            carPlayAppLog([NSString stringWithFormat:@"carplay.%@.delegate.call", kind].UTF8String, "done");
        } else {
            carPlayAppLog([NSString stringWithFormat:@"carplay.%@.delegate.call", kind].UTF8String, "missing");
        }
        @try { [(UIWindow *)window makeKeyAndVisible]; } @catch (__unused NSException *e) {}
        @try {
            SEL layerForWindow = NSSelectorFromString(@"_fbsSceneLayerForWindow:");
            if ([scene respondsToSelector:layerForWindow]) {
                id layer = ((id (*)(id, SEL, id))objc_msgSend)(scene, layerForWindow, window);
                carPlayAppLog([NSString stringWithFormat:@"carplay.%@.window.layer", kind].UTF8String,
                    [NSString stringWithFormat:@"%s context=%u",
                        layer ? class_getName(object_getClass(layer)) : "nil",
                        layer ? ((uint32_t (*)(id, SEL))objc_msgSend)(layer, NSSelectorFromString(@"contextID")) : 0].UTF8String);
            }
        } @catch (NSException *e) {
            carPlayAppLog([NSString stringWithFormat:@"carplay.%@.window.layer.exception", kind].UTF8String, e.reason.UTF8String);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 900 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            id root = [window rootViewController];
            carPlayAppLog([NSString stringWithFormat:@"carplay.%@.window.root", kind].UTF8String,
                [NSString stringWithFormat:@"winKey=%d root=%s frame=%@ subviews=%lu",
                    [window isKeyWindow], root ? class_getName(object_getClass(root)) : "nil",
                    NSStringFromCGRect([window frame]), (unsigned long)[[window subviews] count]].UTF8String);
        });
    }
}

static void RuntimeProbeCarPlayScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        NSString *role = scene.session.role;
        BOOL isDashboard = [role isEqualToString:@"CPTemplateApplicationDashboardSceneSessionRoleApplication"];
        BOOL isCluster = [role isEqualToString:@"CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication"];
        if (isDashboard || isCluster) {
            RuntimeProbeAuxScene(scene, isDashboard);
            continue;
        }
        if (![role isEqualToString:@"CPTemplateApplicationSceneSessionRoleApplication"])
            continue;
        id controller = nil, window = nil;
        @try { controller = [scene valueForKey:@"interfaceController"]; } @catch (__unused NSException *e) {}
        @try { window = [scene valueForKey:@"carWindow"]; } @catch (__unused NSException *e) {}
        carPlayAppLog("carplay.scene.found", [NSString stringWithFormat:@"%s delegate=%s ctrl=%s win=%s",
            class_getName(object_getClass(scene)), class_getName(object_getClass(scene.delegate)),
            controller ? class_getName(object_getClass(controller)) : "nil",
            window ? class_getName(object_getClass(window)) : "nil"].UTF8String);
        if (!window) {
            RuntimeCallSceneLifecycle(scene);
            @try { window = [scene valueForKey:@"carWindow"]; } @catch (__unused NSException *e) {}
            @try { controller = [scene valueForKey:@"interfaceController"]; } @catch (__unused NSException *e) {}
            if (!window) {
                Class cpWindowClass = NSClassFromString(@"CPWindow");
                SEL initWindow = NSSelectorFromString(@"initWithFrame:templateScene:");
                if (cpWindowClass && [cpWindowClass instancesRespondToSelector:initWindow]) {
                    @try {
                        window = ((id (*)(id, SEL, CGRect, id))objc_msgSend)([cpWindowClass alloc], initWindow,
                            UIScreen.mainScreen.bounds, scene);
                        if (window) {
                            carPlayAppLog("carplay.window.scene", [NSString stringWithFormat:@"%s",
                                [window windowScene] ? class_getName(object_getClass([window windowScene])) : "nil"].UTF8String);
                            [scene setValue:window forKey:@"carWindow"];
                            SEL attach = NSSelectorFromString(@"_attachWindow:");
                            if ([scene respondsToSelector:attach])
                                ((void (*)(id, SEL, id))objc_msgSend)(scene, attach, window);
                        }
                    } @catch (NSException *e) { carPlayAppLog("carplay.window.exception", e.reason.UTF8String); }
                }
            }
            carPlayAppLog("carplay.ready", [NSString stringWithFormat:@"ctrl=%s win=%s",
                controller ? class_getName(object_getClass(controller)) : "nil",
                window ? class_getName(object_getClass(window)) : "nil"].UTF8String);
        }
        if (window) gCarPlayWindow = (UIWindow *)window;
        id delegate = scene.delegate;
        SEL connect = @selector(templateApplicationScene:didConnectInterfaceController:toWindow:);
        if (controller && window && ![objc_getAssociatedObject(scene, "runtime.carplay.connected") boolValue]) {
            objc_setAssociatedObject(scene, "runtime.carplay.connected", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            iosruntime_connect_templates(controller, window);
            carPlayAppLog("carplay.templates.connected", "local");
            if ([delegate respondsToSelector:connect]) {
                carPlayAppLog("carplay.delegate.call", "manual-window");
                @try { ((void (*)(id, SEL, id, id, id))objc_msgSend)(delegate, connect, scene, controller, window); }
                @catch (NSException *e) {
                    carPlayAppLog("carplay.delegate.exception", e.reason.UTF8String);
                    carPlayAppLog("carplay.delegate.stack", [[e.callStackSymbols componentsJoinedByString:@" || "] UTF8String]);
                }
                carPlayAppLog("carplay.delegate.call", "done");
            }
            @try { [(UIWindow *)window makeKeyAndVisible]; } @catch (__unused NSException *e) {}
            @try {
                SEL layerForWindow = NSSelectorFromString(@"_fbsSceneLayerForWindow:");
                if ([scene respondsToSelector:layerForWindow]) {
                    id layer = ((id (*)(id, SEL, id))objc_msgSend)(scene, layerForWindow, window);
                    carPlayAppLog("carplay.window.layer", [NSString stringWithFormat:@"%s context=%u",
                        layer ? class_getName(object_getClass(layer)) : "nil",
                        layer ? ((uint32_t (*)(id, SEL))objc_msgSend)(layer, NSSelectorFromString(@"contextID")) : 0].UTF8String);
                }
            } @catch (NSException *e) { carPlayAppLog("carplay.window.layer.exception", e.reason.UTF8String); }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 800 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                id w = [scene valueForKey:@"carWindow"];
                id root = [w rootViewController];
                NSString *sceneName = [w windowScene] ? NSStringFromClass([[w windowScene] class]) : @"nil";
                carPlayAppLog("carplay.window.root", [NSString stringWithFormat:@"winKey=%d root=%s frame=%@ scene=%@",
                    [w isKeyWindow], root ? class_getName(object_getClass(root)) : "nil",
                    NSStringFromCGRect([w frame]), sceneName].UTF8String);
            });
        }
    }
}

static void RuntimeScheduleCarPlaySceneProbe(void) {
    static BOOL scheduled = NO;
    if (scheduled) return;
    scheduled = YES;
    for (int i = 0; i < 32; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.3 + 0.4 * i) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ RuntimeProbeCarPlayScene(); });
    }
}

static IMP gOriginalConfigurationIMP;

static NSDictionary *RuntimeCarPlaySceneDeclaration(NSDictionary *info, NSString *role, NSString *name) {
    NSDictionary *manifest = info[@"UIApplicationSceneManifest"];
    NSDictionary *configurations = manifest[@"UISceneConfigurations"];
    NSArray *declarations = configurations[role];
    if (![declarations isKindOfClass:NSArray.class]) return nil;
    NSDictionary *first = nil;
    for (id candidate in declarations) {
        if (![candidate isKindOfClass:NSDictionary.class]) continue;
        if (!first) first = candidate;
        if (name && [candidate[@"UISceneConfigurationName"] isEqual:name]) return candidate;
    }
    return first;
}

static id RuntimeCarPlayConfiguration(id self, SEL command, UIApplication *application,
                                      UISceneSession *session, UISceneConnectionOptions *options) {
    UISceneConfiguration *original = gOriginalConfigurationIMP
        ? ((id (*)(id, SEL, id, id, id))gOriginalConfigurationIMP)(self, command, application, session, options) : nil;
    NSString *role = session.role;
    NSDictionary<NSString *, NSString *> *sceneClasses = @{
        @"CPTemplateApplicationSceneSessionRoleApplication": @"CPTemplateApplicationScene",
        @"CPTemplateApplicationDashboardSceneSessionRoleApplication": @"CPTemplateApplicationDashboardScene",
        @"CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication": @"CPTemplateApplicationInstrumentClusterScene",
    };
    NSString *defaultSceneClass = sceneClasses[role];
    if (!defaultSceneClass) return original;
    if (original.delegateClass || original.storyboard) {
        RuntimeScheduleCarPlaySceneProbe();
        return original;
    }
    NSDictionary *declaration = RuntimeCarPlaySceneDeclaration(NSBundle.mainBundle.infoDictionary, role, original.name);
    if (!declaration) return original;
    NSString *sceneName = declaration[@"UISceneClassName"] ?: defaultSceneClass;
    NSString *delegateName = declaration[@"UISceneDelegateClassName"];
    NSString *storyboardName = declaration[@"UISceneStoryboardFile"];
    Class sceneClass = NSClassFromString(sceneName);
    Class delegateClass = delegateName.length ? NSClassFromString(delegateName) : Nil;
    if (!sceneClass || (delegateName.length && !delegateClass)) {
        carPlayAppLog("configuration.unavailable", [NSString stringWithFormat:@"%@/%@", sceneName, delegateName].UTF8String);
        return original;
    }
    UISceneConfiguration *configuration = [UISceneConfiguration
        configurationWithName:declaration[@"UISceneConfigurationName"] sessionRole:role];
    configuration.sceneClass = sceneClass;
    configuration.delegateClass = delegateClass;
    if (storyboardName.length) configuration.storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:NSBundle.mainBundle];
    carPlayAppLog("configuration.manifest", [NSString stringWithFormat:@"%@/%@", sceneName, delegateName].UTF8String);
    RuntimeScheduleCarPlaySceneProbe();
    return configuration;
}


static NSMutableDictionary<NSString *, NSValue *> *gOriginalTemplateConnectIMPs;
static IMP RuntimeOriginalSceneDelegate(id delegate, SEL selector) {
    for (Class cls = object_getClass(delegate); cls; cls = class_getSuperclass(cls)) {
        NSString *key = [NSString stringWithFormat:@"%s/%s", class_getName(cls), sel_getName(selector)];
        NSValue *value = gOriginalTemplateConnectIMPs[key];
        if (value) return (IMP)value.pointerValue;
    }
    return NULL;
}
static void RuntimeCarPlayTemplateDidConnect(id self, SEL command, id scene, id controller, id window) {
    carPlayAppLog("carplay.delegate.didConnect", "entered");
    IMP original = RuntimeOriginalSceneDelegate(self, command);
    if (original) ((void (*)(id, SEL, id, id, id))original)(self, command, scene, controller, window);
    carPlayAppLog("carplay.delegate.didConnect", "completed");
}

static void RuntimeCarPlayTemplateDidConnectNoWindow(id self, SEL command, id scene, id controller) {
    carPlayAppLog("carplay.delegate.didConnectNoWindow", "entered");
    IMP original = RuntimeOriginalSceneDelegate(self, command);
    if (original) ((void (*)(id, SEL, id, id))original)(self, command, scene, controller);
    carPlayAppLog("carplay.delegate.didConnectNoWindow", "completed");
}

static void InstallCarPlaySceneDelegateHook(void) {
    SEL selectors[2] = {
        @selector(templateApplicationScene:didConnectInterfaceController:toWindow:),
        @selector(templateApplicationScene:didConnectInterfaceController:),
    };
    IMP hooks[2] = { (IMP)RuntimeCarPlayTemplateDidConnect, (IMP)RuntimeCarPlayTemplateDidConnectNoWindow };
    if (!gOriginalTemplateConnectIMPs) gOriginalTemplateConnectIMPs = [[NSMutableDictionary alloc] init];
    NSDictionary *manifest = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
    NSDictionary *configurations = manifest[@"UISceneConfigurations"];
    for (NSString *role in configurations) {
        if (![role hasPrefix:@"CPTemplateApplication"]) continue;
        for (NSDictionary *configuration in configurations[role]) {
            NSString *name = configuration[@"UISceneDelegateClassName"];
            Class cls = name.length ? NSClassFromString(name) : Nil;
            if (!cls) continue;
            for (int s = 0; s < 2; s++) {
                Method method = class_getInstanceMethod(cls, selectors[s]);
                if (!method) continue;
                IMP original = method_getImplementation(method);
                if (original == hooks[s]) continue;
                NSString *key = [NSString stringWithFormat:@"%s/%s", class_getName(cls), sel_getName(selectors[s])];
                gOriginalTemplateConnectIMPs[key] = [NSValue valueWithPointer:(const void *)original];
                if (!class_addMethod(cls, selectors[s], hooks[s], method_getTypeEncoding(method)))
                    method_setImplementation(method, hooks[s]);
                carPlayAppLog("carplay.delegate.hook", name.UTF8String);
            }
        }
    }
}

static IMP gOriginalSetApplicationDelegateIMP;
static void RuntimeSetApplicationDelegate(UIApplication *application, SEL selector, id delegate) {
    if (delegate) {
        Class cls = object_getClass(delegate);
        SEL configuration = @selector(application:configurationForConnectingSceneSession:options:);
        Method method = class_getInstanceMethod(cls, configuration);
        IMP original = method ? method_getImplementation(method) : NULL;
        if (original != (IMP)RuntimeCarPlayConfiguration) {
            gOriginalConfigurationIMP = original;
            const char *types = method ? method_getTypeEncoding(method) : "@@:@@@";
            if (!class_addMethod(cls, configuration, (IMP)RuntimeCarPlayConfiguration, types))
                method_setImplementation(method, (IMP)RuntimeCarPlayConfiguration);
            carPlayAppLog("configuration.hook", class_getName(cls));
        }
    }
    ((void (*)(id, SEL, id))gOriginalSetApplicationDelegateIMP)(application, selector, delegate);
}

static void InstallCarPlayConfigurationHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method setter = class_getInstanceMethod(UIApplication.class, @selector(setDelegate:));
        if (!setter) return;
        gOriginalSetApplicationDelegateIMP = method_getImplementation(setter);
        method_setImplementation(setter, (IMP)RuntimeSetApplicationDelegate);
    });
}


__attribute__((constructor))
static void RuntimeCarPlayAppInitialize(void) {
    carPlayFileLog("[CarPlayApp] constructor\n");
    InstallCarPlayConfigurationHook();
    InstallCarPlaySceneDelegateHook();
    InstallSetRootTemplateFallback();
    InstallPushTemplateFallback();
    InstallUpdateSectionsFallback();
    {
        Protocol *proto = objc_getProtocol("CPTemplateProviding");
        if (proto) {
            unsigned int count = 0;
            struct objc_method_description *req = protocol_copyMethodDescriptionList(proto, YES, YES, &count);
            for (unsigned i = 0; i < count; i++) {
                if (req[i].name && strstr(sel_getName(req[i].name), "Root")) {
                    carPlayAppLog("protocol.req", [NSString stringWithFormat:@"%s types=%s", sel_getName(req[i].name), req[i].types ? req[i].types : "(null)"].UTF8String);
                }
            }
            free(req);
            struct objc_method_description *opt = protocol_copyMethodDescriptionList(proto, NO, YES, &count);
            for (unsigned i = 0; i < count; i++) {
                if (opt[i].name && strstr(sel_getName(opt[i].name), "Root")) {
                    carPlayAppLog("protocol.opt", [NSString stringWithFormat:@"%s types=%s", sel_getName(opt[i].name), opt[i].types ? opt[i].types : "(null)"].UTF8String);
                }
            }
            free(opt);
        } else {
            carPlayAppLog("protocol", "CPTemplateProviding not found");
        }
    }
    if (RuntimeInstallCarPlayHost() != 0)
        carPlayAppLog("host", "unavailable");
    else
        carPlayAppLog("host", "installed");
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(__unused NSNotification *note) {
        InstallCarPlayConfigurationHook();
        carPlayAppLog("launch.finished", "observed");
    }];
}
