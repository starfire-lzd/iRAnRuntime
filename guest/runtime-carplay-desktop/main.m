// SPDX-License-Identifier: GPL-3.0-or-later
// Attaches the native DashBoard desktop to the CarPlay.app scene in the
// minimal runtime. The CarPlay executable and Apple binaries stay unmodified.
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>
#include <unistd.h>
#include <string.h>
#include <math.h>
#include <sys/socket.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <sys/sysctl.h>
#include <sys/ioctl.h>
#include <net/if.h>
#include <ifaddrs.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/select.h>
#include <dns_sd.h>
#include "../runtime-panel-input/panel-input.h"



static void report(NSString *message) {
    fprintf(stderr, "[CarPlayDesktop]%s %s\n", [NSThread isMainThread] ? "[main]" : "[bg]", message.UTF8String);
    fflush(stderr);
}

typedef struct { CGSize size; CGFloat scale; CGFloat cornerRadius; } IOSDashboardIconInfo;
static UIImage *IOSMakePlaceholderIcon(NSString *identifier, NSUInteger index) {
    CGFloat r = 0.15 + ((index * 37) % 60) / 100.0;
    CGFloat g = 0.35 + ((index * 53) % 45) / 100.0;
    CGFloat b = 0.55 + ((index * 29) % 40) / 100.0;
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(60, 60), NO, 2.0);
    [[UIColor colorWithRed:r green:g blue:b alpha:1.0] setFill];
    [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 60, 60) cornerRadius:13] fill];
    NSString *letter = identifier.length ? [[identifier lastPathComponent] substringToIndex:1].uppercaseString : @"?";
    NSDictionary *attrs = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:28],
                            NSForegroundColorAttributeName: UIColor.whiteColor};
    CGSize size = [letter sizeWithAttributes:attrs];
    [letter drawAtPoint:CGPointMake((60 - size.width) / 2, (60 - size.height) / 2) withAttributes:attrs];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}
static NSMutableDictionary<NSString *, UIImage *> *gInstalledIcons;
static void report(NSString *message);
static UIImage *IOSMakePlaceholderIcon(NSString *identifier, NSUInteger index);
static void (*gOriginalLoadIcon)(id, SEL, IOSDashboardIconInfo, id, id, id, NSUInteger, NSInteger, id, void (^)(id, NSUInteger));
static void IOSLoadInstalledIcon(id icon, SEL cmd, IOSDashboardIconInfo info, id traits, id reason, id context,
                                 NSUInteger options, NSInteger priority, id placeholder,
                                 void (^complete)(id, NSUInteger)) {
    (void)cmd; (void)traits; (void)reason; (void)context; (void)options; (void)priority; (void)placeholder;
    NSString *identifier = nil;
    @try { identifier = [icon valueForKey:@"applicationBundleID"]; } @catch (__unused NSException *e) {}
    UIImage *image = identifier ? gInstalledIcons[identifier] : nil;
    id layer = nil;
    if (image) {
        @try {
            SEL make = NSSelectorFromString(@"makeIconLayerFromImage:");
            if ([icon respondsToSelector:make]) {
                id (*makeLayer)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
                layer = makeLayer(icon, make, image);
            }
        } @catch (__unused NSException *e) {}
        if (!layer) {
            CALayer *fallback = [CALayer layer];
            fallback.contents = (__bridge id)image.CGImage;
            fallback.bounds = CGRectMake(0, 0, info.size.width, info.size.height);
            layer = fallback;
        }
    }
    report([NSString stringWithFormat:@"loadIcon.id=%@ image=%@ layer=%@", identifier ?: @"(nil)", image ? @"yes" : @"no", layer ? @"yes" : @"no"]);
    if (complete) {
        dispatch_async(dispatch_get_main_queue(), ^{ complete(layer, 0); });
    }
}
static NSString *IOSIconIdentifier(id icon) {
    NSString *identifier = nil;
    @try {
        SEL sel = NSSelectorFromString(@"bundleIdentifier");
        if ([icon respondsToSelector:sel]) {
            id (*get)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
            identifier = get(icon, sel);
        }
    } @catch (__unused NSException *e) {}
    if ([identifier isKindOfClass:NSString.class] && gInstalledIcons[identifier]) return identifier;
    NSString *description = [icon description];
    for (NSString *key in gInstalledIcons.allKeys) {
        if ([description containsString:key]) return key;
    }
    return identifier;
}
static UIImage *IOSIconImageFor(id icon, NSUInteger *indexOut) {
    NSString *identifier = IOSIconIdentifier(icon);
    UIImage *image = identifier ? gInstalledIcons[identifier] : nil;
    if (!image) {
        NSUInteger index = gInstalledIcons.count;
        image = IOSMakePlaceholderIcon(identifier ?: @"app", index);
        if (identifier) gInstalledIcons[identifier] = image;
    }
    report([NSString stringWithFormat:@"iconServices.id=%@ image=%@", identifier ?: @"(nil)", image ? @"yes" : @"no"]);
    if (indexOut) *indexOut = 0;
    return image;
}
static BOOL IOSImagePlaceholder(id self, SEL _cmd) { (void)self; (void)_cmd; return NO; }
static CGImageRef IOSImageCgImage(id self, SEL _cmd) { (void)_cmd; return [(UIImage *)self CGImage]; }
static id IOSIconISImage(id icon, SEL cmd, id descriptor) {
    (void)cmd; (void)descriptor;
    return IOSIconImageFor(icon, NULL);
}
static CGImageRef IOSIconCGImage(id icon, SEL cmd, id descriptor) {
    (void)cmd; (void)descriptor;
    return IOSIconImageFor(icon, NULL).CGImage;
}
static void IOSIconGetCGImage(id icon, SEL cmd, id descriptor, void (^complete)(CGImageRef, NSError *)) {
    (void)cmd; (void)descriptor;
    UIImage *image = IOSIconImageFor(icon, NULL);
    CGImageRef cgImage = CGImageRetain(image.CGImage);
    if (complete) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            complete(cgImage, nil);
            CGImageRelease(cgImage);
        });
    } else {
        CGImageRelease(cgImage);
    }
}
static void installIconLayerHook(void) {
    NSArray<NSString *> *isIconNames = @[ @"ISIcon", @"ISBundleIdentifierIcon", @"ISLayeredIcon", @"ISConcreteIcon" ];
    unsigned iconHooks = 0;
    for (NSString *className in isIconNames) {
        Class isIconClass = NSClassFromString(className);
        if (!isIconClass) continue;
        for (NSString *selectorName in @[ @"CGImageForImageDescriptor:", @"CGImageForDescriptor:",
                                          @"getCGImageForImageDescriptor:completion:",
                                          @"imageForImageDescriptor:", @"imageForDescriptor:",
                                          @"imageForSize:scale:", @"_imageForSymbolImageDescriptor:" ]) {
            SEL sel = NSSelectorFromString(selectorName);
            Method method = class_getInstanceMethod(isIconClass, sel);
            if (!method) continue;
            const char *types = method_getTypeEncoding(method);
            IMP replacement = (IMP)IOSIconCGImage;
            if ([selectorName hasPrefix:@"getCGImage"]) replacement = (IMP)IOSIconGetCGImage;
            else if ([selectorName hasPrefix:@"imageFor"] || [selectorName hasPrefix:@"_imageFor"])
                replacement = (IMP)IOSIconISImage;
            method_setImplementation(method, replacement);
            iconHooks++;
            fprintf(stderr, "[CarPlayDesktop] icon.hook %s %s types=%s\n",
                    className.UTF8String, selectorName.UTF8String, types ? types : "(null)");
        }
    }
    if (!class_getInstanceMethod(UIImage.class, NSSelectorFromString(@"placeholder")))
        class_addMethod(UIImage.class, NSSelectorFromString(@"placeholder"), (IMP)IOSImagePlaceholder, "B@:");
    if (!class_getInstanceMethod(UIImage.class, NSSelectorFromString(@"cgImage")))
        class_addMethod(UIImage.class, NSSelectorFromString(@"cgImage"), (IMP)IOSImageCgImage, "^{CGImage=}@:");
    report([NSString stringWithFormat:@"icon.hooks=%u iconservices", iconHooks]);
    Class iconClass = NSClassFromString(@"SBIcon");
    if (iconClass) {
        SEL selector = NSSelectorFromString(@"loadIconLayerInBackgroundWithInfo:traitCollection:reason:context:options:priority:placeholderHandler:completionHandler:");
        Method method = class_getInstanceMethod(iconClass, selector);
        if (method) {
            gOriginalLoadIcon = (void *)method_getImplementation(method);
            method_setImplementation(method, (IMP)IOSLoadInstalledIcon);
            report([NSString stringWithFormat:@"icon.hook springboardhome installed types=%s", method_getTypeEncoding(method)]);
        } else {
            report(@"icon.hook springboardhome method.missing");
        }
    }
}

@interface NSObject (IOSCarPlayDashboardPrivate)
- (instancetype)initWithApplicationInfo:(id)info;
- (void)setIconImage:(UIImage *)image forBundleIdentifier:(NSString *)identifier inVehicle:(NSString *)vehicle;
@end


static NSDictionary<NSString *, NSDictionary *> *IOSApplicationsInDirectories(NSArray<NSString *> *directories) {
    NSMutableDictionary *applications = [NSMutableDictionary dictionary];
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *base in directories) {
        for (NSString *name in [files contentsOfDirectoryAtPath:base error:nil]) {
            NSString *container = [base stringByAppendingPathComponent:name];
            NSArray *bundles = [name.pathExtension isEqual:@"app"] ? @[container] : nil;
            if (!bundles) {
                NSMutableArray *nested = [NSMutableArray array];
                for (NSString *item in [files contentsOfDirectoryAtPath:container error:nil])
                    if ([item.pathExtension isEqual:@"app"]) [nested addObject:[container stringByAppendingPathComponent:item]];
                bundles = nested;
            }
            for (NSString *path in bundles) {
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
                NSString *identifier = info[@"CFBundleIdentifier"];
                if (![identifier isKindOfClass:NSString.class] || !identifier.length) continue;
                NSMutableDictionary *entry = [info mutableCopy];
                entry[@"RuntimeBundlePath"] = path;
                applications[identifier] = entry;
            }
        }
    }
    return applications;
}

static NSDictionary<NSString *, NSDictionary *> *IOSInstalledApplications(void) {
    static NSDictionary *applications;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        applications = IOSApplicationsInDirectories(@[@"/Applications", @"/private/var/containers/Bundle/Application"]);
    });
    return applications;
}

static BOOL IOSAppSceneManifestFlag(NSString *bundle, NSString *key) {
    NSDictionary *manifest = IOSInstalledApplications()[bundle][@"UIApplicationSceneManifest"];
    id value = manifest[key];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : NO;
}

static BOOL IOSAppSupportsCarPlay(NSDictionary *info) {
    NSDictionary *configurations = info[@"UIApplicationSceneManifest"][@"UISceneConfigurations"];
    NSArray *declarations = configurations[@"CPTemplateApplicationSceneSessionRoleApplication"];
    return [declarations isKindOfClass:NSArray.class] && declarations.count > 0;
}

@interface IOSCarPlayAppInfo : NSObject
@property(nonatomic, strong) NSDictionary *entry;
@end
@implementation IOSCarPlayAppInfo
- (BOOL)badgesAppIcon { return NO; }
- (NSString *)bundleIdentifier { return self.entry[@"CFBundleIdentifier"]; }
- (NSString *)displayName { return self.entry[@"CFBundleDisplayName"]; }
- (BOOL)isInstalled { return YES; }
- (BOOL)isCarPlaySupported { return YES; }
- (BOOL)isSessionDependentPolicy { return NO; }
- (BOOL)isHidden { return NO; }
- (BOOL)isRestricted { return NO; }
- (BOOL)isFirstParty { return [self.bundleIdentifier hasPrefix:@"com.apple."]; }
- (BOOL)isInternal { return NO; }
- (BOOL)isCarInternal { return NO; }
- (BOOL)isCertificationApp { return NO; }
- (BOOL)isAlwaysDarkInterface { return NO; }
- (BOOL)requiresBackgroundURLDelivery { return NO; }
- (BOOL)presentsFullScreen { return NO; }
- (NSArray *)requiredVehicleAccessories { return @[]; }
- (BOOL)supportsDashboardNavigation {
    return IOSAppSceneManifestFlag(self.bundleIdentifier, @"CPSupportsDashboardNavigationScene");
}
- (BOOL)supportsInstrumentClusterNavigation {
    return IOSAppSceneManifestFlag(self.bundleIdentifier, @"CPSupportsInstrumentClusterNavigationScene");
}
- (BOOL)launchUsingTemplateUI { return NO; }
- (BOOL)launchesUsingTemplateUI { return NO; }
- (BOOL)isLaunchable { return YES; }
- (BOOL)isSystemApplication { return [self isFirstParty]; }
- (BOOL)isBeta { return NO; }
- (BOOL)isPlaceholder { return NO; }
- (id)processIdentity {
    static Class identityClass;
    static SEL embeddedSelector;
    if (!identityClass) {
        identityClass = NSClassFromString(@"RBSProcessIdentity");
        if (!identityClass) {
            void *library = dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_LAZY);
            (void)library;
            identityClass = NSClassFromString(@"RBSProcessIdentity");
        }
        embeddedSelector = NSSelectorFromString(@"identityForEmbeddedApplicationIdentifier:auid:");
    }
    id identity = nil;
    @try {
        if (identityClass && embeddedSelector && [identityClass respondsToSelector:embeddedSelector])
            identity = ((id (*)(id, SEL, NSString *, unsigned int))[identityClass methodForSelector:embeddedSelector])(
                identityClass, embeddedSelector, self.bundleIdentifier, (unsigned int)getuid());
    } @catch (__unused NSException *e) {}
    report([NSString stringWithFormat:@"appinfo.processIdentity id=%@ class=%@", self.bundleIdentifier, NSStringFromClass([identity class])]);
    return identity;
}
@end

@interface IOSCarPlayLocalSessionConfiguration : NSObject
@end
@implementation IOSCarPlayLocalSessionConfiguration
- (NSArray *)manufacturerIcons { return @[]; }
- (NSString *)manufacturerName { return nil; }
- (NSInteger)lodWidgetsMode { return 1; }
- (BOOL)nightMode { return getenv("RUNTIME_CARPLAY_DARK") ? YES : NO; }
- (BOOL)videoPlaybackSupported { return NO; }
@end

@interface IOSCarPlayLocalSession : NSObject
- (void)addObserver:(id)observer;
- (void)removeObserver:(id)observer;
- (id)configuration;
@end
@implementation IOSCarPlayLocalSession {
    IOSCarPlayLocalSessionConfiguration *_configuration;
}
- (void)addObserver:(id)observer { (void)observer; }
- (void)removeObserver:(id)observer { (void)observer; }
- (BOOL)nightMode { return getenv("RUNTIME_CARPLAY_DARK") ? YES : NO; }
- (BOOL)isNightMode { return getenv("RUNTIME_CARPLAY_DARK") ? YES : NO; }
- (BOOL)supportsNightMode { return NO; }
- (BOOL)electronicTollCollectionAvailable { return NO; }
- (id)configuration {
    if (!_configuration) _configuration = [[IOSCarPlayLocalSessionConfiguration alloc] init];
    return _configuration;
}
@end

@interface IOSDBEnvironmentConfiguration : NSObject
- (void)setCurrentViewAreaFrame:(CGRect)frame;
@end

@interface IOSDBDashboardLayoutEngine : NSObject
- (instancetype)initWithEnvironmentConfiguration:(id)configuration;
@end

@interface IOSDBDashboardRootViewController : UIViewController
- (instancetype)initWithEnvironment:(id)environment layoutEngine:(id)layoutEngine;
@end

@interface IOSDBDockRootViewController : UIViewController
- (instancetype)initWithEnvironment:(id)environment layout:(NSInteger)layout
                       layoutEngine:(id)layoutEngine iconProvider:(id)iconProvider
                      stateProvider:(id)stateProvider dataBroadcaster:(id)dataBroadcaster;
@end

@interface IOSCarPlayEnvironment : NSObject
@property(nonatomic,retain) id environmentConfiguration;
@property(nonatomic,retain) id layoutEngine;
@end

@implementation IOSCarPlayEnvironment
- (instancetype)init {
    if (!(self = [super init])) return nil;
    Class configClass = NSClassFromString(@"DBEnvironmentConfiguration");
    Class layoutClass = NSClassFromString(@"DBDashboardLayoutEngine");
    if (!configClass || !layoutClass) {
        report(@"dashboard.framework.missing");
        return nil;
    }
    UIScreen *screen = UIScreen.mainScreen;
    id config = [[configClass alloc] init];
    [config setValue:screen forKey:@"displayConfiguration"];
    [config setValue:screen forKey:@"screen"];
    [config setValue:@(screen.scale) forKey:@"screenScale"];
    [config setValue:@(screen.scale) forKey:@"pointScale"];
    UITraitCollection *traits = screen.traitCollection;
    if (getenv("RUNTIME_CARPLAY_DARK")) {
        SEL combine = NSSelectorFromString(@"traitCollectionWithTraitsFromCollections:");
        traits = ((id (*)(id, SEL, id))objc_msgSend)((id)[UITraitCollection class], combine,
            @[traits, [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleDark]]);
    }
    [config setValue:traits forKey:@"traitCollection"];
    if ([config respondsToSelector:@selector(setCurrentViewAreaFrame:)])
        [(IOSDBEnvironmentConfiguration *)config setCurrentViewAreaFrame:CGRectMake(0, 0, 640, 360)];
    [config setValue:@(2) forKey:@"currentStatusBarEdge"];
    [config setValue:@"" forKey:@"OEMIconLabel"];
    [config setValue:@"dev.iosruntime.dashboard.local" forKey:@"vehicleID"];
    [config setValue:[[IOSCarPlayLocalSession alloc] init] forKey:@"session"];
    id app = UIApplication.sharedApplication;
    if ([app respondsToSelector:@selector(_currentAppHistory)])
        [config setValue:[app performSelector:@selector(_currentAppHistory)] forKey:@"appHistory"];
    id manager = [app valueForKey:@"displayManager"];
    for (NSString *key in @[@"iconBadgeController", @"iconImageCache", @"navigationStateProvider"]) {
        @try { [config setValue:[manager valueForKey:key] forKey:key]; } @catch (__unused NSException *e) {}
    }
    [self buildApplicationCatalogWithConfiguration:config];
    id layout = [(IOSDBDashboardLayoutEngine *)[layoutClass alloc] initWithEnvironmentConfiguration:config];
    report([NSString stringWithFormat:@"environment.created config=%@ layout=%@",
            NSStringFromClass([config class]), NSStringFromClass([layout class])]);
    _environmentConfiguration = config;
    _layoutEngine = layout;
    return self;
}

static UIImage *IOSMaskCarPlayIcon(UIImage *image) {
    if (!image) return nil;
    CGSize size = image.size;
    if (size.width <= 0 || size.height <= 0) return image;
    CGFloat radius = MIN(size.width, size.height) * 0.2237;
    UIGraphicsBeginImageContextWithOptions(size, NO, image.scale > 0 ? image.scale : 1.0);
    UIBezierPath *mask = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height)
                                                       cornerRadius:radius];
    [mask addClip];
    [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return masked ?: image;
}

static UIImage *IOSLoadAppIcon(NSString *identifier, NSUInteger index) {
    if (getenv("RUNTIME_CARPLAY_PLACEHOLDER_ICONS")) return IOSMakePlaceholderIcon(identifier, index);
    NSString *path = [@"/System/Library/PrivateFrameworks/CarPlayUIServices.framework/Icons"
        stringByAppendingPathComponent:[identifier stringByAppendingPathExtension:@"png"]];
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (image) return IOSMaskCarPlayIcon(image);
    NSDictionary *metadata = IOSInstalledApplications()[identifier];
    NSString *bundlePath = metadata[@"RuntimeBundlePath"];
    NSBundle *bundle = bundlePath ? [NSBundle bundleWithPath:bundlePath] : nil;
    NSDictionary *primary = metadata[@"CFBundleIcons"][@"CFBundlePrimaryIcon"];
    NSString *asset = primary[@"CFBundleIconName"];
    if (asset.length && bundle) image = [UIImage imageNamed:asset inBundle:bundle compatibleWithTraitCollection:nil];
    NSArray *files = primary[@"CFBundleIconFiles"] ?: metadata[@"CFBundleIconFiles"];
    for (NSString *file in files.reverseObjectEnumerator) {
        if (image) break;
        NSString *stem = file.stringByDeletingPathExtension;
        for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png"]) {
            image = [UIImage imageWithContentsOfFile:[bundlePath stringByAppendingPathComponent:[stem stringByAppendingString:suffix]]];
            if (image) break;
        }
    }
    return image ? IOSMaskCarPlayIcon(image) : IOSMakePlaceholderIcon(identifier, index);
}

- (void)buildApplicationCatalogWithConfiguration:(id)config {
    Class controllerClass = NSClassFromString(@"DBApplicationController");
    Class applicationClass = NSClassFromString(@"DBApplication");
    Class homeClass = NSClassFromString(@"_TtC9DashBoard29DBDashboardHomeViewController");
    if (!controllerClass || !applicationClass || !homeClass) {
        report(@"catalog.unavailable");
        return;
    }
    NSBundle *bundle = [NSBundle bundleForClass:homeClass];
    NSString *path = [bundle.bundlePath stringByAppendingPathComponent:@"DefaultIconState_CarDisplay.plist"];
    NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
    NSArray *iconLists = existing[@"iconLists"];
    NSArray *identifiers = [iconLists isKindOfClass:NSArray.class] && iconLists.count
        ? iconLists.firstObject : @[ @"com.apple.mobilephone", @"com.apple.Music", @"com.apple.Maps" ];
    if (![identifiers isKindOfClass:NSArray.class]) identifiers = @[];
    NSDictionary<NSString *, NSString *> *names = @{
        @"com.apple.mobilephone": @"电话",
        @"com.apple.Music": @"音乐",
        @"com.apple.Maps": @"地图",
        @"com.apple.MobileSMS": @"信息",
        @"com.apple.cardisplay.nowplaying": @"播放中",
        @"com.apple.campo": @"收音机",
        @"com.apple.cardisplay.OEM": @"汽车",
        @"com.apple.AutoSettings": @"车辆",
        @"com.apple.CarRadio": @"收音机",
        @"com.apple.CarClimate": @"气候",
        @"com.apple.podcasts": @"播客",
        @"com.apple.iBooks": @"图书",
        @"com.apple.news": @"新闻",
        @"com.apple.mobilecal": @"日历",
        @"com.apple.CarPlaySettings": @"设置",
    };
    NSMutableArray<NSString *> *list = [identifiers mutableCopy] ?: [NSMutableArray array];
    NSDictionary<NSString *, NSDictionary *> *installed = IOSInstalledApplications();
    for (NSString *identifier in [installed.allKeys sortedArrayUsingSelector:@selector(compare:)])
        if (IOSAppSupportsCarPlay(installed[identifier]) && ![list containsObject:identifier]) [list addObject:identifier];
    if (!gInstalledIcons) gInstalledIcons = [NSMutableDictionary dictionary];
    id controller = [controllerClass performSelector:@selector(sharedInstance)];
    NSMutableDictionary *applications = nil;
    @try { applications = [controller valueForKey:@"applicationsByBundleIdentifier"]; } @catch (__unused NSException *e) {}
    if (![applications isKindOfClass:NSMutableDictionary.class]) {
        applications = [NSMutableDictionary dictionary];
        @try { [controller setValue:applications forKey:@"applicationsByBundleIdentifier"]; } @catch (__unused NSException *e) {}
    }
    id iconCache = nil;
    @try { iconCache = [config valueForKey:@"iconImageCache"]; } @catch (__unused NSException *e) {}
    NSMutableArray<NSString *> *supported = [NSMutableArray array];
    NSUInteger index = 0;
    for (id value in list) {
        if (![value isKindOfClass:NSString.class]) continue;
        NSString *identifier = value;
        if ([identifier isEqualToString:@"com.apple.campo"] ||
            [identifier isEqualToString:@"com.apple.cardisplay.OEM"]) continue;
        NSDictionary *metadata = installed[identifier];
        if (![identifier hasPrefix:@"com.apple."] && !IOSAppSupportsCarPlay(metadata)) continue;
        NSString *displayName = metadata[@"CFBundleDisplayName"] ?: metadata[@"CFBundleName"] ?: names[identifier] ?: identifier;
        IOSCarPlayAppInfo *info = [[IOSCarPlayAppInfo alloc] init];
        NSMutableDictionary *entry = [metadata mutableCopy] ?: [NSMutableDictionary dictionary];
        entry[@"CFBundleIdentifier"] = identifier;
        entry[@"CFBundleDisplayName"] = displayName;
        info.entry = entry;
        id application = [(id)[applicationClass alloc] initWithApplicationInfo:info];
        @try { [application setValue:info forKey:@"appPolicy"]; } @catch (__unused NSException *e) {}
        if (application) applications[identifier] = application;
        UIImage *image = IOSLoadAppIcon(identifier, index);
        if (image) gInstalledIcons[identifier] = image;
        if (image && [iconCache respondsToSelector:NSSelectorFromString(@"setIconImage:forBundleIdentifier:inVehicle:")]) {
            @try {
                [(id)iconCache setIconImage:image forBundleIdentifier:identifier inVehicle:@"dev.iosruntime.dashboard.local"];
            } @catch (__unused NSException *e) {}
        }
        [supported addObject:identifier];
        index++;
    }
    NSDictionary *state = @{@"iconLists": @[ supported ]};
    BOOL saved = [state writeToFile:path atomically:YES];
    NSURL *url = [bundle URLForResource:@"DefaultIconState_CarDisplay" withExtension:@"plist"];
    report([NSString stringWithFormat:@"catalog.apps=%lu icons=%lu state.saved=%d resource=%@",
            (unsigned long)applications.count, (unsigned long)supported.count, saved, url.path ?: @"(missing)"]);
}
- (id)displayIdentity {
    id identity = nil;
    @try {
        SEL selector = NSSelectorFromString(@"displayIdentity");
        if ([_environmentConfiguration respondsToSelector:selector])
            identity = ((id (*)(id, SEL))[_environmentConfiguration methodForSelector:selector])(_environmentConfiguration, selector);
    } @catch (__unused NSException *e) {}
    if (!identity) {
        UIScreen *screen = UIScreen.mainScreen;
        SEL selector = NSSelectorFromString(@"displayIdentity");
        if ([screen respondsToSelector:selector])
            identity = ((id (*)(id, SEL))[screen methodForSelector:selector])(screen, selector);
        if (!identity) identity = screen;
    }
    report([NSString stringWithFormat:@"environment.displayIdentity class=%@", NSStringFromClass([identity class])]);
    return identity;
}
- (id)workspace {
    id manager = [UIApplication.sharedApplication valueForKey:@"displayManager"];
    return [[manager valueForKey:@"mainScreenController"] valueForKey:@"workspace"];
}
@end


// DashBoard recomputes safe-area insets during layout. Guard the setter so a
// single layout pass does not invalidate the subtree endlessly.
static void (*gLayoutToday)(UIViewController *, SEL);
static void (*gSetInsets)(UIViewController *, SEL, UIEdgeInsets);
static _Thread_local __unsafe_unretained UIViewController *gLayingOut;
static _Thread_local UIEdgeInsets gPendingInsets;
static void IOSUpdateInsets(UIViewController *controller, SEL cmd, UIEdgeInsets insets) {
    if (gLayingOut == controller) gPendingInsets = insets;
    else gSetInsets(controller, cmd, insets);
}
static void IOSLayoutWithInsets(UIViewController *controller, SEL cmd) {
    __unsafe_unretained UIViewController *previous = gLayingOut;
    UIEdgeInsets saved = gPendingInsets;
    gLayingOut = controller;
    gPendingInsets = controller.additionalSafeAreaInsets;
    gLayoutToday(controller, cmd);
    gLayingOut = previous;
    if (!UIEdgeInsetsEqualToEdgeInsets(controller.additionalSafeAreaInsets, gPendingInsets))
        gSetInsets(controller, @selector(setAdditionalSafeAreaInsets:), gPendingInsets);
    gPendingInsets = saved;
}
static UIView *(*gWidgetPlaceholder)(id, SEL);
static UIView *IOSLoadingPlaceholder(id widget, SEL cmd) {
    UIView *view = gWidgetPlaceholder(widget, cmd);
    if (!view) {
        view = [[UIView alloc] initWithFrame:CGRectZero];
        @try { [widget setValue:view forKey:@"iconPlaceholderLayerView"]; } @catch (__unused NSException *e) {}
    }
    return view;
}
static void (*gLayoutCallButton)(UIView *, SEL);
static Ivar gCallIcon;
static void IOSLayoutCallIcon(UIView *button, SEL cmd) {
    if (object_getIvar(button, gCallIcon)) gLayoutCallButton(button, cmd);
    else {
        Class superclass = class_getSuperclass(object_getClass(button));
        ((void (*)(id, SEL))class_getMethodImplementation(superclass, cmd))(button, cmd);
    }
}
static void installTodayLayout(void) {
    Class call = NSClassFromString(@"_TtC9DashBoard32DBGlassInCallWidgetAppIconButton");
    gCallIcon = call ? class_getInstanceVariable(call, "iconLayerView") : NULL;
    if (gCallIcon) {
        Method m = class_getInstanceMethod(call, @selector(layoutSubviews));
        if (m) gLayoutCallButton = (void *)method_setImplementation(m, (IMP)IOSLayoutCallIcon);
    }
    Class widget = NSClassFromString(@"DBSceneWidgetViewController");
    if (widget) {
        Method m = class_getInstanceMethod(widget, NSSelectorFromString(@"getIconPlaceholderLayerView"));
        if (m) gWidgetPlaceholder = (void *)method_setImplementation(m, (IMP)IOSLoadingPlaceholder);
    }
    Class today = NSClassFromString(@"DBTodayViewController");
    if (today) {
        SEL setter = @selector(setAdditionalSafeAreaInsets:);
        Method method = class_getInstanceMethod(today, setter);
        if (method) {
            gSetInsets = (void *)method_getImplementation(method);
            class_addMethod(today, setter, (IMP)IOSUpdateInsets, method_getTypeEncoding(method));
            Method layout = class_getInstanceMethod(today, @selector(viewWillLayoutSubviews));
            if (layout) gLayoutToday = (void *)method_setImplementation(layout, (IMP)IOSLayoutWithInsets);
        }
    }
}
@implementation UIVisualEffectView (IOSDashboardEffects)
- (void)setBackgroundEffects:(NSArray *)effects { self.effect = effects.firstObject; }
@end
@interface IOSDashboardPassthroughView : UIView
@end
@implementation IOSDashboardPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end
@implementation UIViewController (IOSDashboardContainment)
- (void)bs_addChildViewController:(UIViewController *)child {
    [self bs_addChildViewController:child withSuperview:self.view animated:NO transitionBlock:nil];
}
- (void)bs_addChildViewController:(UIViewController *)child withSuperview:(UIView *)parent
                        animated:(BOOL)animated transitionBlock:(void (^)(void (^)(void)))transition {
    (void)animated;
    if (!child) return;
    [self addChildViewController:child];
    child.view.frame = parent.bounds;
    child.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [parent addSubview:child.view];
    void (^complete)(void) = ^{ [child didMoveToParentViewController:self]; };
    if (transition) transition(complete); else complete();
}
@end
@implementation UIColorEffect (IOSDashboardMaterial)
+ (UIVisualEffect *)colorEffectSaturate:(CGFloat)saturation {
    (void)saturation;
    return [UIBlurEffect effectWithStyle:UIBlurEffectStyleLight];
}
@end
@implementation UIBlurEffect (IOSDashboardMaterial)
+ (instancetype)effectWithBlurRadius:(CGFloat)radius {
    (void)radius;
    return [self effectWithStyle:UIBlurEffectStyleRegular];
}
@end
@implementation UIVisualEffect (IOSDashboardTint)
+ (UIVisualEffect *)effectCompositingColor:(UIColor *)color withMode:(NSInteger)mode alpha:(CGFloat)alpha {
    (void)mode; (void)alpha;
    CGFloat white = 0;
    [color getWhite:&white alpha:NULL];
    return [UIBlurEffect effectWithStyle:white < 0.5 ? UIBlurEffectStyleDark : UIBlurEffectStyleLight];
}
@end
@implementation CALayer (IOSDashboardInput)
- (void)setAllowsHitTesting:(BOOL)enabled {
    if ([self.delegate isKindOfClass:UIView.class])
        [(UIView *)self.delegate setUserInteractionEnabled:enabled];
}
- (void)setHitTestsAsOpaque:(BOOL)opaque {
    if ([self.delegate isKindOfClass:UIView.class] && opaque)
        [(UIView *)self.delegate setUserInteractionEnabled:YES];
}
@end
@implementation UIColor (IOSDashboardColors)
+ (instancetype)systemBlackColor { return self.blackColor; }
+ (instancetype)systemWhiteColor { return self.whiteColor; }
@end

static NSString *IOSWallpaperPath(void) {
    NSString *name = getenv("RUNTIME_CARPLAY_WALLPAPER")
        ? [NSString stringWithUTF8String:getenv("RUNTIME_CARPLAY_WALLPAPER")] : @"WallpaperHero";
    BOOL dark = getenv("RUNTIME_CARPLAY_DARK") != NULL;
    NSString *file = [name containsString:@"."] ? name
        : [NSString stringWithFormat:@"%@-%@.jpg", name, dark ? @"Dark" : @"Light"];
    return [@"/System/Library/PrivateFrameworks/CarPlayUIServices.framework" stringByAppendingPathComponent:file];
}

static void installWallpaper(UIWindow *window, UIView *rootView) {
    NSString *path = IOSWallpaperPath();
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (!image) {
        report([NSString stringWithFormat:@"wallpaper.missing path=%@", path]);
        window.backgroundColor = [UIColor blackColor];
        return;
    }
    window.backgroundColor = [UIColor blackColor];
    window.layer.contents = (__bridge id)image.CGImage;
    window.layer.contentsGravity = kCAGravityResizeAspectFill;
    window.layer.masksToBounds = YES;
    rootView.layer.contents = (__bridge id)image.CGImage;
    rootView.layer.contentsGravity = kCAGravityResizeAspectFill;
    rootView.layer.masksToBounds = YES;
    report([NSString stringWithFormat:@"wallpaper.loaded path=%@ size=%.0fx%.0f", path.lastPathComponent,
            image.size.width, image.size.height]);
}


static UIView *IOSFindClass(UIView *view, Class cls) {
    if ([view isKindOfClass:cls]) return view;
    for (UIView *child in view.subviews) {
        UIView *found = IOSFindClass(child, cls);
        if (found) return found;
    }
    return nil;
}
static UIView *IOSCreateNativeStatusBarView(UIWindow *window, id environment);
static void IOSInstallCarPlayVisualProviderCompatibility(void);
static id IOSMakeLeafIcon(NSString *identifier) {
    Class leafClass = NSClassFromString(@"SBLeafIcon");
    SEL initSel = NSSelectorFromString(@"initWithLeafIdentifier:applicationBundleID:");
    if (!leafClass || ![leafClass instancesRespondToSelector:initSel]) return nil;
    id (*initFn)(id, SEL, NSString *, NSString *) = (id (*)(id, SEL, NSString *, NSString *))objc_msgSend;
    return initFn([leafClass alloc], initSel, identifier, identifier);
}

static NSArray<NSString *> *IOSReadRecentBundles(void) {
    NSArray *stored = [NSArray arrayWithContentsOfFile:@"/private/var/tmp/runtime-recent-apps"];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if ([stored isKindOfClass:NSArray.class]) {
        for (id entry in stored) {
            if (![entry isKindOfClass:NSString.class] || !((NSString *)entry).length) continue;
            if ([entry isEqualToString:@"com.apple.CarPlayApp"]) continue;
            if ([result containsObject:entry]) continue;
            [result addObject:entry];
            if (result.count >= 3) break;
        }
    }
    if (result.count == 0)
        return @[ @"com.apple.Maps", @"com.apple.Music", @"com.apple.MobileSMS" ];
    return result;
}

@interface IOSCarPlayDockIconProvider : NSObject
@end
@implementation IOSCarPlayDockIconProvider
- (id)iconForIdentifier:(NSString *)identifier {
    return IOSMakeLeafIcon(identifier);
}
- (BOOL)isIconVisibleForIdentifier:(NSString *)identifier { (void)identifier; return YES; }
- (BOOL)isIconVisible:(id)icon { (void)icon; return YES; }
- (id)appLinkForIdentifier:(NSString *)identifier { (void)identifier; return nil; }
- (BOOL)iconCanDisplayBadge:(id)icon { (void)icon; return NO; }
- (BOOL)isIconForIdentifier:(NSString *)identifier { (void)identifier; return NO; }
@end

static void IOSCarPlayScrollToAppPage(UIWindow *window, BOOL animated) {
    Class scrollClass = NSClassFromString(@"DBIconScrollView");
    UIView *scroll = scrollClass ? IOSFindClass(window, scrollClass) : nil;
    if (![scroll isKindOfClass:UIScrollView.class]) return;
    UIScrollView *scroller = (UIScrollView *)scroll;
    if (scroller.bounds.size.width <= 0) return;
    CGFloat targetX = scroller.bounds.size.width;
    NSInteger pages = (NSInteger)llround(scroller.contentSize.width / scroller.bounds.size.width);
    if (pages > 0 && targetX > scroller.contentSize.width - scroller.bounds.size.width)
        targetX = 0;
    if (fabs(scroller.contentOffset.x - targetX) < 1.0) return;
    [scroller setContentOffset:CGPointMake(targetX, 0) animated:animated];
}

static xpc_connection_t gSceneHostConnection;

static void IOSCarPlaySendSceneRequest(NSString *operation, NSString *bundleIdentifier) {
    if (!operation.length || !bundleIdentifier.length) return;
    if (!gSceneHostConnection) {
        typedef xpc_connection_t (*IOSXPCCreateMach)(const char *, dispatch_queue_t, uint64_t);
        IOSXPCCreateMach create = (IOSXPCCreateMach)dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
        gSceneHostConnection = create ? create("dev.iosruntime.scene-host", dispatch_get_main_queue(), 0) : NULL;
        if (!gSceneHostConnection) return;
        xpc_connection_set_event_handler(gSceneHostConnection, ^(xpc_object_t event) {
            if (event == XPC_ERROR_CONNECTION_INVALID || event == XPC_ERROR_CONNECTION_INTERRUPTED) {
                gSceneHostConnection = NULL;
            } else if (xpc_get_type(event) == XPC_TYPE_DICTIONARY) {
                report([NSString stringWithFormat:@"scene-host.reply op=%@ accepted=%d error=%lld",
                        operation, xpc_dictionary_get_bool(event, "accepted"),
                        xpc_dictionary_get_int64(event, "error")]);
            }
        });
        xpc_connection_resume(gSceneHostConnection);
    }
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(message, "op", operation.UTF8String);
    xpc_dictionary_set_string(message, "bundle-id", bundleIdentifier.UTF8String);
    xpc_connection_send_message(gSceneHostConnection, message);
}

static void IOSCarPlayRequestOpenApplication(NSString *bundleIdentifier) {
    report([NSString stringWithFormat:@"app.open.requested id=%@", bundleIdentifier]);
    IOSCarPlaySendSceneRequest(@"launch-app", bundleIdentifier);
}

static void IOSCarPlayActivateApplication(NSString *bundleIdentifier) {
    report([NSString stringWithFormat:@"app.activate.requested id=%@", bundleIdentifier]);
    IOSCarPlaySendSceneRequest(@"activate-app", bundleIdentifier);
}

static NSString *IOSForegroundBundle(void) {
    return runtimePanelForeground;
}

static void IOSCarPlayHandleIconTap(UIView *view, CGPoint start, CGPoint point) {
    if (!view || hypot(point.x - start.x, point.y - start.y) > 12.0) return;
    UIView *candidate = view;
    while (candidate && !strstr(class_getName(candidate.class), "DBIconView"))
        candidate = candidate.superview;
    if (!candidate) return;
    id icon = nil;
    @try { icon = [candidate valueForKey:@"icon"]; } @catch (__unused NSException *e) {}
    if (!icon) @try { icon = [candidate valueForKey:@"_icon"]; } @catch (__unused NSException *e) {}
    NSString *identifier = IOSIconIdentifier(icon);
    if (!identifier.length) {
        report([NSString stringWithFormat:@"icon.tap missing-id view=%@", NSStringFromClass(candidate.class)]);
        return;
    }
    report([NSString stringWithFormat:@"icon.tap id=%@", identifier]);
    IOSCarPlayRequestOpenApplication(identifier);
}

@interface IOSCarPlaySidebarActions : NSObject
@property(nonatomic, weak) UIWindow *window;
@end
@implementation IOSCarPlaySidebarActions
- (void)homePressed:(id)sender {
    (void)sender;
    report(@"sidebar.home.pressed");
    NSString *foreground = IOSForegroundBundle();
    if (foreground.length && ![foreground isEqualToString:@"com.apple.CarPlayApp"])
        IOSCarPlayActivateApplication(@"com.apple.CarPlayApp");
    IOSCarPlayScrollToAppPage(self.window, YES);
    Class scrollClass = NSClassFromString(@"DBIconScrollView");
    UIView *scroll = scrollClass ? IOSFindClass(self.window, scrollClass) : nil;
    CGFloat offset = [scroll isKindOfClass:UIScrollView.class] ? ((UIScrollView *)scroll).contentOffset.x : -1;
    report([NSString stringWithFormat:@"sidebar.home.completed offset=%.0f", offset]);
}
- (void)recentTapped:(UITapGestureRecognizer *)tap {
    NSString *identifier = nil;
    for (UIView *view = tap.view; view && !identifier.length; view = view.superview) {
        identifier = (NSString *)objc_getAssociatedObject(view, "runtime.carplay.sidebar.recent");
    }
    if (!identifier.length) return;
    IOSCarPlayRequestOpenApplication(identifier);
}
@end

static void IOSAttachRecentTap(UIView *view, IOSCarPlaySidebarActions *actions) {
    if (!view) return;
    BOOL attached = NO;
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        if (objc_getAssociatedObject(g, "runtime.carplay.recent.tap")) { attached = YES; break; }
    }
    if (!attached) {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:actions action:@selector(recentTapped:)];
        objc_setAssociatedObject(tap, "runtime.carplay.recent.tap", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        tap.cancelsTouchesInView = NO;
        [view addGestureRecognizer:tap];
    }
    for (UIView *sub in view.subviews) IOSAttachRecentTap(sub, actions);
}
static void IOSRefreshRecentTapTree(UIView *view, IOSCarPlaySidebarActions *actions) {
    if (!view) return;
    if (objc_getAssociatedObject(view, "runtime.carplay.sidebar.recent")) IOSAttachRecentTap(view, actions);
    for (UIView *sub in view.subviews) IOSRefreshRecentTapTree(sub, actions);
}


// The CarPlay desktop has no SpringBoard foreground scene to route HID touches.
// The panel subscription delivers touches; synthesize UIKit events
// through the application's own touches event so native controls/gestures work.
@interface UIApplication (IOSCarPlayTouch)
- (UIEvent *)_touchesEventForWindow:(UIWindow *)window;
@end
@interface UIEvent (IOSCarPlayTouch)
- (void)_setTimestamp:(NSTimeInterval)time;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_removeTouch:(UITouch *)touch;
@end
@interface UITouch (IOSCarPlayTouch)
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

static UIWindow *gTouchWindow;
static UIEvent *gTouchEvent;
static UITouch *gTouch;
static CGPoint gTouchStartPoint;
static NSString *gTouchRecentIdentifier;
static char kSidebarActionsKey;
static char kSidebarRecentContainerKey;
static char kSidebarDockProviderKey;
static char kSidebarRecentTimerKey;
static NSArray<NSString *> *gRecentBundles;

static void IOSCarPlayInjectTouch(uint32_t phase, uint32_t finger, float nx, float ny, uint64_t timeNs) {
    if (CFRunLoopGetCurrent() != CFRunLoopGetMain()) return;
    UIWindow *window = gTouchWindow;
    if (!window || window.hidden) return;
    NSString *foreground = IOSForegroundBundle();
    if (foreground.length && ![foreground isEqualToString:@"com.apple.CarPlayApp"] && nx >= 0.1f) return;
    UIApplication *app = UIApplication.sharedApplication;
    NSTimeInterval time = timeNs ? (double)timeNs / 1e9 : CACurrentMediaTime();
    CGRect bounds = window.bounds;
    CGPoint point = CGPointMake(bounds.origin.x + nx * bounds.size.width,
                                bounds.origin.y + ny * bounds.size.height);
    if (phase == 0) {
        if (gTouch) {
            [gTouchEvent _setTimestamp:time];
            [gTouch setTimestamp:time];
            [gTouch setPhase:UITouchPhaseCancelled];
            [app sendEvent:gTouchEvent];
            [gTouchEvent _removeTouch:gTouch];
            gTouch = nil;
            gTouchEvent = nil;
        }
        UIEvent *packet = [app _touchesEventForWindow:window];
        if (!packet) {
            for (UIScene *scene in app.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                    packet = [app _touchesEventForWindow:candidate];
                    if (packet) break;
                }
                if (packet) break;
            }
        }
        if (!packet) {
            report(@"touch.bridge event=nil");
            return;
        }
        [packet _setTimestamp:time];
        UIView *view = [window hitTest:point withEvent:packet];
        if (!view) {
            report(@"touch.bridge view=nil");
            return;
        }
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
        gTouchEvent = packet;
        gTouch = touch;
        gTouchStartPoint = point;
        gTouchRecentIdentifier = nil;
        for (UIView *candidate = view; candidate; candidate = candidate.superview) {
            NSString *identifier = (NSString *)objc_getAssociatedObject(candidate, "runtime.carplay.sidebar.recent");
            if (identifier.length) { gTouchRecentIdentifier = [identifier copy]; break; }
        }
        [packet _addTouch:touch forDelayedDelivery:NO];
        report([NSString stringWithFormat:@"touch.bridge.down finger=%u p=%.0f,%.0f view=%@", finger, point.x, point.y, NSStringFromClass([view class])]);
        [app sendEvent:packet];
    } else if (phase == 1) {
        if (!gTouch || !gTouchEvent) return;
        [gTouchEvent _setTimestamp:time];
        [gTouch _setLocationInWindow:point resetPrevious:NO];
        [gTouch setTimestamp:time];
        [gTouch setPhase:UITouchPhaseMoved];
        [app sendEvent:gTouchEvent];
    } else if (phase == 2 || phase == 3) {
        if (!gTouch || !gTouchEvent) return;
        [gTouchEvent _setTimestamp:time];
        [gTouch _setLocationInWindow:point resetPrevious:NO];
        [gTouch setTimestamp:time];
        UIView *touchedView = gTouch.view;
        [gTouch setPhase:phase == 3 ? UITouchPhaseCancelled : UITouchPhaseEnded];
        report([NSString stringWithFormat:@"touch.bridge.up finger=%u p=%.0f,%.0f view=%@", finger, point.x, point.y,
                NSStringFromClass([touchedView class])]);
        BOOL insideHomeTarget = point.x <= 60.0 && point.y >= bounds.size.height - 58.0 &&
            hypot(point.x - gTouchStartPoint.x, point.y - gTouchStartPoint.y) <= 12.0;
        if (phase == 2 && insideHomeTarget) {
            id actions = objc_getAssociatedObject(window, &kSidebarActionsKey);
            SEL homeSel = NSSelectorFromString(@"homePressed:");
            if ([actions respondsToSelector:homeSel])
                ((void (*)(id, SEL, id))objc_msgSend)(actions, homeSel, nil);
            [gTouchEvent _removeTouch:gTouch];
            gTouch = nil;
            gTouchEvent = nil;
            gTouchRecentIdentifier = nil;
            return;
        }
        if (phase == 2 && !gTouchRecentIdentifier.length && point.x <= 60.0 &&
            hypot(point.x - gTouchStartPoint.x, point.y - gTouchStartPoint.y) <= 12.0) {
            NSArray<NSString *> *recent = gRecentBundles ?: IOSReadRecentBundles();
            for (NSUInteger index = 0; index < recent.count; index++) {
                CGFloat top = 86.0 + 48.0 * index;
                if (point.y >= top && point.y <= top + 34.0) {
                    gTouchRecentIdentifier = recent[index];
                    break;
                }
            }
        }
        BOOL isIconTap = NO;
        if (phase == 2 && !gTouchRecentIdentifier.length &&
            hypot(point.x - gTouchStartPoint.x, point.y - gTouchStartPoint.y) <= 12.0) {
            for (UIView *candidate = touchedView; candidate; candidate = candidate.superview) {
                if (strstr(class_getName(candidate.class), "DBIconView")) { isIconTap = YES; break; }
            }
        }
        if (isIconTap) {
            report(@"touch.bridge.icon-tap-intercepted");
            IOSCarPlayHandleIconTap(touchedView, gTouchStartPoint, point);
        } else {
            [app sendEvent:gTouchEvent];
            if (phase == 2 && gTouchRecentIdentifier.length &&
                hypot(point.x - gTouchStartPoint.x, point.y - gTouchStartPoint.y) <= 12.0) {
                IOSCarPlayRequestOpenApplication(gTouchRecentIdentifier);
                report([NSString stringWithFormat:@"sidebar.recent.completed id=%@", gTouchRecentIdentifier]);
            } else if (phase == 2) {
                IOSCarPlayHandleIconTap(touchedView, gTouchStartPoint, point);
            }
        }
        [gTouchEvent _removeTouch:gTouch];
        gTouch = nil;
        gTouchEvent = nil;
        gTouchRecentIdentifier = nil;
    }
}

static void IOSCarPlayTouchStart(UIWindow *window) {
    gTouchWindow = window;
    runtimePanelStart(^(uint32_t phase, uint32_t finger, float x, float y) {
        IOSCarPlayInjectTouch(phase, finger, x, y, 0);
    }, ^{
        if (gTouch && gTouchEvent) {
            [gTouch setPhase:UITouchPhaseCancelled];
            [UIApplication.sharedApplication sendEvent:gTouchEvent];
            [gTouchEvent _removeTouch:gTouch];
        }
        gTouch = nil;
        gTouchEvent = nil;
        gTouchRecentIdentifier = nil;
    });
}

static void IOSPopulateRecentButtons(UIView *recentContainer, IOSCarPlayDockIconProvider *provider,
                                       IOSCarPlaySidebarActions *actions, NSArray<NSString *> *recent) {
    for (UIView *child in recentContainer.subviews.copy)
        [child removeFromSuperview];
    Class dockButtonClass = NSClassFromString(@"_TtC9DashBoard15DBAppDockButton");
    SEL dockInitSel = NSSelectorFromString(@"initWithIconProvider:iconImageInfo:hasExtendedDock:action:");
    NSUInteger nativeButtons = 0;
    CGFloat y = 0;
    if (dockButtonClass && [dockButtonClass instancesRespondToSelector:dockInitSel]) {
        for (NSString *identifier in recent) {
            @try {
                IOSDashboardIconInfo info = { .size = CGSizeMake(34, 34), .scale = 2.0, .cornerRadius = 7.5 };
                void (^action)(void) = ^{ IOSCarPlayRequestOpenApplication(identifier); };
                id (*initFn)(id, SEL, id, IOSDashboardIconInfo, BOOL, id) =
                    (id (*)(id, SEL, id, IOSDashboardIconInfo, BOOL, id))objc_msgSend;
                id button = initFn([dockButtonClass alloc], dockInitSel, provider, info, NO, action);
                [(UIView *)button setFrame:CGRectMake(11, y, 34, 34)];
                SEL setBundle = NSSelectorFromString(@"setBundleIdentifier:");
                if ([button respondsToSelector:setBundle])
                    ((void (*)(id, SEL, id))objc_msgSend)(button, setBundle, identifier);
                [(UIView *)button setValue:identifier forKey:@"accessibilityIdentifier"];
                objc_setAssociatedObject(button, "runtime.carplay.sidebar.recent", identifier, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:actions action:@selector(recentTapped:)];
                tap.cancelsTouchesInView = NO;
                [(UIView *)button addGestureRecognizer:tap];
                [recentContainer addSubview:(UIView *)button];
                [(UIView *)button layoutIfNeeded];
                IOSAttachRecentTap((UIView *)button, actions);
                nativeButtons++;
                report([NSString stringWithFormat:@"sidebar.recent.native id=%@ class=%@", identifier, NSStringFromClass([button class])]);
            } @catch (NSException *e) {
                report([NSString stringWithFormat:@"sidebar.recent.exception id=%@ reason=%@", identifier, e.reason ?: @"?"]);
            }
            y += 48;
        }
    } else {
        report(@"sidebar.recent.native.unavailable");
    }
    if (!nativeButtons) {
        UIImageView *fallback = [[UIImageView alloc] initWithImage:gInstalledIcons[recent.firstObject]];
        fallback.frame = CGRectMake(11, 0, 34, 34);
        fallback.layer.cornerRadius = 7.5;
        fallback.clipsToBounds = YES;
        [recentContainer addSubview:fallback];
    }
}

static void IOSReloadSidebarRecents(UIWindow *window) {
    UIView *recentContainer = objc_getAssociatedObject(window, &kSidebarRecentContainerKey);
    IOSCarPlayDockIconProvider *provider = objc_getAssociatedObject(window, &kSidebarDockProviderKey);
    IOSCarPlaySidebarActions *actions = objc_getAssociatedObject(window, &kSidebarActionsKey);
    if (!recentContainer || !provider || !actions) return;
    gRecentBundles = IOSReadRecentBundles();
    IOSPopulateRecentButtons(recentContainer, provider, actions, gRecentBundles);
    report([NSString stringWithFormat:@"sidebar.recent.reloaded ids=%@", [gRecentBundles componentsJoinedByString:@","]]);
}

static void installSidebar(UIWindow *window, id environment) {
    CGFloat height = window.bounds.size.height;
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 64, height)];
    container.backgroundColor = [UIColor clearColor];
    container.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(4, 4, 56, height - 8)];
    panel.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.58];
    panel.layer.cornerRadius = 28;
    panel.layer.cornerCurve = kCACornerCurveContinuous;
    panel.layer.borderWidth = 0.5;
    panel.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.18].CGColor;
    panel.clipsToBounds = YES;
    panel.userInteractionEnabled = YES;
    panel.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    [container addSubview:panel];
    UIView *nativeBar = IOSCreateNativeStatusBarView(window, environment);
    if (nativeBar) {
        UIView *barHost = [[UIView alloc] initWithFrame:CGRectMake(0, 10, 64, height - 10)];
        barHost.backgroundColor = UIColor.clearColor;
        barHost.clipsToBounds = NO;
        barHost.autoresizingMask = UIViewAutoresizingFlexibleHeight;
        nativeBar.frame = CGRectMake(0, 0, 64, height);
        nativeBar.userInteractionEnabled = NO;
        [barHost addSubview:nativeBar];
        [container addSubview:barHost];
    }

    IOSCarPlaySidebarActions *actions = [[IOSCarPlaySidebarActions alloc] init];
    actions.window = window;
    objc_setAssociatedObject(window, &kSidebarActionsKey, actions, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    IOSCarPlayDockIconProvider *provider = [[IOSCarPlayDockIconProvider alloc] init];
    objc_setAssociatedObject(window, &kSidebarDockProviderKey, provider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView *recentContainer = [[UIView alloc] initWithFrame:CGRectMake(0, 86, 64, 160)];
    recentContainer.backgroundColor = UIColor.clearColor;
    recentContainer.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
    [panel addSubview:recentContainer];
    objc_setAssociatedObject(window, &kSidebarRecentContainerKey, recentContainer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gRecentBundles = IOSReadRecentBundles();
    IOSPopulateRecentButtons(recentContainer, provider, actions, gRecentBundles);
    NSUInteger nativeButtons = gRecentBundles.count;
    dispatch_source_t recentTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(recentTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(recentTimer, ^{
        NSArray<NSString *> *latest = IOSReadRecentBundles();
        if (![latest isEqualToArray:gRecentBundles ?: @[]])
            IOSReloadSidebarRecents(window);
    });
    objc_setAssociatedObject(window, &kSidebarRecentTimerKey, recentTimer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    dispatch_resume(recentTimer);

    Class homeClass = NSClassFromString(@"DBHomeButton");
    SEL homeInitSel = NSSelectorFromString(@"initWithFrame:isExtended:");
    UIView *home = nil;
    if (homeClass && [homeClass instancesRespondToSelector:homeInitSel]) {
        @try {
            id (*initFn)(id, SEL, CGRect, BOOL) = (id (*)(id, SEL, CGRect, BOOL))objc_msgSend;
            home = initFn([homeClass alloc], homeInitSel, CGRectMake(16, height - 46, 24, 24), NO);
            home.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
            if ([home isKindOfClass:UIControl.class]) {
                [(UIControl *)home addTarget:actions action:@selector(homePressed:) forControlEvents:UIControlEventTouchUpInside];
            }
            UITapGestureRecognizer *homeTap = [[UITapGestureRecognizer alloc] initWithTarget:actions action:@selector(homePressed:)];
            homeTap.cancelsTouchesInView = NO;
            [home addGestureRecognizer:homeTap];
            [panel addSubview:home];
            @try {
                SEL setup = NSSelectorFromString(@"_setupImagesIfNecessary");
                if ([home respondsToSelector:setup]) ((void (*)(id, SEL))objc_msgSend)(home, setup);
                UIImageView *iv = [home valueForKey:@"imageView"];
                if (!iv.image) {
                    UIGraphicsBeginImageContextWithOptions(CGSizeMake(24, 24), NO, 3.0);
                    [[UIColor colorWithWhite:1.0 alpha:0.94] setFill];
                    for (int row = 0; row < 3; row++) {
                        for (int col = 0; col < 3; col++) {
                            UIBezierPath *dot = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(2.0 + col * 7.5, 2.0 + row * 7.5, 5.0, 5.0) cornerRadius:1.3];
                            [dot fill];
                        }
                    }
                    UIImage *glyph = UIGraphicsGetImageFromCurrentImageContext();
                    UIGraphicsEndImageContext();
                    SEL setIcons = NSSelectorFromString(@"setIconsImage:");
                    if ([home respondsToSelector:setIcons]) ((void (*)(id, SEL, id))objc_msgSend)(home, setIcons, glyph);
                    iv.image = glyph;
                }
                SEL vis = NSSelectorFromString(@"_updateViewVisibilities");
                if ([home respondsToSelector:vis]) ((void (*)(id, SEL))objc_msgSend)(home, vis);
                [home setNeedsLayout];
                [home layoutIfNeeded];
                report([NSString stringWithFormat:@"sidebar.home.native class=%@ frame=%.0f,%.0f %.0fx%.0f image=%@ ivframe=%.0fx%.0f hidden=%d alpha=%.1f display=%lu",
                        NSStringFromClass([home class]), home.frame.origin.x, home.frame.origin.y,
                        home.frame.size.width, home.frame.size.height,
                        iv.image ? NSStringFromCGSize(iv.image.size) : @"nil",
                        iv.frame.size.width, iv.frame.size.height, iv.hidden, iv.alpha,
                        (unsigned long)[[home valueForKey:@"displayState"] unsignedIntegerValue]]);
            } @catch (NSException *e) {
                report([NSString stringWithFormat:@"sidebar.home.exception reason=%@", e.reason ?: @"?"]);
            }
        } @catch (NSException *e) {
            report([NSString stringWithFormat:@"sidebar.home.exception reason=%@", e.reason ?: @"?"]);
            home = nil;
        }
    }
    if (!home) {
        report(@"sidebar.home.native.unavailable");
    }
    [window addSubview:container];
    objc_setAssociatedObject(window, "runtime.carplay.sidebar.container", container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    report([NSString stringWithFormat:@"desktop.sidebar.installed recentNative=%lu homeNative=%d", (unsigned long)nativeButtons, home != nil]);
}
static void IOSDumpViewBrief(UIView *view, NSString *label, int depth) {
    if (!view) return;
    report([NSString stringWithFormat:@"nativebar.%@ class=%@ frame=%.0f,%.0f %.0fx%.0f hidden=%d subviews=%lu",
            label, NSStringFromClass([view class]), view.frame.origin.x, view.frame.origin.y,
            view.frame.size.width, view.frame.size.height, view.hidden, (unsigned long)view.subviews.count]);
    if (depth <= 0) return;
    NSMutableArray *names = [NSMutableArray array];
    for (UIView *child in view.subviews) {
        [names addObject:[NSString stringWithFormat:@"%@(%.0fx%.0f)", NSStringFromClass([child class]),
                child.frame.size.width, child.frame.size.height]];
    }
    report([NSString stringWithFormat:@"nativebar.%@ children=%@", label, [names componentsJoinedByString:@","]]);
}
struct IORuntimeA80211Req {
    char if_name[16];
    int32_t req_type;
    int32_t req_val;
    uint32_t req_len;
    uint32_t pad;
    uint64_t req_data;
};

static NSDictionary<NSString *, NSString *> *IOSReadHostStatusFile(void) {
    NSString *path = @"/private/var/tmp/runtime-host-status";
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    if (!text.length) return nil;
    NSMutableDictionary<NSString *, NSString *> *values = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        values[[line substringToIndex:eq.location]] = [line substringFromIndex:eq.location + 1];
    }
    return values;
}

static BOOL IOSReadHostBattery(NSInteger *percent, NSInteger *chargingState) {
    NSDictionary<NSString *, NSString *> *host = IOSReadHostStatusFile();
    if (host[@"battery_percent"]) {
        *percent = host[@"battery_percent"].integerValue;
        *chargingState = host[@"battery_charging"].integerValue;
        static NSInteger lastPercent = -1, lastCharging = -1;
        if (*percent != lastPercent || *chargingState != lastCharging) {
            lastPercent = *percent; lastCharging = *chargingState;
            report([NSString stringWithFormat:@"nativebar.battery source=host-status percent=%ld charging=%ld updated=%@",
                    (long)*percent, (long)*chargingState, host[@"updated_epoch"] ?: @"?"]);
        }
        return YES;
    }
    UIDevice *device = UIDevice.currentDevice;
    device.batteryMonitoringEnabled = YES;
    float level = device.batteryLevel;
    UIDeviceBatteryState state = device.batteryState;
    if (level < 0.0f) {
        report(@"nativebar.battery source=unavailable");
        return NO;
    }
    *percent = (NSInteger)lroundf(level * 100.0f);
    if (state == UIDeviceBatteryStateFull) *chargingState = 2;
    else if (state == UIDeviceBatteryStateCharging) *chargingState = 1;
    else *chargingState = 0;
    report([NSString stringWithFormat:@"nativebar.battery source=UIDevice level=%.3f state=%ld percent=%ld charging=%ld",
            level, (long)state, (long)*percent, (long)*chargingState]);
    return YES;
}

static BOOL IOSReadHostWifi(BOOL *active, NSInteger *bars) {
    NSDictionary<NSString *, NSString *> *host = IOSReadHostStatusFile();
    if (host[@"wifi_enabled"]) {
        BOOL powered = host[@"wifi_enabled"].integerValue != 0;
        BOOL associated = powered && host[@"wifi_connected"].integerValue != 0;
        int rssi = host[@"wifi_rssi"].intValue;
        NSInteger b = 0;
        if (associated) {
            if (rssi >= -55) b = 3;
            else if (rssi >= -67) b = 2;
            else if (rssi >= -80) b = 1;
        }
        *active = associated;
        *bars = b;
        static int lastPowered = -1, lastAssociated = -1, lastRssi = -1000;
        if (powered != lastPowered || associated != lastAssociated || rssi != lastRssi) {
            lastPowered = powered; lastAssociated = associated; lastRssi = rssi;
            report([NSString stringWithFormat:@"nativebar.wifi source=host-status powered=%d associated=%d rssi=%d bars=%ld",
                    powered, associated, rssi, (long)b]);
        }
        return YES;
    }
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return NO;
    BOOL ok = NO;
    BOOL powered = NO;
    BOOL associated = NO;
    int rssi = -100;
    struct IORuntimeA80211Req req;
    memset(&req, 0, sizeof(req));
    strncpy(req.if_name, "en0", sizeof(req.if_name) - 1);
    uint32_t powerAns[6] = {0};
    req.req_type = 19;  // APPLE80211_IOC_POWER
    req.req_len = (uint32_t)sizeof(powerAns);
    req.req_data = (uint64_t)(uintptr_t)powerAns;
    if (ioctl(fd, 0xc02869c9u, &req) == 0) {
        powered = powerAns[2] != 0;
        ok = YES;
    }
    memset(&req, 0, sizeof(req));
    strncpy(req.if_name, "en0", sizeof(req.if_name) - 1);
    req.req_type = 13;  // APPLE80211_IOC_STATE
    if (ioctl(fd, 0xc02869c9u, &req) == 0) {
        associated = req.req_val == 4;
        ok = YES;
    }
    if (associated) {
        uint8_t rssiAns[52] = {0};
        memset(&req, 0, sizeof(req));
        strncpy(req.if_name, "en0", sizeof(req.if_name) - 1);
        req.req_type = 16;  // APPLE80211_IOC_RSSI
        req.req_len = (uint32_t)sizeof(rssiAns);
        req.req_data = (uint64_t)(uintptr_t)rssiAns;
        if (ioctl(fd, 0xc02869c9u, &req) == 0) {
            memcpy(&rssi, rssiAns + 12, sizeof(rssi));
        }
    }
    close(fd);
    if (!ok || !powered) {
        *active = NO;
        *bars = 0;
        report([NSString stringWithFormat:@"nativebar.wifi source=Apple80211 ok=%d powered=%d associated=%d",
                ok, powered, associated]);
        return ok;
    }
    NSInteger b = 0;
    if (associated) {
        if (rssi >= -55) b = 3;
        else if (rssi >= -67) b = 2;
        else if (rssi >= -80) b = 1;
    }
    *active = associated;
    *bars = b;
    report([NSString stringWithFormat:@"nativebar.wifi source=Apple80211 powered=%d associated=%d rssi=%d bars=%ld",
            powered, associated, rssi, (long)b]);
    return YES;
}

static void IOSPopulateNativeStatusData(id stateProvider) {
    @try {
        NSInteger percent = 0, charging = 0;
        if (IOSReadHostBattery(&percent, &charging)) {
            Class cls = NSClassFromString(@"STBatteryStatusDomainData");
            id data = [[cls alloc] init];
            [data setValue:@(percent) forKey:@"percentCharge"];
            [data setValue:@(charging) forKey:@"chargingState"];
            [data setValue:@NO forKey:@"batterySaverModeActive"];
            @try { [stateProvider setValue:data forKey:@"batteryData"]; }
            @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.battery.setex=%@", e.reason]); }
        }
        BOOL wifiActive = NO;
        NSInteger wifiBars = 0;
        if (IOSReadHostWifi(&wifiActive, &wifiBars)) {
            Class cls = NSClassFromString(@"STWifiStatusDomainData");
            id data = [[cls alloc] init];
            [data setValue:@(wifiActive) forKey:@"wifiActive"];
            [data setValue:@(wifiBars) forKey:@"signalStrengthBars"];
            @try { [stateProvider setValue:data forKey:@"wifiData"]; }
            @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.wifi.setex=%@", e.reason]); }
        }
    } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.populate.ex=%@", e.reason]); }
}

static void IOSPushStatusDataToWrapper(id stateProvider, id statusRoot) {
    if (!stateProvider || !statusRoot) return;
    SEL upd = NSSelectorFromString(@"updateStatusBarData");
    if ([stateProvider respondsToSelector:upd]) ((void (*)(id, SEL))objc_msgSend)(stateProvider, upd);
    SEL getSel = NSSelectorFromString(@"getStatusBarData:");
    SEL postSel = NSSelectorFromString(@"statusBarStateProvider:didPostStatusBarData:withActions:");
    if ([stateProvider respondsToSelector:getSel] && [statusRoot respondsToSelector:postSel]) {
        uint8_t *dataBuf = calloc(1, 65536);
        if (dataBuf) {
            ((void (*)(id, SEL, void *))objc_msgSend)(stateProvider, getSel, dataBuf);
            ((void (*)(id, SEL, id, void *, NSUInteger))objc_msgSend)(statusRoot, postSel, stateProvider, dataBuf, (NSUInteger)0);
            free(dataBuf);
        }
    }
    SEL force = NSSelectorFromString(@"forceUpdateData:");
    if ([statusRoot respondsToSelector:force]) ((void (*)(id, SEL, BOOL))objc_msgSend)(statusRoot, force, YES);
}

static void IOSApplyStatusBarWhiteAppearance(id statusRoot, id inner);

static void IOSConfigureCarPlayStatusBar(id inner, id statusRoot, id stateProvider) {
    if (!inner || !statusRoot) return;
    IOSInstallCarPlayVisualProviderCompatibility();
    Class vpClass = NSClassFromString(@"STUIStatusBarVisualProvider_CarPlayVertical");
    if (!vpClass) return;
    SEL reset = NSSelectorFromString(@"resetVisualProvider");
    if ([inner respondsToSelector:reset]) ((void (*)(id, SEL))objc_msgSend)(inner, reset);
    SEL setVP = NSSelectorFromString(@"_setVisualProviderClass:");
    if ([inner respondsToSelector:setVP]) ((void (*)(id, SEL, Class))objc_msgSend)(inner, setVP, vpClass);
    SEL setVN = NSSelectorFromString(@"_setVisualProviderClassName:");
    if ([inner respondsToSelector:setVN]) ((void (*)(id, SEL, id))objc_msgSend)(inner, setVN, @"STUIStatusBarVisualProvider_CarPlayVertical");
    SEL prep = NSSelectorFromString(@"_prepareVisualProviderIfNeeded");
    if ([inner respondsToSelector:prep]) ((void (*)(id, SEL))objc_msgSend)(inner, prep);
    SEL reinit = NSSelectorFromString(@"reinitializeStatusBar");
    if ([inner respondsToSelector:reinit]) ((void (*)(id, SEL))objc_msgSend)(inner, reinit);
    [inner setNeedsLayout];
    [inner layoutIfNeeded];
    SEL updateItems = NSSelectorFromString(@"_updateRegionItems");
    if ([inner respondsToSelector:updateItems]) ((void (*)(id, SEL))objc_msgSend)(inner, updateItems);
    [inner setNeedsLayout];
    [inner layoutIfNeeded];
    IOSApplyStatusBarWhiteAppearance(statusRoot, inner);
    IOSPopulateNativeStatusData(stateProvider);
    IOSPushStatusDataToWrapper(stateProvider, statusRoot);
    IOSApplyStatusBarWhiteAppearance(statusRoot, inner);
    [inner setNeedsLayout];
    [inner layoutIfNeeded];
    [statusRoot setNeedsLayout];
    [statusRoot layoutIfNeeded];
}

static void IOSApplyStatusBarWhiteAppearance(id statusRoot, id inner) {
    if (!statusRoot || !inner) return;
    @try {
        if ([statusRoot respondsToSelector:@selector(setForegroundColor:)])
            ((void (*)(id, SEL, id))objc_msgSend)(statusRoot, @selector(setForegroundColor:), UIColor.whiteColor);
        if ([inner respondsToSelector:@selector(setForegroundColor:)])
            ((void (*)(id, SEL, id))objc_msgSend)(inner, @selector(setForegroundColor:), UIColor.whiteColor);
    } @catch (__unused NSException *e) {}
    UIView *fg = nil;
    @try { fg = [inner valueForKey:@"foregroundView"]; } @catch (__unused NSException *e) {}
    if ([fg isKindOfClass:UIView.class]) {
        fg.tintColor = UIColor.whiteColor;
        for (UIView *child in fg.subviews) {
            child.tintColor = UIColor.whiteColor;
            if ([child respondsToSelector:@selector(setTextColor:)])
                ((void (*)(id, SEL, id))objc_msgSend)(child, @selector(setTextColor:), UIColor.whiteColor);
            if ([NSStringFromClass(child.class) isEqualToString:@"STUIStatusBarStringView"]) {
                if ([child isKindOfClass:UILabel.class])
                    ((UILabel *)child).textAlignment = NSTextAlignmentCenter;
                CGRect f = child.frame;
                f.origin.x = 0;
                f.size.width = 64;
                child.frame = f;
            }
            if ([child isKindOfClass:NSClassFromString(@"STUIStatusBarSignalView")]) {
                @try { [child setValue:UIColor.whiteColor forKey:@"activeColor"]; } @catch (__unused NSException *e) {}
                @try { [child setValue:[UIColor colorWithWhite:1.0 alpha:0.38] forKey:@"inactiveColor"]; } @catch (__unused NSException *e) {}
            }
            SEL colorsDidChange = NSSelectorFromString(@"_colorsDidChange");
            if ([child respondsToSelector:colorsDidChange])
                ((void (*)(id, SEL))objc_msgSend)(child, colorsDidChange);
            [child setNeedsDisplay];
            [child.layer setNeedsDisplay];
        }
        [fg setNeedsDisplay];
    }
}
static UIView *IOSCreateNativeStatusBarView(UIWindow *window, id environment) {
    Class vcClass = NSClassFromString(@"DBStatusBarViewController");
    Class providerClass = NSClassFromString(@"DBStatusBarStateProvider");
    Class broadcasterClass = NSClassFromString(@"DBStatusBarDataBroadcaster");
    if (!vcClass || !providerClass) {
        report(@"nativebar.unavailable");
        return nil;
    }
    id stateProvider = nil, broadcaster = nil;
    UIViewController *vc = nil;
    @try {
        stateProvider = [[providerClass alloc] performSelector:@selector(initWithEnvironment:) withObject:environment];
        if (broadcasterClass) broadcaster = [[broadcasterClass alloc] init];
        id config = [(IOSCarPlayEnvironment *)environment environmentConfiguration];
        vc = ((UIViewController *(*)(id, SEL, id, id, NSUInteger, id))objc_msgSend)(
            [vcClass alloc], NSSelectorFromString(@"initWithStateProvider:dataBroadcaster:layout:environmentConfiguration:"),
            stateProvider, broadcaster, (NSUInteger)0, config);
    } @catch (NSException *e) {
        report([NSString stringWithFormat:@"nativebar.create.exception=%@", e.reason]);
        return nil;
    }
    if (!vc) return nil;
    UIView *barView = nil, *statusRoot = nil;
    @try { barView = vc.view; } @catch (__unused NSException *e) {}
    @try { statusRoot = [vc valueForKey:@"statusBarView"]; } @catch (__unused NSException *e) {}
    UIView *inner = nil;
    @try { inner = [statusRoot valueForKey:@"statusBar"]; } @catch (__unused NSException *e) {}
    if (![barView isKindOfClass:UIView.class] || ![statusRoot isKindOfClass:UIView.class] ||
        ![inner isKindOfClass:UIView.class]) {
        report(@"nativebar.create.missing-views");
        return nil;
    }
    barView.frame = CGRectMake(0, 0, 64, window.bounds.size.height);
    barView.backgroundColor = UIColor.clearColor;
    statusRoot.frame = CGRectMake(0, 0, 64, 200);
    statusRoot.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    inner.frame = statusRoot.bounds;
    inner.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:barView];
    @try {
        SEL subscribe = NSSelectorFromString(@"_subscribeDataTypes");
        if ([vc respondsToSelector:subscribe]) ((void (*)(id, SEL))objc_msgSend)(vc, subscribe);
        if ([vc respondsToSelector:@selector(viewWillAppear:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, @selector(viewWillAppear:), NO);
        if ([vc respondsToSelector:@selector(viewDidAppear:)])
            ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, @selector(viewDidAppear:), NO);
    } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.lifecycle.exception=%@", e.reason]); }
    IOSConfigureCarPlayStatusBar(inner, statusRoot, stateProvider);
    @try {
        if ([statusRoot respondsToSelector:@selector(setForegroundColor:)])
            ((void (*)(id, SEL, id))objc_msgSend)(statusRoot, @selector(setForegroundColor:), UIColor.whiteColor);
        else
            [statusRoot setValue:UIColor.whiteColor forKey:@"foregroundColor"];
        [inner setNeedsLayout];
        [inner layoutIfNeeded];
        [statusRoot setNeedsLayout];
        [statusRoot layoutIfNeeded];
    } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.color.exception=%@", e.reason]); }
    static dispatch_source_t sStatusTimer;
    __block id providerKeep = stateProvider;
    __block id rootKeep = statusRoot;
    __block id innerKeep = inner;
    __block id vcKeep = vc;
    sStatusTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(sStatusTimer, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC), 1 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(sStatusTimer, ^{
        @try {
            IOSApplyStatusBarWhiteAppearance(rootKeep, innerKeep);
            IOSPopulateNativeStatusData(providerKeep);
            IOSPushStatusDataToWrapper(providerKeep, rootKeep);
            [innerKeep setNeedsLayout];
            [innerKeep layoutIfNeeded];
            [rootKeep setNeedsLayout];
            [rootKeep layoutIfNeeded];
            IOSApplyStatusBarWhiteAppearance(rootKeep, innerKeep);
            (void)vcKeep;
        } @catch (__unused NSException *e) {}
    });
    dispatch_resume(sStatusTimer);
    report([NSString stringWithFormat:@"nativebar.ready view=%@ inner=%@ foreground=%lu",
            NSStringFromClass([barView class]), NSStringFromClass([inner class]),
            (unsigned long)((UIView *)[inner valueForKey:@"foregroundView"]).subviews.count]);
    return barView;
}

static void IOSVisualProviderRegionsUpdatedNoop(id self, SEL _cmd) { (void)self; (void)_cmd; }
static void IOSInstallCarPlayVisualProviderCompatibility(void) {
    Class cp = NSClassFromString(@"STUIStatusBarVisualProvider_CarPlay");
    if (!cp) return;
    SEL sel = NSSelectorFromString(@"statusBarRegionsUpdated");
    if (!class_getInstanceMethod(cp, sel)) {
        class_addMethod(cp, sel, (IMP)IOSVisualProviderRegionsUpdatedNoop, "v@:");
        report(@"nativebar.vp.compat statusBarRegionsUpdated");
    }
}
static UIViewController *installNativeDock(UIWindow *window, UIViewController *root, id environment) {
    Class dockClass = NSClassFromString(@"DBDockRootViewController");
    if (!dockClass) return nil;
    UIViewController *dock = nil;
    @try {
        const char *mode = getenv("RUNTIME_CARPLAY_NATIVE_BAR");
        BOOL useProviders = !(mode && strcmp(mode, "nil") == 0);
        id stateProvider = nil;
        id broadcaster = nil;
        if (useProviders) {
            Class providerClass = NSClassFromString(@"DBStatusBarStateProvider");
            Class broadcasterClass = NSClassFromString(@"DBStatusBarDataBroadcaster");
            @try {
                if (providerClass)
                    stateProvider = [[providerClass alloc] performSelector:@selector(initWithEnvironment:) withObject:environment];
            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.provider.exception %@", e.reason]); }
            @try {
                if (broadcasterClass) broadcaster = [[broadcasterClass alloc] init];
            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.broadcaster.exception %@", e.reason]); }
        }
        report([NSString stringWithFormat:@"nativebar.objects mode=%s provider=%@ broadcaster=%@",
                mode ?: "providers", stateProvider ? NSStringFromClass([stateProvider class]) : @"nil",
                broadcaster ? NSStringFromClass([broadcaster class]) : @"nil"]);
        if (mode && strcmp(mode, "vc") == 0) {
            Class vcClass = NSClassFromString(@"DBStatusBarViewController");
            id config = [(IOSCarPlayEnvironment *)environment environmentConfiguration];
            UIViewController *vc = ((UIViewController *(*)(id, SEL, id, id, NSUInteger, id))objc_msgSend)(
                [vcClass alloc], NSSelectorFromString(@"initWithStateProvider:dataBroadcaster:layout:environmentConfiguration:"),
                stateProvider, broadcaster, (NSUInteger)0, config);
            report([NSString stringWithFormat:@"nativebar.vc=%@", vc ? NSStringFromClass([vc class]) : @"nil"]);
            if (!vc) return nil;
            UIView *barView = nil;
            @try { barView = vc.view; }
            @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.loadexception=%@", e.reason]); }
            report([NSString stringWithFormat:@"nativebar.vc.view=%@", barView ? NSStringFromClass([barView class]) : @"nil"]);
            UIView *statusRoot = nil;
            @try { statusRoot = [vc valueForKey:@"statusBarView"]; } @catch (__unused NSException *e) {}
            report([NSString stringWithFormat:@"nativebar.vc.statusBarView=%@", statusRoot ? NSStringFromClass([statusRoot class]) : @"nil"]);
            @try {
                report([NSString stringWithFormat:@"nativebar.vc.ivars provider=%@ data=%@",
                    [vc valueForKey:@"stateProvider"], [vc valueForKey:@"dataBroadcaster"]]);
            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.ivarsex=%@", e.reason]); }
            @try {
                report([NSString stringWithFormat:@"nativebar.wrap.ivars inproc=%@ delegate=%@",
                    [statusRoot valueForKey:@"inProcessStateProvider"], [statusRoot valueForKey:@"additionalDataDelegate"]]);
            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.wrap.ivarsex=%@", e.reason]); }
            @try {
                SEL sub = NSSelectorFromString(@"_subscribeDataTypes");
                if ([vc respondsToSelector:sub]) {
                    ((void (*)(id, SEL))objc_msgSend)(vc, sub);
                    report(@"nativebar.vc.subscribed");
                }
                if ([vc respondsToSelector:@selector(viewWillAppear:)])
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, @selector(viewWillAppear:), NO);
                if ([vc respondsToSelector:@selector(viewDidAppear:)])
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(vc, @selector(viewDidAppear:), NO);
                report(@"nativebar.vc.appeared");
            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.lifecycleex=%@", e.reason]); }
            if ([barView isKindOfClass:UIView.class]) {
                barView.frame = CGRectMake(0, 0, 64, window.bounds.size.height);
                barView.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.6];
                [window addSubview:barView];
                [barView setNeedsLayout];
                [barView layoutIfNeeded];
                @try { [vc viewWillLayoutSubviews]; [vc viewDidLayoutSubviews]; }
                @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.layoutexception=%@", e.reason]); }
                IOSDumpViewBrief(barView, @"vc.view", 3);
            }
            if ([statusRoot isKindOfClass:UIView.class]) {
                statusRoot.frame = CGRectMake(0, 0, 64, 200);
                statusRoot.autoresizingMask = UIViewAutoresizingFlexibleHeight;
                [statusRoot setNeedsLayout];
                [statusRoot layoutIfNeeded];
                IOSDumpViewBrief(statusRoot, @"vc.statusBarView", 3);
                UIView *inner = [statusRoot valueForKey:@"statusBar"];
                report([NSString stringWithFormat:@"nativebar.vc.inner=%@", inner ? NSStringFromClass([inner class]) : @"nil"]);
                if ([inner isKindOfClass:UIView.class]) {
                    IOSDumpViewBrief(inner, @"vc.inner", 3);
                    @try {
                        report([NSString stringWithFormat:@"nativebar.vc.style=%@/%@/%@/%@",
                            [statusRoot valueForKey:@"currentStyle"], [statusRoot valueForKey:@"requestedResolvedStyle"],
                            [inner valueForKey:@"style"], [inner valueForKey:@"visualProviderClassName"]]);
                        @try {
                            IOSInstallCarPlayVisualProviderCompatibility();
                            Class vpClass = NSClassFromString(@"STUIStatusBarVisualProvider_CarPlayVertical");
                            SEL resetVP = NSSelectorFromString(@"resetVisualProvider");
                            if ([inner respondsToSelector:resetVP]) ((void (*)(id, SEL))objc_msgSend)(inner, resetVP);
                            SEL setVPC = NSSelectorFromString(@"_setVisualProviderClass:");
                            if ([inner respondsToSelector:setVPC]) ((void (*)(id, SEL, Class))objc_msgSend)(inner, setVPC, vpClass);
                            SEL setVN = NSSelectorFromString(@"_setVisualProviderClassName:");
                            if ([inner respondsToSelector:setVN]) ((void (*)(id, SEL, id))objc_msgSend)(inner, setVN, @"STUIStatusBarVisualProvider_CarPlayVertical");
                            SEL prepSel = NSSelectorFromString(@"_prepareVisualProviderIfNeeded");
                            if ([inner respondsToSelector:prepSel]) ((void (*)(id, SEL))objc_msgSend)(inner, prepSel);
                            SEL rein = NSSelectorFromString(@"reinitializeStatusBar");
                            Method rm = class_getInstanceMethod([inner class], rein);
                            report([NSString stringWithFormat:@"nativebar.vc.reinit enc=%s", rm ? method_getTypeEncoding(rm) : "none"]);
                            if (rm) ((void (*)(id, SEL))objc_msgSend)(inner, rein);
                            [inner setNeedsLayout];
                            [inner layoutIfNeeded];
                            [statusRoot setNeedsLayout];
                            [statusRoot layoutIfNeeded];
                            [barView setNeedsLayout];
                            [barView layoutIfNeeded];
                            id vp = [inner valueForKey:@"visualProvider"];
                            report([NSString stringWithFormat:@"nativebar.vc.vp=%@ class=%@ frame=%.0fx%.0f",
                                vp, [inner valueForKey:@"visualProviderClassName"],
                                inner.frame.size.width, inner.frame.size.height]);
                            @try {
                                report([NSString stringWithFormat:@"nativebar.vc.vp.regions time=%@ pill=%@ radar=%@",
                                    [vp valueForKey:@"timeRegion"], [vp valueForKey:@"pillRegionCoordinator"],
                                    [vp valueForKey:@"radarRegion"]]);
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.vp.regionsex=%@", e.reason]); }
                            IOSDumpViewBrief(inner, @"vc.inner.aftervp", 3);
                            @try {
                                SEL uri = NSSelectorFromString(@"_updateRegionItems");
                                Method um = class_getInstanceMethod([inner class], uri);
                                report([NSString stringWithFormat:@"nativebar.vc._updateRegionItems enc=%s", um ? method_getTypeEncoding(um) : "none"]);
                                if (um) {
                                    ((void (*)(id, SEL))objc_msgSend)(inner, uri);
                                    report([NSString stringWithFormat:@"nativebar.vc.regions=%@", [inner valueForKey:@"regions"]]);
                                    @try {
                                        id regs = [inner valueForKey:@"regions"];
                                        if ([regs isKindOfClass:[NSDictionary class]]) {
                                            for (id k in [regs allKeys]) {
                                                id r = [regs objectForKey:k];
                                                report([NSString stringWithFormat:@"nativebar.vc.region key=%@ obj=%@ enabled=%@ content=%@", k, r, [r valueForKey:@"enabled"], [r valueForKey:@"contentView"]]);
                                            }
                                        }
                                    } @catch (NSException *ex) { report([NSString stringWithFormat:@"nativebar.regiondump.ex=%@", ex.reason]); }
                                }
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.updateRegionItems.ex=%@", e.reason]); }
                            IOSPopulateNativeStatusData(stateProvider);
                            @try {
                                SEL upd = NSSelectorFromString(@"updateStatusBarData");
                                if ([stateProvider respondsToSelector:upd]) ((void (*)(id, SEL))objc_msgSend)(stateProvider, upd);
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.update.ex=%@", e.reason]); }
                            @try {
                                report([NSString stringWithFormat:@"nativebar.provider.data battery=%@ wifi=%@",
                                    [stateProvider valueForKey:@"batteryData"], [stateProvider valueForKey:@"wifiData"]]);
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.provider.dataex=%@", e.reason]); }
                            @try {
                                report([NSString stringWithFormat:@"nativebar.provider.time=%@ battery=%@ wifi=%@ timer=%@ hasTime=%@",
                                    [stateProvider valueForKey:@"cachedTimeString"], [stateProvider valueForKey:@"batteryData"],
                                    [stateProvider valueForKey:@"wifiData"], [stateProvider valueForKey:@"timeUpdateTimer"],
                                    [stateProvider valueForKey:@"hasSetupTime"]]);
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.provider.ex=%@", e.reason]); }
                            @try {
                                SEL getSel = NSSelectorFromString(@"getStatusBarData:");
                                uint8_t dataBuf[4096];
                                memset(dataBuf, 0, sizeof(dataBuf));
                                if ([stateProvider respondsToSelector:getSel])
                                    ((void (*)(id, SEL, void *))objc_msgSend)(stateProvider, getSel, dataBuf);
                                SEL postSel = NSSelectorFromString(@"statusBarStateProvider:didPostStatusBarData:withActions:");
                                report([NSString stringWithFormat:@"nativebar.data.buf.time=%.16s", (const char *)dataBuf]);
                                if ([statusRoot respondsToSelector:postSel])
                                    ((void (*)(id, SEL, id, void *, NSUInteger))objc_msgSend)(statusRoot, postSel, stateProvider, dataBuf, (NSUInteger)0);
                                SEL force = NSSelectorFromString(@"forceUpdateData:");
                                if ([statusRoot respondsToSelector:force]) ((void (*)(id, SEL, BOOL))objc_msgSend)(statusRoot, force, YES);
                                report(@"nativebar.data.pushed");
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.data.ex=%@", e.reason]); }
                            [inner setNeedsLayout];
                            [inner layoutIfNeeded];
                            [statusRoot setNeedsLayout];
                            [statusRoot layoutIfNeeded];
                            [barView setNeedsLayout];
                            [barView layoutIfNeeded];
                            report([NSString stringWithFormat:@"nativebar.vc.vp=%@ class=%@ frame=%.0fx%.0f",
                                [inner valueForKey:@"visualProvider"], [inner valueForKey:@"visualProviderClassName"],
                                inner.frame.size.width, inner.frame.size.height]);
                            IOSDumpViewBrief(inner, @"vc.inner.aftervp", 3);
                            @try {
                                id items = [inner valueForKey:@"items"];
                                report([NSString stringWithFormat:@"nativebar.vc.items=%@", [items isKindOfClass:NSDictionary.class] ? [((NSDictionary *)items).allKeys componentsJoinedByString:@","] : items]);
                            } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.itemsex=%@", e.reason]); }
                        } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.vpexception=%@", e.reason]); }
                        id items = [inner valueForKey:@"items"];
                        report([NSString stringWithFormat:@"nativebar.vc.items=%@", [items isKindOfClass:NSDictionary.class] ? [((NSDictionary *)items).allKeys componentsJoinedByString:@","] : items]);
                        UIView *fg = [inner valueForKey:@"foregroundView"];
                        if ([fg isKindOfClass:UIView.class]) IOSDumpViewBrief(fg, @"vc.foreground", 2);
                    } @catch (NSException *e) { report([NSString stringWithFormat:@"nativebar.vc.prope=%@", e.reason]); }
                }
            }
            return nil;
        }
        report(@"nativebar.init.begin");
        dock = [(IOSDBDockRootViewController *)[dockClass alloc] initWithEnvironment:environment layout:0
                    layoutEngine:((IOSCarPlayEnvironment *)environment).layoutEngine iconProvider:nil stateProvider:stateProvider dataBroadcaster:broadcaster];
        report(@"nativebar.init.end");
    } @catch (NSException *e) {
        report([NSString stringWithFormat:@"nativebar.dock.exception %@", e.reason]);
        return nil;
    }
    if (!dock) { report(@"nativebar.dock.nil"); return nil; }
    report(@"nativebar.step addParent.begin");
    [root addChildViewController:dock];
    report(@"nativebar.step addParent.end");
    report(@"nativebar.step view.begin");
    UIView *dockView = dock.view;
    report([NSString stringWithFormat:@"nativebar.step view.end=%@", dockView ? NSStringFromClass([dockView class]) : @"nil"]);
    if (!dockView) return dock;
    dockView.frame = CGRectMake(0, 0, 64, window.bounds.size.height);
    dockView.backgroundColor = [UIColor clearColor];
    [window addSubview:dockView];
    report(@"nativebar.step addSubview.end");
    [dock didMoveToParentViewController:root];
    [dockView setNeedsLayout];
    [dockView layoutIfNeeded];
    [dock viewWillLayoutSubviews];
    report(@"nativebar.step layout.end");
    report([NSString stringWithFormat:@"nativebar.dock class=%@ frame=%.0fx%.0f subviews=%lu", NSStringFromClass([dock class]),
            dock.view.frame.size.width, dock.view.frame.size.height, (unsigned long)dock.view.subviews.count]);
    NSMutableArray *dockChildren = [NSMutableArray array];
    for (UIView *v in dock.view.subviews) [dockChildren addObject:NSStringFromClass([v class])];
    report([NSString stringWithFormat:@"nativebar.dock.children=%@", [dockChildren componentsJoinedByString:@","]]);
    UIViewController *status = nil;
    @try { status = [dock valueForKey:@"statusBarViewController"]; } @catch (__unused NSException *e) {}
    report([NSString stringWithFormat:@"nativebar.status.vc=%@", status ? NSStringFromClass([status class]) : @"nil"]);
    if (status) {
        [status loadViewIfNeeded];
        id statusRoot = nil;
        @try { statusRoot = [status valueForKey:@"statusBarView"]; } @catch (__unused NSException *e) {}
        report([NSString stringWithFormat:@"nativebar.status.root=%@", [statusRoot isKindOfClass:UIView.class] ? NSStringFromClass([statusRoot class]) : @"nil"]);
        if ([statusRoot isKindOfClass:UIView.class]) {
            IOSDumpViewBrief(statusRoot, @"statusRoot", 2);
            UIView *rootView = statusRoot;
            report([NSString stringWithFormat:@"nativebar.status.root.bounds=%.0fx%.0f", rootView.bounds.size.width, rootView.bounds.size.height]);
        }
        @try { id data = [status valueForKey:@"dataBroadcaster"]; report([NSString stringWithFormat:@"nativebar.status.dataBroadcaster=%@", data ? NSStringFromClass([data class]) : @"nil"]); } @catch (__unused NSException *e) {}
        @try { id provider = [status valueForKey:@"stateProvider"]; report([NSString stringWithFormat:@"nativebar.status.stateProvider=%@", provider ? NSStringFromClass([provider class]) : @"nil"]); } @catch (__unused NSException *e) {}
    }
    return dock;
}


// ---------------------------------------------------------------------------
// CarPlay Today widgets: real map tiles, real weather and real calendar data.
// The native DBTodayViewController provides the three glass widget cards; this
// fills the map, weather and calendar cards with live content without needing
// WidgetKit extension processes.

static UIViewController *IOSFindViewControllerContaining(UIViewController *vc, NSString *needle, int depth) {
    if (!vc || depth > 8) return nil;
    if ([NSStringFromClass([vc class]) containsString:needle]) return vc;
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = IOSFindViewControllerContaining(child, needle, depth + 1);
        if (found) return found;
    }
    if (vc.presentedViewController) {
        UIViewController *found = IOSFindViewControllerContaining(vc.presentedViewController, needle, depth + 1);
        if (found) return found;
    }
    return nil;
}

static double CRMapWorldX(double lon, double n) {
    return (lon + 180.0) / 360.0 * n * 256.0;
}
static double CRMapWorldY(double lat, double n) {
    double rad = lat * M_PI / 180.0;
    return (1.0 - log(tan(rad) + 1.0 / cos(rad)) / M_PI) / 2.0 * n * 256.0;
}
static double CRMapLonFromX(double x, double n) {
    return x / (n * 256.0) * 360.0 - 180.0;
}
static double CRMapLatFromY(double y, double n) {
    double m = 1.0 - 2.0 * y / (n * 256.0);
    return atan(sinh(m * M_PI)) * 180.0 / M_PI;
}

@interface CRMapTileView : UIView
@property (nonatomic, assign) CLLocationCoordinate2D centerCoordinate;
@property (nonatomic, assign) NSInteger zoomLevel;
@property (nonatomic, strong) CLLocation *userLocation;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImage *> *tileImages;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIImageView *> *tileViews;
@property (nonatomic, strong) NSMutableSet<NSString *> *loadingTiles;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *failedTiles;
@property (nonatomic, strong) UIView *locationMarker;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *creditLabel;
@property (nonatomic, assign) BOOL loadedAnyTile;
@property (nonatomic, copy) NSString *tileURLTemplate;
@end

@implementation CRMapTileView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _zoomLevel = 15;
        _tileImages = [NSMutableDictionary dictionary];
        _tileViews = [NSMutableDictionary dictionary];
        _loadingTiles = [NSMutableSet set];
        _failedTiles = [NSMutableDictionary dictionary];
        _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration];
        self.backgroundColor = [UIColor colorWithRed:0.91 green:0.90 blue:0.87 alpha:1.0];
        self.clipsToBounds = YES;
        _locationMarker = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 16, 16)];
        _locationMarker.backgroundColor = [UIColor colorWithRed:0.0 green:0.48 blue:1.0 alpha:1.0];
        _locationMarker.layer.cornerRadius = 8;
        _locationMarker.layer.borderWidth = 3;
        _locationMarker.layer.borderColor = UIColor.whiteColor.CGColor;
        _locationMarker.layer.shadowColor = UIColor.blackColor.CGColor;
        _locationMarker.layer.shadowOpacity = 0.25;
        _locationMarker.layer.shadowRadius = 3;
        _locationMarker.layer.shadowOffset = CGSizeMake(0, 1);
        _locationMarker.hidden = YES;
        [self addSubview:_locationMarker];
        _statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _statusLabel.text = @"定位中…";
        _statusLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _statusLabel.textColor = [UIColor secondaryLabelColor];
        _statusLabel.textAlignment = NSTextAlignmentCenter;
        _statusLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.78];
        _statusLabel.layer.cornerRadius = 12;
        _statusLabel.layer.masksToBounds = YES;
        [self addSubview:_statusLabel];
        _creditLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        NSDictionary *source = [NSDictionary dictionaryWithContentsOfFile:
            @"/private/var/mobile/Library/Preferences/dev.iosruntime.carplay-map.plist"];
        _tileURLTemplate = [source[@"TileURLTemplate"] isKindOfClass:NSString.class] ? source[@"TileURLTemplate"] : nil;
        _creditLabel.text = [source[@"Attribution"] isKindOfClass:NSString.class] ? source[@"Attribution"] : @"";
        _creditLabel.font = [UIFont systemFontOfSize:9 weight:UIFontWeightMedium];
        _creditLabel.textColor = [UIColor colorWithWhite:0.2 alpha:0.75];
        _creditLabel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.55];
        _creditLabel.textAlignment = NSTextAlignmentCenter;
        _creditLabel.layer.cornerRadius = 4;
        _creditLabel.layer.masksToBounds = YES;
        _creditLabel.hidden = YES;
        [self addSubview:_creditLabel];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.maximumNumberOfTouches = 1;
        [self addGestureRecognizer:pan];
        UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
        doubleTap.numberOfTapsRequired = 2;
        [self addGestureRecognizer:doubleTap];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.statusLabel.frame = CGRectMake((self.bounds.size.width - 96) / 2.0,
                                        (self.bounds.size.height - 26) / 2.0, 96, 26);
    CGFloat creditWidth = MIN(MAX(46, [self.creditLabel sizeThatFits:CGSizeMake(CGFLOAT_MAX, 14)].width + 8),
                              MAX(0, self.bounds.size.width - 16));
    self.creditLabel.frame = CGRectMake(8, self.bounds.size.height - 22, creditWidth, 14);
    [self updateTileLayout];
}
- (void)setUserLocation:(CLLocation *)location {
    if (!location) return;
    _userLocation = location;
    self.centerCoordinate = location.coordinate;
    self.statusLabel.hidden = YES;
    [self updateTileLayout];
    report([NSString stringWithFormat:@"widget.map.location lat=%.5f lon=%.5f", location.coordinate.latitude, location.coordinate.longitude]);
}
- (NSInteger)tileZoom {
    return MAX(3, MIN(18, self.zoomLevel));
}
- (void)updateTileLayout {
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height;
    if (width <= 1 || height <= 1) return;
    if (!CLLocationCoordinate2DIsValid(self.centerCoordinate) || (self.centerCoordinate.latitude == 0 && self.centerCoordinate.longitude == 0)) {
        self.locationMarker.hidden = YES;
        return;
    }
    if (!self.tileURLTemplate.length) {
        self.locationMarker.hidden = self.userLocation == nil;
        self.locationMarker.center = CGPointMake(width / 2.0, height / 2.0);
        return;
    }
    double n = pow(2.0, (double)[self tileZoom]);
    double cx = CRMapWorldX(self.centerCoordinate.longitude, n);
    double cy = CRMapWorldY(self.centerCoordinate.latitude, n);
    double left = cx - width / 2.0, top = cy - height / 2.0;
    NSInteger minX = (NSInteger)floor(left / 256.0), maxX = (NSInteger)floor((left + width) / 256.0);
    NSInteger minY = (NSInteger)floor(top / 256.0), maxY = (NSInteger)floor((top + height) / 256.0);
    NSMutableSet<NSString *> *active = [NSMutableSet set];
    NSDate *now = [NSDate date];
    for (NSInteger ty = minY; ty <= maxY; ty++) {
        if (ty < 0 || ty >= (NSInteger)n) continue;
        for (NSInteger tx = minX; tx <= maxX; tx++) {
            NSInteger wrappedX = ((tx % (NSInteger)n) + (NSInteger)n) % (NSInteger)n;
            NSString *key = [NSString stringWithFormat:@"%ld/%ld/%ld", (long)[self tileZoom], (long)wrappedX, (long)ty];
            [active addObject:key];
            UIImageView *tile = self.tileViews[key];
            if (!tile) {
                tile = [[UIImageView alloc] initWithFrame:CGRectZero];
                tile.contentMode = UIViewContentModeScaleToFill;
                tile.backgroundColor = [UIColor colorWithWhite:0.93 alpha:1.0];
                self.tileViews[key] = tile;
                [self insertSubview:tile atIndex:0];
            }
            tile.frame = CGRectMake((CGFloat)(tx * 256 - left), (CGFloat)(ty * 256 - top), 256.5, 256.5);
            UIImage *image = self.tileImages[key];
            if (image) {
                tile.image = image;
            } else {
                NSDate *failed = self.failedTiles[key];
                if ([self.loadingTiles containsObject:key]) continue;
                if (failed && [now timeIntervalSinceDate:failed] < 8.0) continue;
                [self.loadingTiles addObject:key];
                NSString *address = [self.tileURLTemplate stringByReplacingOccurrencesOfString:@"{x}"
                    withString:[NSString stringWithFormat:@"%ld", (long)wrappedX]];
                address = [address stringByReplacingOccurrencesOfString:@"{y}"
                    withString:[NSString stringWithFormat:@"%ld", (long)ty]];
                address = [address stringByReplacingOccurrencesOfString:@"{z}"
                    withString:[NSString stringWithFormat:@"%ld", (long)[self tileZoom]]];
                NSURL *url = [NSURL URLWithString:address];
                if (!url) { [self.loadingTiles removeObject:key]; continue; }
                __weak CRMapTileView *weakSelf = self;
                [[self.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                    (void)response;
                    UIImage *tileImage = (!error && data.length) ? [UIImage imageWithData:data] : nil;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        CRMapTileView *strong = weakSelf;
                        if (!strong) return;
                        [strong.loadingTiles removeObject:key];
                        if (tileImage) {
                            strong.tileImages[key] = tileImage;
                            strong.failedTiles[key] = nil;
                            if (!strong.loadedAnyTile) {
                                strong.loadedAnyTile = YES;
                                strong.creditLabel.hidden = !strong.creditLabel.text.length;
                                report(@"widget.map.tile.loaded");
                            }
                            UIImageView *tileView = strong.tileViews[key];
                            if (tileView) tileView.image = tileImage;
                        } else {
                            strong.failedTiles[key] = [NSDate date];
                            report([NSString stringWithFormat:@"widget.map.tile.error code=%ld %@",
                                    (long)error.code, error.localizedDescription ?: @"bad image"]);
                        }
                    });
                }] resume];
            }
        }
    }
    for (NSString *key in self.tileViews.allKeys) {
        if (![active containsObject:key]) {
            [self.tileViews[key] removeFromSuperview];
            [self.tileViews removeObjectForKey:key];
        }
    }
    self.locationMarker.hidden = self.userLocation == nil;
    if (self.userLocation) {
        double ux = CRMapWorldX(self.userLocation.coordinate.longitude, n);
        double uy = CRMapWorldY(self.userLocation.coordinate.latitude, n);
        self.locationMarker.center = CGPointMake((CGFloat)(ux - left), (CGFloat)(uy - top));
    }
}
- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (!CLLocationCoordinate2DIsValid(self.centerCoordinate)) return;
    CGPoint translation = [pan translationInView:self];
    [pan setTranslation:CGPointZero inView:self];
    if (fabs(translation.x) < 0.01 && fabs(translation.y) < 0.01) return;
    double n = pow(2.0, (double)[self tileZoom]);
    double cx = CRMapWorldX(self.centerCoordinate.longitude, n);
    double cy = CRMapWorldY(self.centerCoordinate.latitude, n);
    cx -= translation.x;
    cy -= translation.y;
    double maxPixel = n * 256.0;
    cy = MAX(0.0, MIN(maxPixel - 1.0, cy));
    self.centerCoordinate = CLLocationCoordinate2DMake(CRMapLatFromY(cy, n), CRMapLonFromX(cx, n));
    [self updateTileLayout];
}
- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    (void)tap;
    self.zoomLevel = self.zoomLevel >= 17 ? 14 : MIN(17, self.zoomLevel + 1);
    [self updateTileLayout];
}
@end

@class CRWeatherWidgetView, CRCalendarWidgetView, CRCarPlayWidgetHost;

@interface CRWeatherWidgetView : UIView
@property (nonatomic, strong) UILabel *cityLabel;
@property (nonatomic, strong) UILabel *tempLabel;
@property (nonatomic, strong) UILabel *conditionLabel;
@property (nonatomic, strong) UILabel *highLowLabel;
@property (nonatomic, strong) UIImageView *symbolView;
- (void)setLoadingState;
- (void)setUnavailableState;
- (void)setTemperature:(double)temperature condition:(NSString *)condition symbol:(NSString *)symbol
             high:(double)high low:(double)low city:(NSString *)city tint:(UIColor *)tint;
@end

@implementation CRWeatherWidgetView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        _cityLabel = [[UILabel alloc] init];
        _cityLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _cityLabel.textColor = UIColor.labelColor;
        _cityLabel.textAlignment = NSTextAlignmentRight;
        _tempLabel = [[UILabel alloc] init];
        _tempLabel.font = [UIFont systemFontOfSize:38 weight:UIFontWeightMedium];
        _tempLabel.textColor = UIColor.labelColor;
        _conditionLabel = [[UILabel alloc] init];
        _conditionLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        _conditionLabel.textColor = UIColor.secondaryLabelColor;
        _highLowLabel = [[UILabel alloc] init];
        _highLowLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightRegular];
        _highLowLabel.textColor = UIColor.secondaryLabelColor;
        _highLowLabel.textAlignment = NSTextAlignmentRight;
        _symbolView = [[UIImageView alloc] init];
        _symbolView.contentMode = UIViewContentModeScaleAspectFit;
        _symbolView.tintColor = UIColor.systemOrangeColor;
        [self addSubview:_symbolView];
        [self addSubview:_tempLabel];
        [self addSubview:_cityLabel];
        [self addSubview:_conditionLabel];
        [self addSubview:_highLowLabel];
        [self setLoadingState];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.symbolView.frame = CGRectMake(14, 14, 34, 34);
    self.tempLabel.frame = CGRectMake(54, 6, w - 122, 44);
    self.cityLabel.frame = CGRectMake(w - 120, 12, 108, 16);
    self.highLowLabel.frame = CGRectMake(w - 120, 30, 108, 14);
    self.conditionLabel.frame = CGRectMake(14, h - 34, w - 28, 20);
}
- (void)setLoadingState {
    self.tempLabel.text = @"--°";
    self.conditionLabel.text = @"天气加载中…";
    self.highLowLabel.text = @"";
    self.cityLabel.text = @"当前位置";
    self.symbolView.image = [UIImage systemImageNamed:@"cloud.fill"];
    self.symbolView.tintColor = UIColor.tertiaryLabelColor;
}
- (void)setUnavailableState {
    self.tempLabel.text = @"--°";
    self.conditionLabel.text = @"天气暂不可用";
    self.highLowLabel.text = @"";
    self.symbolView.image = [UIImage systemImageNamed:@"cloud.fill"];
    self.symbolView.tintColor = UIColor.tertiaryLabelColor;
}
- (void)setTemperature:(double)temperature condition:(NSString *)condition symbol:(NSString *)symbol
             high:(double)high low:(double)low city:(NSString *)city tint:(UIColor *)tint {
    self.tempLabel.text = [NSString stringWithFormat:@"%.0f°", temperature];
    self.conditionLabel.text = condition;
    self.highLowLabel.text = [NSString stringWithFormat:@"最高 %.0f°  最低 %.0f°", high, low];
    self.cityLabel.text = city;
    self.symbolView.image = (symbol.length && [UIImage systemImageNamed:symbol]) ? [UIImage systemImageNamed:symbol] : [UIImage systemImageNamed:@"cloud.fill"];
    self.symbolView.tintColor = tint ?: UIColor.systemBlueColor;
}
@end

@interface CRCalendarWidgetView : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) NSMutableArray<UILabel *> *weekdayLabels;
@property (nonatomic, strong) NSMutableArray<UILabel *> *dayLabels;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation CRCalendarWidgetView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        _titleLabel.textColor = UIColor.labelColor;
        _timeLabel = [[UILabel alloc] init];
        _timeLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
        _timeLabel.textColor = UIColor.secondaryLabelColor;
        _timeLabel.textAlignment = NSTextAlignmentRight;
        _weekdayLabels = [NSMutableArray array];
        _dayLabels = [NSMutableArray array];
        NSArray<NSString *> *weekdays = @[@"一", @"二", @"三", @"四", @"五", @"六", @"日"];
        for (NSString *day in weekdays) {
            UILabel *label = [[UILabel alloc] init];
            label.text = day;
            label.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
            label.textColor = UIColor.tertiaryLabelColor;
            label.textAlignment = NSTextAlignmentCenter;
            [self addSubview:label];
            [_weekdayLabels addObject:label];
        }
        for (NSInteger i = 0; i < 42; i++) {
            UILabel *label = [[UILabel alloc] init];
            label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
            label.textColor = UIColor.labelColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.layer.cornerRadius = 10;
            label.layer.masksToBounds = YES;
            [self addSubview:label];
            [_dayLabels addObject:label];
        }
        [self addSubview:_titleLabel];
        [self addSubview:_timeLabel];
        [self refresh];
        __weak CRCalendarWidgetView *weakSelf = self;
        _timer = [NSTimer scheduledTimerWithTimeInterval:30.0 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            [weakSelf refresh];
        }];
    }
    return self;
}
- (void)dealloc {
    [_timer invalidate];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.titleLabel.frame = CGRectMake(14, 10, w * 0.55, 20);
    self.timeLabel.frame = CGRectMake(w * 0.45, 10, w * 0.55 - 14, 20);
    CGFloat cellW = (w - 20) / 7.0;
    for (NSInteger i = 0; i < 7; i++) self.weekdayLabels[i].frame = CGRectMake(10 + i * cellW, 36, cellW, 16);
    CGFloat cellH = MIN(25.0, (h - 86) / 6.0);
    for (NSInteger i = 0; i < 42; i++) {
        NSInteger row = i / 7, col = i % 7;
        self.dayLabels[i].frame = CGRectMake(10 + col * cellW + (cellW - 22) / 2.0,
                                             56 + row * cellH, 22, 22);
    }
}
- (void)refresh {
    NSDate *now = [NSDate date];
    NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    calendar.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    calendar.firstWeekday = 2;
    NSDateComponents *nowComp = [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay | NSCalendarUnitWeekday | NSCalendarUnitHour | NSCalendarUnitMinute fromDate:now];
    self.titleLabel.text = [NSString stringWithFormat:@"%ld年%ld月", (long)nowComp.year, (long)nowComp.month];
    self.timeLabel.text = [NSString stringWithFormat:@"%02ld:%02ld", (long)nowComp.hour, (long)nowComp.minute];
    NSDateComponents *firstComp = [[NSDateComponents alloc] init];
    firstComp.year = nowComp.year; firstComp.month = nowComp.month; firstComp.day = 1;
    NSDate *firstDate = [calendar dateFromComponents:firstComp];
    NSDateComponents *firstWeekdayComp = [calendar components:NSCalendarUnitWeekday fromDate:firstDate];
    NSInteger firstIndex = (firstWeekdayComp.weekday + 5) % 7; // Monday = 0
    NSRange days = [calendar rangeOfUnit:NSCalendarUnitDay inUnit:NSCalendarUnitMonth forDate:firstDate];
    for (NSInteger i = 0; i < 42; i++) {
        UILabel *label = self.dayLabels[i];
        NSInteger dayNumber = i - firstIndex + 1;
        if (dayNumber >= 1 && dayNumber <= (NSInteger)days.length) {
            label.hidden = NO;
            label.text = [NSString stringWithFormat:@"%ld", (long)dayNumber];
            BOOL isToday = (dayNumber == (NSInteger)nowComp.day);
            label.backgroundColor = isToday ? UIColor.systemBlueColor : UIColor.clearColor;
            label.textColor = isToday ? UIColor.whiteColor : UIColor.labelColor;
            label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:isToday ? UIFontWeightSemibold : UIFontWeightRegular];
        } else {
            label.hidden = YES;
            label.text = nil;
        }
    }
}
@end

static NSString *CRWeatherConditionText(int code) {
    if (code == 0) return @"晴";
    if (code == 1 || code == 2) return @"多云";
    if (code == 3) return @"阴";
    if (code == 45 || code == 48) return @"有雾";
    if (code >= 51 && code <= 57) return @"毛毛雨";
    if (code >= 61 && code <= 67) return @"雨";
    if (code >= 71 && code <= 77) return @"雪";
    if (code >= 80 && code <= 82) return @"阵雨";
    if (code == 85 || code == 86) return @"阵雪";
    if (code >= 95) return @"雷雨";
    return @"多云";
}
static NSString *CRWeatherSymbolName(int code, UIColor **tintOut) {
    UIColor *tint = UIColor.systemBlueColor;
    NSString *symbol = @"cloud.fill";
    if (code == 0) { symbol = @"sun.max.fill"; tint = UIColor.systemOrangeColor; }
    else if (code == 1 || code == 2) { symbol = @"cloud.sun.fill"; tint = UIColor.systemOrangeColor; }
    else if (code == 3) { symbol = @"cloud.fill"; tint = UIColor.systemGrayColor; }
    else if (code == 45 || code == 48) { symbol = @"cloud.fog.fill"; tint = UIColor.systemGrayColor; }
    else if (code >= 51 && code <= 57) { symbol = @"cloud.drizzle.fill"; tint = UIColor.systemBlueColor; }
    else if (code >= 61 && code <= 67) { symbol = @"cloud.rain.fill"; tint = UIColor.systemBlueColor; }
    else if (code >= 71 && code <= 77) { symbol = @"cloud.snow.fill"; tint = UIColor.systemTealColor; }
    else if (code >= 80 && code <= 82) { symbol = @"cloud.rain.fill"; tint = UIColor.systemBlueColor; }
    else if (code == 85 || code == 86) { symbol = @"cloud.snow.fill"; tint = UIColor.systemTealColor; }
    else if (code >= 95) { symbol = @"cloud.bolt.rain.fill"; tint = UIColor.systemPurpleColor; }
    if (tintOut) *tintOut = tint;
    return symbol;
}

@interface CRCarPlayWidgetHost : NSObject <CLLocationManagerDelegate>
@property (nonatomic, strong) CLLocationManager *locationManager;
@property (nonatomic, strong) CLLocation *lastLocation;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableArray<void (^)(CLLocation *)> *locationHandlers;
@property (nonatomic, strong) CRMapTileView *mapView;
@property (nonatomic, strong) CRWeatherWidgetView *weatherView;
@property (nonatomic, strong) CRCalendarWidgetView *calendarView;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL weatherRequested;
@property (nonatomic, assign) BOOL geocodeRequested;
@end

@implementation CRCarPlayWidgetHost
+ (instancetype)shared {
    static CRCarPlayWidgetHost *host;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        host = [[CRCarPlayWidgetHost alloc] init];
    });
    return host;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        _locationHandlers = [NSMutableArray array];
        _session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.defaultSessionConfiguration];
    }
    return self;
}
- (void)start {
    if (self.started) return;
    self.started = YES;
    self.locationManager = [[CLLocationManager alloc] init];
    self.locationManager.delegate = self;
    self.locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters;
    if ([self.locationManager respondsToSelector:@selector(requestWhenInUseAuthorization)]) {
        [self.locationManager requestWhenInUseAuthorization];
    }
    [self.locationManager startUpdatingLocation];
    report(@"widgets.location.started");
}
- (void)addLocationHandler:(void (^)(CLLocation *))handler {
    if (!handler) return;
    void (^copy)(CLLocation *) = [handler copy];
    [self.locationHandlers addObject:copy];
    if (self.lastLocation) copy(self.lastLocation);
}
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray<CLLocation *> *)locations {
    (void)manager;
    CLLocation *location = locations.lastObject;
    if (!location || !CLLocationCoordinate2DIsValid(location.coordinate)) return;
    if (self.lastLocation && [location.timestamp timeIntervalSinceDate:self.lastLocation.timestamp] < 1.0) return;
    self.lastLocation = location;
    for (void (^handler)(CLLocation *) in [self.locationHandlers copy]) handler(location);
    if (!self.weatherRequested) {
        self.weatherRequested = YES;
        [self fetchWeatherForLocation:location];
    }
    if (!self.geocodeRequested) {
        self.geocodeRequested = YES;
        [self reverseGeocodeLocation:location];
    }
}
- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    (void)manager;
    report([NSString stringWithFormat:@"widgets.location.error code=%ld %@", (long)error.code, error.localizedDescription ?: @""]);
}
- (void)reverseGeocodeLocation:(CLLocation *)location {
    NSString *urlString = [NSString stringWithFormat:
        @"https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=%.5f&lon=%.5f&accept-language=zh-CN&zoom=10",
        location.coordinate.latitude, location.coordinate.longitude];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 8.0;
    [request setValue:@"AndroidRuntime-CarPlay/1.0" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"zh-CN,zh;q=0.9" forHTTPHeaderField:@"Accept-Language"];
    __weak CRCarPlayWidgetHost *weakSelf = self;
    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)response;
        CRCarPlayWidgetHost *strong = weakSelf;
        if (!strong || !strong.weatherView || error || !data.length) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        NSDictionary *address = [json isKindOfClass:NSDictionary.class] ? json[@"address"] : nil;
        if (![address isKindOfClass:NSDictionary.class]) return;
        NSArray *keys = @[@"city", @"town", @"municipality", @"county", @"state"];
        NSString *city = nil;
        for (NSString *key in keys) {
            id value = address[key];
            if ([value isKindOfClass:NSString.class] && [value length]) { city = value; break; }
        }
        if (!city.length) return;
        report([NSString stringWithFormat:@"widget.geocode.city=%@", city]);
        dispatch_async(dispatch_get_main_queue(), ^{
            strong.weatherView.cityLabel.text = city;
            [strong.weatherView setNeedsLayout];
        });
    }] resume];
}
- (void)fetchWeatherForLocation:(CLLocation *)location {
    if (!self.weatherView) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [self.weatherView setLoadingState]; });
    NSString *urlString = [NSString stringWithFormat:
        @"https://api.open-meteo.com/v1/forecast?latitude=%.4f&longitude=%.4f&current=temperature_2m,weather_code&daily=temperature_2m_max,temperature_2m_min&timezone=auto&forecast_days=1",
        location.coordinate.latitude, location.coordinate.longitude];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) { dispatch_async(dispatch_get_main_queue(), ^{ [self.weatherView setUnavailableState]; }); return; }
    __weak CRCarPlayWidgetHost *weakSelf = self;
    [[self.session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        (void)response;
        CRCarPlayWidgetHost *strong = weakSelf;
        if (!strong || !strong.weatherView) return;
        id json = (!error && data.length) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSDictionary *current = [json isKindOfClass:NSDictionary.class] ? json[@"current"] : nil;
        NSDictionary *daily = [json isKindOfClass:NSDictionary.class] ? json[@"daily"] : nil;
        NSNumber *temperature = [current isKindOfClass:NSDictionary.class] ? current[@"temperature_2m"] : nil;
        NSNumber *code = [current isKindOfClass:NSDictionary.class] ? current[@"weather_code"] : nil;
        NSArray *maxArray = [daily isKindOfClass:NSDictionary.class] ? daily[@"temperature_2m_max"] : nil;
        NSArray *minArray = [daily isKindOfClass:NSDictionary.class] ? daily[@"temperature_2m_min"] : nil;
        if (![temperature isKindOfClass:NSNumber.class] || ![code isKindOfClass:NSNumber.class]) {
            report([NSString stringWithFormat:@"widget.weather.error %@", error ? error.localizedDescription : @"invalid response"]);
            dispatch_async(dispatch_get_main_queue(), ^{ [strong.weatherView setUnavailableState]; });
            return;
        }
        double high = ([maxArray.firstObject isKindOfClass:NSNumber.class]) ? [maxArray.firstObject doubleValue] : [temperature doubleValue];
        double low = ([minArray.firstObject isKindOfClass:NSNumber.class]) ? [minArray.firstObject doubleValue] : [temperature doubleValue];
        int weatherCode = [code intValue];
        UIColor *tint = nil;
        NSString *condition = CRWeatherConditionText(weatherCode);
        NSString *symbol = CRWeatherSymbolName(weatherCode, &tint);
        double temp = [temperature doubleValue];
        report([NSString stringWithFormat:@"widget.weather.updated temp=%.1f code=%d", temp, weatherCode]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [strong.weatherView setTemperature:temp condition:condition symbol:symbol high:high low:low
                                          city:strong.weatherView.cityLabel.text.length ? strong.weatherView.cityLabel.text : @"当前位置" tint:tint];
        });
    }] resume];
}
@end

static void IOSHideWidgetPlaceholders(UIView *view) {
    for (UIView *sub in view.subviews) {
        NSString *name = NSStringFromClass([sub class]);
        if ([name containsString:@"DBIconLayerView"] || [name containsString:@"UIActivityIndicatorView"]) {
            sub.hidden = YES;
        } else if ([name containsString:@"DBDashboardGlassView"]) {
            for (UIView *glassSub in sub.subviews) IOSHideWidgetPlaceholders(glassSub);
        } else if (sub.subviews.count) {
            IOSHideWidgetPlaceholders(sub);
        }
    }
}
static UIView *IOSWidgetContentContainer(UIView *card) {
    if (!card) return nil;
    IOSHideWidgetPlaceholders(card);
    UIView *container = [[UIView alloc] initWithFrame:card.bounds];
    container.backgroundColor = UIColor.clearColor;
    container.clipsToBounds = YES;
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    CGFloat radius = 16.0;
    for (UIView *sub in card.subviews) {
        if ([NSStringFromClass([sub class]) containsString:@"DBDashboardGlassView"]) {
            CGFloat r = sub.layer.cornerRadius;
            if (r > 0.5) radius = r;
            break;
        }
    }
    container.layer.cornerRadius = radius;
    container.layer.cornerCurve = kCACornerCurveContinuous;
    [card addSubview:container];
    return container;
}
static void IOSInstallCarPlayWidgets(UIViewController *root) {
    if (!root) return;
    UIViewController *today = IOSFindViewControllerContaining(root, @"DBTodayViewController", 0);
    if (!today || !today.isViewLoaded) {
        report(@"widgets.today.missing");
        return;
    }
    if (objc_getAssociatedObject(today.view, "runtime.carplay.widgets.installed")) return;
    UIViewController *mapVC = IOSFindViewControllerContaining(today, @"DBNavigationMapWidgetViewController", 0);
    UIViewController *topVC = IOSFindViewControllerContaining(today, @"DBNavigationInstructionWidgetViewController", 0);
    UIViewController *bottomVC = IOSFindViewControllerContaining(today, @"DBNowPlayingWidgetViewController", 0);
    if (!mapVC || !topVC || !bottomVC || !mapVC.isViewLoaded || !topVC.isViewLoaded || !bottomVC.isViewLoaded) {
        report([NSString stringWithFormat:@"widgets.controllers map=%d top=%d bottom=%d",
                mapVC != nil, topVC != nil, bottomVC != nil]);
        return;
    }
    UIView *mapContainer = IOSWidgetContentContainer(mapVC.view);
    UIView *topContainer = IOSWidgetContentContainer(topVC.view);
    UIView *bottomContainer = IOSWidgetContentContainer(bottomVC.view);
    if (!mapContainer || !topContainer || !bottomContainer) return;
    CRCarPlayWidgetHost *host = [CRCarPlayWidgetHost shared];
    CRMapTileView *mapView = [[CRMapTileView alloc] initWithFrame:mapContainer.bounds];
    mapView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [mapContainer addSubview:mapView];
    CRWeatherWidgetView *weatherView = [[CRWeatherWidgetView alloc] initWithFrame:topContainer.bounds];
    weatherView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [topContainer addSubview:weatherView];
    CRCalendarWidgetView *calendarView = [[CRCalendarWidgetView alloc] initWithFrame:bottomContainer.bounds];
    calendarView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [bottomContainer addSubview:calendarView];
    host.mapView = mapView;
    host.weatherView = weatherView;
    host.calendarView = calendarView;
    [host addLocationHandler:^(CLLocation *location) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [mapView setUserLocation:location];
        });
    }];
    [host start];
    objc_setAssociatedObject(today.view, "runtime.carplay.widgets.installed", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    report([NSString stringWithFormat:@"widgets.installed map=%.0fx%.0f weather=%.0fx%.0f calendar=%.0fx%.0f",
            mapContainer.bounds.size.width, mapContainer.bounds.size.height,
            topContainer.bounds.size.width, topContainer.bounds.size.height,
            bottomContainer.bounds.size.width, bottomContainer.bounds.size.height]);
}

static void IOSMarkDesktopReady(void) {
    report(@"desktop.ready");
}



static int IOSWifiIoctlGet(int fd, int type, int *value, void *data, uint32_t len) {
    struct IORuntimeA80211Req req;
    memset(&req, 0, sizeof(req));
    strncpy(req.if_name, "en0", sizeof(req.if_name) - 1);
    req.req_type = type;
    req.req_len = len;
    req.req_data = (uint64_t)(uintptr_t)data;
    if (ioctl(fd, 0xc02869c9u, &req) != 0) return -1;
    if (value) *value = req.req_val;
    return 0;
}
static int IOSWifiIoctlSet(int fd, int type, int value, void *data, uint32_t len) {
    struct IORuntimeA80211Req req;
    memset(&req, 0, sizeof(req));
    strncpy(req.if_name, "en0", sizeof(req.if_name) - 1);
    req.req_type = type;
    req.req_val = value;
    req.req_len = len;
    req.req_data = (uint64_t)(uintptr_t)data;
    return ioctl(fd, 0x802869c8u, &req);
}
struct IOSP2pInfo {
    uint32_t flags;
    uint32_t ssid_len;
    uint8_t ssid[32];
    uint8_t passphrase[64];
    uint8_t owner[6];
    uint8_t client[6];
    uint32_t frequency;
    uint32_t peer_count;
    char ifname[16];
};
static int IOSP2pCommand(const char *command) {
    int rc = -1;
    for (int attempt = 0; attempt < 60; attempt++) {
        errno = 0;
        rc = sysctlbyname("net.idroid.p2p", NULL, NULL, (void *)command, strlen(command));
        if (rc == 0) break;
        if (errno != ENOTCONN && errno != EAGAIN) break;
        usleep(250000);
    }
    return rc;
}
static void IOSP2pLogState(const char *tag) {
    struct IOSP2pInfo info;
    memset(&info, 0, sizeof(info));
    size_t len = sizeof(info);
    int rc = sysctlbyname("net.idroid.p2p", &info, &len, NULL, 0);
    char owner[20] = "-", client[20] = "-";
    if (rc == 0) {
        snprintf(owner, sizeof(owner), "%02x:%02x:%02x:%02x:%02x:%02x",
                 info.owner[0], info.owner[1], info.owner[2], info.owner[3], info.owner[4], info.owner[5]);
        snprintf(client, sizeof(client), "%02x:%02x:%02x:%02x:%02x:%02x",
                 info.client[0], info.client[1], info.client[2], info.client[3], info.client[4], info.client[5]);
        info.ssid[31] = 0;
        info.ifname[15] = 0;
    }
    size_t passLen = 0;
    while (passLen < sizeof(info.passphrase) && info.passphrase[passLen]) passLen++;
    report([NSString stringWithFormat:@"wifi.selftest.p2p.%@ rc=%d len=%zu flags=%u ssid=%s passLen=%zu iface=%s freq=%u peers=%u owner=%s client=%s",
            [NSString stringWithUTF8String:tag], rc, len, info.flags, (const char *)info.ssid,
            passLen, (const char *)info.ifname, info.frequency, info.peer_count, owner, client]);
}
static void IOSWifiSelfTestLogState(const char *tag) {
    NSDictionary<NSString *, NSString *> *host = IOSReadHostStatusFile();
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    int state = -1, mode = -1;
    if (fd >= 0) {
        IOSWifiIoctlGet(fd, 13, &state, NULL, 0);
        IOSWifiIoctlGet(fd, 15, &mode, NULL, 0);
        close(fd);
    }
    report([NSString stringWithFormat:@"wifi.selftest.%@ state=%d mode=%d host_powered=%@ host_connected=%@ rssi=%@",
            [NSString stringWithUTF8String:tag], state, mode,
            host[@"wifi_enabled"] ?: @"?", host[@"wifi_connected"] ?: @"?",
            host[@"wifi_rssi"] ?: @"?"]);
}
static DNSServiceRef gWirelessBrowseRef = NULL;
static char gWirelessBrowseName[256];
static volatile int gWirelessBrowseDone = 0;
static volatile int gWirelessBrowseError = 0;

static void wirelessBrowseCallback(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex,
                                   DNSServiceErrorType errorCode, const char *serviceName,
                                   const char *regtype, const char *replyDomain, void *context) {
    (void)sdRef; (void)interfaceIndex; (void)regtype; (void)replyDomain; (void)context;
    if (errorCode != kDNSServiceErr_NoError) {
        gWirelessBrowseError = (int)errorCode;
        gWirelessBrowseDone = 1;
        return;
    }
    if ((flags & kDNSServiceFlagsAdd) && serviceName && !gWirelessBrowseDone) {
        snprintf(gWirelessBrowseName, sizeof(gWirelessBrowseName), "%s", serviceName);
        gWirelessBrowseDone = 1;
    }
}

static DNSServiceRef gWirelessResolveRef = NULL;
static char gWirelessHost[256];
static char gWirelessTxt[512];
static uint16_t gWirelessPort = 0;
static volatile int gWirelessResolveDone = 0;
static volatile int gWirelessResolveError = 0;

static void wirelessResolveCallback(DNSServiceRef sdRef, DNSServiceFlags flags, uint32_t interfaceIndex,
                                    DNSServiceErrorType errorCode, const char *fullname,
                                    const char *hosttarget, uint16_t port, uint16_t txtLen,
                                    const unsigned char *txtRecord, void *context) {
    (void)sdRef; (void)flags; (void)interfaceIndex; (void)fullname; (void)context;
    if (errorCode != kDNSServiceErr_NoError) {
        gWirelessResolveError = (int)errorCode;
        gWirelessResolveDone = 1;
        return;
    }
    if (hosttarget) snprintf(gWirelessHost, sizeof(gWirelessHost), "%s", hosttarget);
    gWirelessPort = ntohs(port);
    size_t n = txtLen < sizeof(gWirelessTxt) - 1 ? txtLen : sizeof(gWirelessTxt) - 1;
    if (txtRecord && n) memcpy(gWirelessTxt, txtRecord, n);
    gWirelessTxt[n] = 0;
    gWirelessResolveDone = 1;
}

static void wirelessPump(DNSServiceRef ref, volatile int *done, int timeoutMs) {
    int fd = DNSServiceRefSockFD(ref);
    if (fd < 0) return;
    int waited = 0;
    while (!*done && waited < timeoutMs) {
        fd_set readfds;
        FD_ZERO(&readfds);
        FD_SET(fd, &readfds);
        struct timeval tv = {.tv_sec = 0, .tv_usec = 100000};
        int ready = select(fd + 1, &readfds, NULL, NULL, &tv);
        if (ready > 0 && FD_ISSET(fd, &readfds)) {
            if (DNSServiceProcessResult(ref) != kDNSServiceErr_NoError) {
                *done = 1;
                break;
            }
        }
        waited += 100;
    }
}

static void IOSWirelessSelfTest(void) {
    typedef kern_return_t (*BootstrapLookUp)(mach_port_t, const char *, mach_port_t *);
    BootstrapLookUp lookup = (BootstrapLookUp)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    mach_port_t bootstrap = MACH_PORT_NULL;
    if (lookup && task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS) {
        const char *names[] = {
            "com.apple.airplay.endpoint.xpc",
            "com.apple.carkit.sessionRequestHandler",
            "com.apple.airplay.receiver.services",
        };
        for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); ++i) {
            mach_port_t port = MACH_PORT_NULL;
            kern_return_t kr = lookup(bootstrap, names[i], &port);
            report([NSString stringWithFormat:@"wifi.selftest.wireless.service name=%s rc=%d",
                    names[i], kr]);
            if (kr == KERN_SUCCESS && MACH_PORT_VALID(port)) mach_port_deallocate(mach_task_self(), port);
        }
    }
    const char *typeEnv = getenv("RUNTIME_CARPLAY_BROWSE_TYPE");
    const char *type = typeEnv && *typeEnv ? typeEnv : "_carplay._tcp";
    if (DNSServiceBrowse(&gWirelessBrowseRef, 0, 0, type, "local.", wirelessBrowseCallback, NULL) != kDNSServiceErr_NoError) {
        report([NSString stringWithFormat:@"wifi.selftest.wireless.discovery.error type=%s", type]);
        return;
    }
    wirelessPump(gWirelessBrowseRef, &gWirelessBrowseDone, 6000);
    if (!gWirelessBrowseDone || gWirelessBrowseError || !gWirelessBrowseName[0]) {
        report([NSString stringWithFormat:@"wifi.selftest.wireless.discovery.empty type=%s err=%d",
                type, gWirelessBrowseError]);
        DNSServiceRefDeallocate(gWirelessBrowseRef);
        gWirelessBrowseRef = NULL;
        return;
    }
    report([NSString stringWithFormat:@"wifi.selftest.wireless.discovered type=%s name=%s",
            type, gWirelessBrowseName]);
    if (DNSServiceResolve(&gWirelessResolveRef, 0, 0, gWirelessBrowseName, type, "local.",
                          wirelessResolveCallback, NULL) != kDNSServiceErr_NoError) {
        report(@"wifi.selftest.wireless.resolve.error");
    } else {
        wirelessPump(gWirelessResolveRef, &gWirelessResolveDone, 6000);
        report([NSString stringWithFormat:@"wifi.selftest.wireless.resolved type=%s name=%s host=%s port=%u txt=%s err=%d",
                type, gWirelessBrowseName, gWirelessHost, gWirelessPort, gWirelessTxt, gWirelessResolveError]);
        DNSServiceRefDeallocate(gWirelessResolveRef);
        gWirelessResolveRef = NULL;
    }
    DNSServiceRefDeallocate(gWirelessBrowseRef);
    gWirelessBrowseRef = NULL;
    report(@"wifi.selftest.wireless.session waiting=no-vehicle");
}

static void IOSRunWifiSelfTest(void) {
    const char *mode = getenv("RUNTIME_CARPLAY_WIFI_SELFTEST");
    if (!mode || !*mode) return;
    @autoreleasepool {
        report([NSString stringWithFormat:@"wifi.selftest.start mode=%s", mode]);
        IOSWifiSelfTestLogState("before");
        if (!strcmp(mode, "ap")) {
            int fd = socket(AF_INET, SOCK_DGRAM, 0);
            if (fd >= 0) {
                int rc = IOSWifiIoctlSet(fd, 15, 3, NULL, 0);
                report([NSString stringWithFormat:@"wifi.selftest.ap.set rc=%d errno=%d", rc, errno]);
                close(fd);
            }
            sleep(4);
            IOSWifiSelfTestLogState("ap_on");
            fd = socket(AF_INET, SOCK_DGRAM, 0);
            if (fd >= 0) {
                int rc = IOSWifiIoctlSet(fd, 15, 1, NULL, 0);
                report([NSString stringWithFormat:@"wifi.selftest.sta.set rc=%d errno=%d", rc, errno]);
                close(fd);
            }
            sleep(2);
            IOSWifiSelfTestLogState("ap_off");
        } else if (!strcmp(mode, "p2p")) {
            IOSP2pLogState("before");
            int rc = IOSP2pCommand("discover");
            report([NSString stringWithFormat:@"wifi.selftest.p2p.discover rc=%d errno=%d", rc, errno]);
            sleep(3);
            IOSP2pLogState("discovering");
            rc = IOSP2pCommand("start-group DIRECT-xyRuntimeP2P carplay1234");
            report([NSString stringWithFormat:@"wifi.selftest.p2p.start rc=%d errno=%d", rc, errno]);
            for (int attempt = 0; attempt < 60; attempt++) {
                usleep(250000);
                struct IOSP2pInfo info;
                memset(&info, 0, sizeof(info));
                size_t len = sizeof(info);
                if (sysctlbyname("net.idroid.p2p", &info, &len, NULL, 0) == 0 && (info.flags & 1)) break;
            }
            IOSP2pLogState("group");
            rc = IOSP2pCommand("query");
            report([NSString stringWithFormat:@"wifi.selftest.p2p.query rc=%d errno=%d", rc, errno]);
            sleep(2);
            rc = IOSP2pCommand("stop-group");
            report([NSString stringWithFormat:@"wifi.selftest.p2p.stop rc=%d errno=%d", rc, errno]);
            sleep(3);
            IOSP2pLogState("stopped");
        } else if (!strcmp(mode, "mdns")) {
            const char *query = getenv("RUNTIME_CARPLAY_MDNS_QUERY");
            if (query && *query) {
                struct addrinfo hints;
                memset(&hints, 0, sizeof(hints));
                hints.ai_family = AF_INET;
                hints.ai_socktype = SOCK_STREAM;
                struct addrinfo *res = NULL;
                int rc = EAI_AGAIN;
                char addr[64] = "-";
                for (int attempt = 0; attempt < 15; attempt++) {
                    if (res) { freeaddrinfo(res); res = NULL; }
                    rc = getaddrinfo(query, NULL, &hints, &res);
                    if (rc == 0 && res) {
                        struct sockaddr_in *in = (struct sockaddr_in *)res->ai_addr;
                        inet_ntop(AF_INET, &in->sin_addr, addr, sizeof(addr));
                        break;
                    }
                    sleep(1);
                }
                report([NSString stringWithFormat:@"wifi.selftest.mdns query=%s rc=%d addr=%s", query, rc, addr]);
                if (res) freeaddrinfo(res);
                uint8_t raw[16] = {0};
                size_t rawLen = sizeof(raw);
                int src = sysctlbyname("net.idroid.resolve4", raw, &rawLen, (void *)query, strlen(query));
                char sysAddr[64] = "-";
                if (src == 0 && rawLen >= 4) {
                    inet_ntop(AF_INET, raw, sysAddr, sizeof(sysAddr));
                }
                report([NSString stringWithFormat:@"wifi.selftest.mdns.sysctl query=%s rc=%d len=%zu addr=%s",
                        query, src, rawLen, sysAddr]);
            } else {
                report(@"wifi.selftest.mdns query=missing");
            }
        } else if (!strcmp(mode, "wireless")) {
            IOSWirelessSelfTest();
        } else if (!strcmp(mode, "route")) {
            const char *target = getenv("RUNTIME_CARPLAY_ROUTE_TARGET");
            if (target && *target) {
                NSString *t = [NSString stringWithUTF8String:target];
                NSRange colon = [t rangeOfString:@":" options:NSBackwardsSearch];
                if (colon.location != NSNotFound) {
                    NSString *hostPart = [t substringToIndex:colon.location];
                    int port = [[t substringFromIndex:colon.location + 1] intValue];
                    struct addrinfo hints;
                    memset(&hints, 0, sizeof(hints));
                    hints.ai_family = AF_INET;
                    hints.ai_socktype = SOCK_STREAM;
                    struct addrinfo *res = NULL;
                    int gai = getaddrinfo(hostPart.UTF8String, NULL, &hints, &res);
                    int rc = -1, err = 0;
                    if (gai == 0 && res) {
                        int fd = socket(res->ai_family, res->ai_socktype, 0);
                        if (fd >= 0) {
                            struct sockaddr_in addr = *(struct sockaddr_in *)res->ai_addr;
                            addr.sin_port = htons((uint16_t)port);
                            rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
                            err = errno;
                            close(fd);
                        }
                        freeaddrinfo(res);
                    }
                    report([NSString stringWithFormat:@"wifi.selftest.route target=%@ gai=%d rc=%d errno=%d", t, gai, rc, err]);
                }
            } else {
                report(@"wifi.selftest.route target=missing");
            }
        }
        report(@"wifi.selftest.done");
    }
}

static void attachDashboard(UIWindowScene *scene) {
    static BOOL attached;
    if (attached) return;
    attached = YES;
    @try {
        void *handle = dlopen("/System/Library/PrivateFrameworks/DashBoard.framework/DashBoard", RTLD_NOW | RTLD_GLOBAL);
        if (!handle) {
            report([NSString stringWithFormat:@"framework.load.failed error=%s", dlerror()]);
            return;
        }
        Class rootClass = NSClassFromString(@"DBDashboardRootViewController");
        Class homeClass = NSClassFromString(@"_TtC9DashBoard29DBDashboardHomeViewController");
        report([NSString stringWithFormat:@"framework.loaded root=%s home=%s",
                rootClass ? "yes" : "no", homeClass ? "yes" : "no"]);
        if (!rootClass || !homeClass) return;
        installIconLayerHook();
        IOSCarPlayEnvironment *environment = [[IOSCarPlayEnvironment alloc] init];
        if (!environment) return;
        UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
        window.opaque = YES;
        window.backgroundColor = [UIColor blackColor];
        UIViewController *root = [(IOSDBDashboardRootViewController *)[rootClass alloc] initWithEnvironment:environment
                                                             layoutEngine:environment.layoutEngine];
        report([NSString stringWithFormat:@"root.created class=%@", root ? NSStringFromClass([root class]) : @"nil"]);
        if (!root) return;
        UIViewController *home = nil;
        @try { home = [root valueForKey:@"homeViewController"]; } @catch (__unused NSException *e) {}
        report([NSString stringWithFormat:@"home.created class=%@", home ? NSStringFromClass([home class]) : @"nil"]);
        if (![home isKindOfClass:homeClass]) {
            report(@"dashboard.launch.failed reason=no-native-home-controller");
            return;
        }
        installTodayLayout();
        window.rootViewController = root;
        [window makeKeyAndVisible];
        IOSCarPlayTouchStart(window);
        IOSMarkDesktopReady();
        [home loadViewIfNeeded];
        root.view.backgroundColor = [UIColor clearColor];
        home.view.backgroundColor = [UIColor clearColor];
        installWallpaper(window, root.view);
        [window setNeedsLayout];
        [window layoutIfNeeded];
        [window addSubview:[[UIView alloc] initWithFrame:CGRectZero]];
        if (getenv("RUNTIME_CARPLAY_NATIVE_BAR")) {
            installNativeDock(window, root, environment);
        } else {
            installSidebar(window, environment);
        }
        report([NSString stringWithFormat:@"home.loaded view=%@ frame=%.0fx%.0f",
                home.viewIfLoaded ? @"yes" : @"no",
                home.viewIfLoaded ? home.view.frame.size.width : 0,
                home.viewIfLoaded ? home.view.frame.size.height : 0]);
        report(@"desktop.attached");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            Class scrollClass = NSClassFromString(@"DBIconScrollView");
            UIView *scroll = scrollClass ? IOSFindClass(window, scrollClass) : nil;
            if ([scroll isKindOfClass:UIScrollView.class]) {
                UIScrollView *scroller = (UIScrollView *)scroll;
                if (scroller.contentSize.width > scroller.bounds.size.width && scroller.contentOffset.x == 0)
                    scroller.contentOffset = CGPointMake(scroller.bounds.size.width, 0);
            }
            [root beginAppearanceTransition:YES animated:NO];
            [root endAppearanceTransition];
            [window setNeedsLayout];
            [window layoutIfNeeded];
            UIView *sidebar = objc_getAssociatedObject(window, "runtime.carplay.sidebar.container");
            if (sidebar) {
                [window bringSubviewToFront:sidebar];
                IOSCarPlaySidebarActions *actions = objc_getAssociatedObject(window, "runtime.carplay.sidebar.actions");
                if (actions) IOSRefreshRecentTapTree(sidebar, actions);
            }
            IOSInstallCarPlayWidgets(root);
            [window.layer setNeedsDisplay];
            [window.layer displayIfNeeded];
            report([NSString stringWithFormat:@"window.state key=%d scene=%d bounds=%.0fx%.0f active=%ld sceneState=%ld",
                    window.isKeyWindow, window.windowScene != nil, window.bounds.size.width, window.bounds.size.height,
                    (long)UIApplication.sharedApplication.applicationState, (long)scene.activationState]);
        });
    } @catch (NSException *e) {
        write(2, "[CarPlayDesktop] raw.exception\n", 30);
        report([NSString stringWithFormat:@"dashboard.launch.exception.name=%@", e.name ?: @"nil"]);
        report([NSString stringWithFormat:@"dashboard.launch.exception.reason=%@", e.reason ?: @"nil"]);
        @try { report([NSString stringWithFormat:@"dashboard.launch.exception.stack=%@", e.callStackSymbols]); }
        @catch (__unused NSException *ignored) {}
    }
}

BOOL __sb__runningInSpringBoard(void) { return NO; }
NSInteger SBFEffectiveDeviceClass(void) { return 1; }
NSInteger SBFEffectiveHomeButtonType(void) { return 2; }
NSInteger SBFEffectiveArtworkSubtype(void) { return 0; }
CGFloat SBFEffectiveDisplayCornerRadius(void) { return 0; }
static CGFloat IOSScreenPointScale(id self, SEL _cmd) { (void)_cmd; return [(UIScreen *)self scale]; }
static id IOSScreenDisplayConfiguration(id self, SEL _cmd) { (void)_cmd; return self; }
static CGRect IOSScreenReferenceBounds(id self, SEL _cmd) { (void)_cmd; return [(UIScreen *)self bounds]; }
static id IOSScreenCarScreen(id self, SEL _cmd) { (void)self; (void)_cmd; return UIScreen.mainScreen; }
static id IOSScreenHardwareIdentifier(id self, SEL _cmd) { (void)self; (void)_cmd; return @"runtime-display"; }
static NSInteger IOSScreenColorGamut(id self, SEL _cmd) { (void)self; (void)_cmd; return 0; }

static id (*gOriginalHMFInitWithBundle)(id, SEL, id);

static id IOSInitWithBundle(id self, SEL _cmd, id bundle) {
    return gOriginalHMFInitWithBundle(self, _cmd, bundle ?: [NSBundle mainBundle]);
}

static void addCompatibilityMethods(void) {
    Class hmf = NSClassFromString(@"HMFLocationAuthorization");
    if (hmf) {
        Method initMethod = class_getInstanceMethod(hmf, sel_registerName("initWithBundle:"));
        report([NSString stringWithFormat:@"hmf.initWithBundle class=%@ method=%@", NSStringFromClass(hmf), initMethod ? @"present" : @"missing"]);
        if (initMethod) {
            gOriginalHMFInitWithBundle = (void *)method_getImplementation(initMethod);
            method_setImplementation(initMethod, (IMP)IOSInitWithBundle);
        }
    }
    Class screen = UIScreen.class;
    if (!class_getInstanceMethod(screen, @selector(pointScale)))
        class_addMethod(screen, @selector(pointScale), (IMP)IOSScreenPointScale, "d@:");
    if (!class_getInstanceMethod(screen, @selector(displayConfiguration)))
        class_addMethod(screen, @selector(displayConfiguration), (IMP)IOSScreenDisplayConfiguration, "@@:");
    if (!class_getInstanceMethod(screen, NSSelectorFromString(@"hardwareIdentifier")))
        class_addMethod(screen, NSSelectorFromString(@"hardwareIdentifier"), (IMP)IOSScreenHardwareIdentifier, "@@:");
    if (!class_getInstanceMethod(screen, @selector(_referenceBounds)))
        class_addMethod(screen, @selector(_referenceBounds), (IMP)IOSScreenReferenceBounds, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
    if (!class_getClassMethod(screen, @selector(_carScreen)))
        class_addMethod(object_getClass(screen), @selector(_carScreen), (IMP)IOSScreenCarScreen, "@@:");
    if (!class_getInstanceMethod(screen, @selector(colorGamut)))
        class_addMethod(screen, @selector(colorGamut), (IMP)IOSScreenColorGamut, "q@:");
}


__attribute__((constructor)) static void installCarPlayDesktop(void) {
    @autoreleasepool {
        report(@"library.loaded");
        addCompatibilityMethods();
        const char *wifiSelftest = getenv("RUNTIME_CARPLAY_WIFI_SELFTEST");
        if (wifiSelftest && *wifiSelftest) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                IOSRunWifiSelfTest();
            });
        }
        void (^handler)(NSNotification *) = ^(NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{
                report([NSString stringWithFormat:@"notification %@ scenes=%lu", note.name,
                        (unsigned long)UIApplication.sharedApplication.connectedScenes.count]);
                for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                    if ([scene isKindOfClass:UIWindowScene.class]) {
                        attachDashboard((UIWindowScene *)scene);
                        break;
                    }
                }
            });
        };
        for (NSString *name in @[UIApplicationDidBecomeActiveNotification]) {
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil
                                                              queue:nil usingBlock:handler];
        }
    }
}
