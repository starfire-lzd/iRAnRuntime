// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <unistd.h>

static void rt_log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    fprintf(stderr, "[CarPlayPairing] %s\n", message.UTF8String);
    fflush(stderr);
}

#pragma mark - Keychain storage

static NSRecursiveLock *g_keychain_lock;
static NSMutableArray<NSDictionary *> *g_keychain_items;
static BOOL g_wifi_items;

static id RTValueForEntitlement(id self, SEL _cmd, id entitlement) {
    (void)self;
    (void)_cmd;
    if ([entitlement isKindOfClass:[NSString class]] &&
        [entitlement isEqualToString:@"com.apple.private.carkit.setupPromptDirector"]) {
        return @YES;
    }
    return nil;
}

static void RTSwizzleEntitlementClass(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) return;
    Method method = class_getInstanceMethod(cls, sel_registerName("valueForEntitlement:"));
    if (!method) return;
    method_setImplementation(method, (IMP)RTValueForEntitlement);
    fprintf(stderr, "[CarPlayPairing] entitlement swizzle class=%s\n", name);
}

static void RTSwizzleEntitlements(void) {
    RTSwizzleEntitlementClass("LSApplicationRecord");
    RTSwizzleEntitlementClass("LSBundleRecord");
    RTSwizzleEntitlementClass("LSApplicationProxy");
}

static NSString *const kKeychainPath = @"/private/var/tmp/runtime-keychain.plist";

static BOOL RTIsIgnoredKey(id key) {
    static NSSet *ignored;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ignored = [NSSet setWithObjects:
            (__bridge id)kSecReturnData, (__bridge id)kSecReturnAttributes,
            (__bridge id)kSecReturnRef, (__bridge id)kSecReturnPersistentRef,
            (__bridge id)kSecMatchLimit, (__bridge id)kSecMatchLimitOne,
            (__bridge id)kSecMatchLimitAll, (__bridge id)kSecMatchPolicy,
            (__bridge id)kSecMatchIssuers, (__bridge id)kSecMatchEmailAddressIfPresent,
            (__bridge id)kSecMatchSubjectContains,
            (__bridge id)kSecMatchCaseInsensitive, (__bridge id)kSecMatchTrustedOnly,
            (__bridge id)kSecMatchValidOnDate, (__bridge id)kSecUseOperationPrompt,
            (__bridge id)kSecUseAuthenticationUI, (__bridge id)kSecUseAuthenticationContext,
            (__bridge id)kSecUseDataProtectionKeychain,
            (__bridge id)kSecAttrSynchronizable, (__bridge id)kSecAttrAccessible,
            (__bridge id)kSecAttrAccessControl, (__bridge id)kSecAttrCreationDate,
            (__bridge id)kSecAttrModificationDate, (__bridge id)kSecAttrDescription,
            nil];
    });
    return [ignored containsObject:key];
}

static id RTPlistValue(id value) {
    if ([value isKindOfClass:[NSString class]] || [value isKindOfClass:[NSNumber class]] ||
        [value isKindOfClass:[NSDate class]] || [value isKindOfClass:[NSData class]])
        return value;
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *result = [NSMutableDictionary dictionary];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id object, BOOL *stop) {
            (void)stop;
            if (![key isKindOfClass:[NSString class]])
                return;
            id plist = RTPlistValue(object);
            if (plist)
                result[key] = plist;
        }];
        return result;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *result = [NSMutableArray array];
        for (id object in (NSArray *)value) {
            id plist = RTPlistValue(object);
            if (plist)
                [result addObject:plist];
        }
        return result;
    }
    return nil;
}

static void RTKeychainLoadLocked(void) {
    if (g_keychain_items)
        return;
    g_keychain_items = [NSMutableArray array];
    if (g_wifi_items) return;
    NSData *data = [NSData dataWithContentsOfFile:kKeychainPath];
    if (!data)
        return;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if ([plist isKindOfClass:[NSArray class]])
        g_keychain_items = [plist mutableCopy];
}

static BOOL RTKeychainSaveLocked(void) {
    if (g_wifi_items) return YES;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:g_keychain_items
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:NULL];
    return data && [data writeToFile:kKeychainPath atomically:YES];
}

static BOOL RTItemMatchesQuery(NSDictionary *item, NSDictionary *query) {
    for (id key in query) {
        if (RTIsIgnoredKey(key))
            continue;
        id wanted = query[key];
        id actual = item[key];
        if (!actual) {
            if (key == (__bridge id)kSecAttrAccessGroup)
                continue;
            return NO;
        }
        if (![actual isEqual:wanted])
            return NO;
    }
    return YES;
}

static NSDictionary *RTStoredItem(NSDictionary *attributes) {
    NSMutableDictionary *item = [NSMutableDictionary dictionary];
    [attributes enumerateKeysAndObjectsUsingBlock:^(id key, id object, BOOL *stop) {
        (void)stop;
        if (![key isKindOfClass:[NSString class]] || RTIsIgnoredKey(key))
            return;
        id plist = RTPlistValue(object);
        if (plist)
            item[key] = plist;
    }];
    return item;
}

static id RTResultForItem(NSDictionary *item, NSDictionary *query) {
    BOOL returnData = [query[(__bridge id)kSecReturnData] boolValue];
    BOOL returnAttributes = [query[(__bridge id)kSecReturnAttributes] boolValue];
    BOOL returnRef = [query[(__bridge id)kSecReturnRef] boolValue];
    BOOL returnPersistent = [query[(__bridge id)kSecReturnPersistentRef] boolValue];
    if (returnData && !returnAttributes && !returnRef && !returnPersistent)
        return item[(__bridge id)kSecValueData] ?: [NSData data];
    if (returnPersistent && !returnAttributes && !returnData && !returnRef) {
        NSString *identity = item[(__bridge id)kSecAttrAccount] ?: item[(__bridge id)kSecAttrService] ?: @"runtime-keychain";
        return [identity dataUsingEncoding:NSUTF8StringEncoding];
    }
    if (returnData || returnAttributes || returnRef)
        return [item copy];
    return [item copy];
}

static OSStatus RTKeychainAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    @autoreleasepool {
        [g_keychain_lock lock];
        RTKeychainLoadLocked();
        NSDictionary *query = (__bridge NSDictionary *)attributes;
        NSDictionary *item = RTStoredItem(query);
        for (NSDictionary *existing in g_keychain_items) {
            NSMutableDictionary *identity = [query mutableCopy];
            [identity removeObjectForKey:(__bridge id)kSecValueData];
            if (RTItemMatchesQuery(existing, identity)) {
                [g_keychain_lock unlock];
                rt_log(@"SecItemAdd duplicate class=%@", item[(__bridge id)kSecClass]);
                return errSecDuplicateItem;
            }
        }
        [g_keychain_items addObject:item];
        if (!RTKeychainSaveLocked()) {
            [g_keychain_items removeLastObject];
            [g_keychain_lock unlock];
            rt_log(@"SecItemAdd failed");
            return errSecIO;
        }
        if (result)
            *result = CFBridgingRetain(RTResultForItem(item, query));
        [g_keychain_lock unlock];
        rt_log(@"SecItemAdd ok class=%@", item[(__bridge id)kSecClass]);
        return errSecSuccess;
    }
}

static OSStatus RTKeychainCopyMatching(CFDictionaryRef queryRef, CFTypeRef *result) {
    @autoreleasepool {
        [g_keychain_lock lock];
        RTKeychainLoadLocked();
        NSDictionary *query = (__bridge NSDictionary *)queryRef;
        BOOL limitOne = ![query[(__bridge id)kSecMatchLimit] isEqual:(__bridge id)kSecMatchLimitAll];
        NSMutableArray *matches = [NSMutableArray array];
        for (NSDictionary *item in g_keychain_items)
            if (RTItemMatchesQuery(item, query))
                [matches addObject:item];
        if (!matches.count) {
            [g_keychain_lock unlock];
            return errSecItemNotFound;
        }
        if (limitOne) {
            if (result)
                *result = CFBridgingRetain(RTResultForItem(matches.firstObject, query));
        } else {
            NSMutableArray *values = [NSMutableArray array];
            for (NSDictionary *item in matches)
                [values addObject:RTResultForItem(item, query)];
            if (result)
                *result = CFBridgingRetain([values copy]);
        }
        NSUInteger count = matches.count;
        [g_keychain_lock unlock];
        rt_log(@"SecItemCopyMatching ok class=%@ count=%lu", query[(__bridge id)kSecClass], (unsigned long)count);
        return errSecSuccess;
    }
}

static OSStatus RTKeychainUpdate(CFDictionaryRef queryRef, CFDictionaryRef updateRef) {
    @autoreleasepool {
        [g_keychain_lock lock];
        RTKeychainLoadLocked();
        NSDictionary *query = (__bridge NSDictionary *)queryRef;
        NSDictionary *update = (__bridge NSDictionary *)updateRef;
        NSMutableArray *previous = [g_keychain_items mutableCopy];
        NSUInteger changed = 0;
        for (NSUInteger index = 0; index < g_keychain_items.count; ++index) {
            if (!RTItemMatchesQuery(g_keychain_items[index], query))
                continue;
            NSMutableDictionary *item = [g_keychain_items[index] mutableCopy];
            [update enumerateKeysAndObjectsUsingBlock:^(id key, id object, BOOL *stop) {
                (void)stop;
                if (RTIsIgnoredKey(key) || ![key isKindOfClass:[NSString class]])
                    return;
                id plist = RTPlistValue(object);
                if (plist) item[key] = plist;
            }];
            g_keychain_items[index] = [item copy];
            ++changed;
        }
        if (changed && !RTKeychainSaveLocked()) {
            g_keychain_items = previous;
            [g_keychain_lock unlock];
            rt_log(@"SecItemUpdate failed");
            return errSecIO;
        }
        [g_keychain_lock unlock];
        rt_log(@"SecItemUpdate changed=%lu", (unsigned long)changed);
        return changed ? errSecSuccess : errSecItemNotFound;
    }
}

static OSStatus RTKeychainDelete(CFDictionaryRef queryRef) {
    @autoreleasepool {
        [g_keychain_lock lock];
        RTKeychainLoadLocked();
        NSDictionary *query = (__bridge NSDictionary *)queryRef;
        NSIndexSet *indexes = [g_keychain_items indexesOfObjectsPassingTest:^BOOL(NSDictionary *item, NSUInteger idx, BOOL *stop) {
            (void)idx;
            (void)stop;
            return RTItemMatchesQuery(item, query);
        }];
        NSUInteger count = indexes.count;
        if (count) {
            NSMutableArray *previous = [g_keychain_items mutableCopy];
            [g_keychain_items removeObjectsAtIndexes:indexes];
            if (!RTKeychainSaveLocked()) {
                g_keychain_items = previous;
                [g_keychain_lock unlock];
                rt_log(@"SecItemDelete failed");
                return errSecIO;
            }
        }
        [g_keychain_lock unlock];
        rt_log(@"SecItemDelete count=%lu", (unsigned long)count);
        return count ? errSecSuccess : errSecItemNotFound;
    }
}

__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} rt_interpose_add __attribute__((section("__DATA,__interpose"))) = {
    (const void *)RTKeychainAdd, (const void *)SecItemAdd
};
__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} rt_interpose_copy __attribute__((section("__DATA,__interpose"))) = {
    (const void *)RTKeychainCopyMatching, (const void *)SecItemCopyMatching
};
__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} rt_interpose_update __attribute__((section("__DATA,__interpose"))) = {
    (const void *)RTKeychainUpdate, (const void *)SecItemUpdate
};
__attribute__((used)) static struct {
    const void *replacement;
    const void *replacee;
} rt_interpose_delete __attribute__((section("__DATA,__interpose"))) = {
    (const void *)RTKeychainDelete, (const void *)SecItemDelete
};

#pragma mark - Setup prompt presenter

@protocol CRSetupPromptDirectorService <NSObject>
- (void)presenterIsReadyWithCompletion:(void (^)(NSError *error))completion;
- (void)presenterDidDismissWithCompletion:(void (^)(NSError *error))completion;
- (void)presenterRequestsAssetProgressWithCompletion:(void (^)(id progress))completion;
@end

@protocol CRSetupPromptPresenterService <NSObject>
- (void)presentBluetoothConfirmationPromptForVehicleName:(NSString *)name numericCode:(id)code responseHandler:(void (^)(id response))handler;
- (void)presentBluetoothContactsSyncPromptWithResponseHandler:(void (^)(id response))handler;
- (void)presentBluetoothFailedPromptForVehicleName:(NSString *)name isTimeout:(BOOL)timeout responseHandler:(void (^)(id response))handler;
- (void)presentAllowWhileLockedPromptForVehicleName:(NSString *)name responseHandler:(void (^)(id response))handler;
- (void)presentRouteSharingInfoPromptForBrand:(id)brand reason:(id)reason responseHandler:(void (^)(id response))handler;
- (void)presentRouteSharingPermissionPromptForVehicleName:(NSString *)name brand:(id)brand responseHandler:(void (^)(id response))handler;
- (void)presentUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(id response))handler;
- (void)presentConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(id response))handler;
- (void)presentWaitingOnStartSessionPromptWithResponseHandler:(void (^)(id response))handler;
- (void)presentEnhancedIntegrationPromptForVehicleName:(NSString *)name responseHandler:(void (^)(id response))handler;
- (void)presentAssetSupportingUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(id response))handler;
- (void)presentAssetSupportingConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(id response))handler;
- (void)presentAssetProgressPromptForVehicleName:(NSString *)name cancelHandler:(void (^)(void))cancelHandler;
- (void)presentAssetUnavailablePromptWithDescription:(NSString *)description responseHandler:(void (^)(id response))handler;
- (void)presentOnboardingPromptForVehicleName:(NSString *)name features:(NSUInteger)features appClipIDs:(id)clips confirmationHandler:(void (^)(id response))handler;
- (void)presentAssetReadySoonPromptForVehicleName:(NSString *)name confirmationHandler:(void (^)(id response))handler;
- (void)presentSetupCarKeysPromptForVehicleName:(NSString *)name carKeyInfo:(id)info cancelHandler:(void (^)(void))cancelHandler;
- (void)presentCheckForSoftwareUpdatesWithCompletionHandler:(void (^)(id response))handler;
@end

@interface RTPromptPresenter : NSObject <CRSetupPromptPresenterService>
@end

@implementation RTPromptPresenter

- (void)acceptPrompt:(NSString *)kind handler:(void (^)(id response))handler {
    rt_log(@"prompt=%@ response=accepted", kind);
    if (handler)
        handler(@"accepted");
}

- (void)presentBluetoothConfirmationPromptForVehicleName:(NSString *)name numericCode:(id)code responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=bluetoothConfirmation");
    [self acceptPrompt:@"bluetoothConfirmation" handler:handler];
}
- (void)presentBluetoothContactsSyncPromptWithResponseHandler:(void (^)(id response))handler {
    [self acceptPrompt:@"bluetoothContactsSync" handler:handler];
}
- (void)presentBluetoothFailedPromptForVehicleName:(NSString *)name isTimeout:(BOOL)timeout responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=bluetoothFailed");
    if (handler)
        handler(nil);
}
- (void)presentAllowWhileLockedPromptForVehicleName:(NSString *)name responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=allowWhileLocked");
    [self acceptPrompt:@"allowWhileLocked" handler:handler];
}
- (void)presentRouteSharingInfoPromptForBrand:(id)brand reason:(id)reason responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=routeSharingInfo");
    [self acceptPrompt:@"routeSharingInfo" handler:handler];
}
- (void)presentRouteSharingPermissionPromptForVehicleName:(NSString *)name brand:(id)brand responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=routeSharingPermission");
    [self acceptPrompt:@"routeSharingPermission" handler:handler];
}
- (void)presentUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=useWireless");
    [self acceptPrompt:@"useWireless" handler:handler];
}
- (void)presentConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=connect");
    [self acceptPrompt:@"connect" handler:handler];
}
- (void)presentWaitingOnStartSessionPromptWithResponseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=waitingOnStartSession");
    if (handler)
        handler(nil);
}
- (void)presentEnhancedIntegrationPromptForVehicleName:(NSString *)name responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=enhancedIntegration");
    [self acceptPrompt:@"enhancedIntegration" handler:handler];
}
- (void)presentAssetSupportingUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=assetUseWireless");
    [self acceptPrompt:@"assetUseWireless" handler:handler];
}
- (void)presentAssetSupportingConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=assetConnect");
    [self acceptPrompt:@"assetConnect" handler:handler];
}
- (void)presentAssetProgressPromptForVehicleName:(NSString *)name cancelHandler:(void (^)(void))cancelHandler {
    rt_log(@"prompt=assetProgress");
}
- (void)presentAssetUnavailablePromptWithDescription:(NSString *)description responseHandler:(void (^)(id response))handler {
    rt_log(@"prompt=assetUnavailable");
    [self acceptPrompt:@"assetUnavailable" handler:handler];
}
- (void)presentOnboardingPromptForVehicleName:(NSString *)name features:(NSUInteger)features appClipIDs:(id)clips confirmationHandler:(void (^)(id response))handler {
    rt_log(@"prompt=onboarding");
    if (handler)
        handler(@"accepted");
}
- (void)presentAssetReadySoonPromptForVehicleName:(NSString *)name confirmationHandler:(void (^)(id response))handler {
    rt_log(@"prompt=assetReadySoon");
    if (handler)
        handler(@"accepted");
}
- (void)presentSetupCarKeysPromptForVehicleName:(NSString *)name carKeyInfo:(id)info cancelHandler:(void (^)(void))cancelHandler {
    rt_log(@"prompt=setupCarKeys");
}
- (void)presentCheckForSoftwareUpdatesWithCompletionHandler:(void (^)(id response))handler {
    rt_log(@"prompt=softwareUpdates");
    if (handler)
        handler(nil);
}
@end

static NSXPCConnection *g_prompt_connection;
static RTPromptPresenter *g_prompt_presenter;

static void RTPromptConnect(int attempt) {
    if (attempt > 40)
        return;
    SEL initSelector = NSSelectorFromString(@"initWithMachServiceName:options:");
    typedef id (*InitMachFn)(id, SEL, NSString *, NSUInteger);
    NSXPCConnection *connection = ((InitMachFn)objc_msgSend)([NSXPCConnection alloc], initSelector,
                                                             @"com.apple.carkit.setupPromptDirector.service", 0);
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptDirectorService)];
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptPresenterService)];
    RTPromptPresenter *presenter = [[RTPromptPresenter alloc] init];
    connection.exportedObject = presenter;
    connection.invalidationHandler = ^{
        rt_log(@"promptConnection invalidated attempt=%d", attempt);
        g_prompt_connection = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            RTSwizzleEntitlements();
            RTPromptConnect(attempt + 1);
        });
    };
    connection.interruptionHandler = ^{
        rt_log(@"promptConnection interrupted attempt=%d", attempt);
    };
    [connection resume];
    g_prompt_connection = connection;
    g_prompt_presenter = presenter;
    rt_log(@"promptConnection start attempt=%d", attempt);
    id<CRSetupPromptDirectorService> director = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        (void)error;
        rt_log(@"promptConnection failed");
        [connection invalidate];
    }];
    [director presenterIsReadyWithCompletion:^(NSError *error) {
        if (error) {
            rt_log(@"presenterIsReady failed");
            [connection invalidate];
        } else {
            rt_log(@"presenterIsReady ok attempt=%d", attempt);
        }
    }];
}

__attribute__((constructor)) static void RTCarPlayPairingInit(void) {
    g_wifi_items = getenv("RUNTIME_WIFI_ITEMS") && strcmp(getenv("RUNTIME_WIFI_ITEMS"), "1") == 0;
    g_keychain_lock = [[NSRecursiveLock alloc] init];
    g_keychain_items = nil;
    rt_log(@"init pid=%d", getpid());
    // The setup prompt presenter runs in the separately entitled
    // runtime-carplay-prompt helper; this library only provides keychain persistence.
}
