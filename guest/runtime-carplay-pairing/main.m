// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <Security/Security.h>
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

__attribute__((constructor)) static void RTCarPlayPairingInit(void) {
    g_wifi_items = getenv("RUNTIME_WIFI_ITEMS") && strcmp(getenv("RUNTIME_WIFI_ITEMS"), "1") == 0;
    g_keychain_lock = [[NSRecursiveLock alloc] init];
    g_keychain_items = nil;
    rt_log(@"init pid=%d", getpid());
    // RuntimeServices owns the setup prompt presenter.
}
