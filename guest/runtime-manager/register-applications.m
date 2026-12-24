// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <unistd.h>
#import <errno.h>

@protocol RuntimeApplicationWorkspace <NSObject>
+ (id)defaultWorkspace;
- (NSArray *)allInstalledApplications;
- (BOOL)unregisterApplication:(NSURL *)url;
- (id)registerContainerizedApplicationWithInfoDictionaries:(NSArray *)records
    operationUUID:(NSUUID *)operation requestContext:(id)context saveObserver:(id)observer
    registrationError:(NSError **)error;
@end

static NSArray *ReadJSONList(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @[];
    NSError *error = nil;
    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
    if (![value isKindOfClass:NSArray.class]) {
        fprintf(stderr, "RuntimeInstaller invalid=%s error=%s\n", path.UTF8String, error.description.UTF8String);
        return nil;
    }
    return value;
}

static NSDictionary *ApplicationRecord(NSDictionary *item) {
    NSString *path = item[@"path"];
    NSString *container = item[@"container"];
    NSMutableDictionary *record = [[NSDictionary dictionaryWithContentsOfFile:
        [path stringByAppendingPathComponent:@"Info.plist"]] mutableCopy];
    if (!record) record = [NSMutableDictionary dictionary];
    [record removeObjectForKey:@"Entitlements"];
    NSString *encoded = item[@"entitlements"];
    if (encoded) {
        NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
        NSError *error = nil;
        id entitlements = data ? [NSPropertyListSerialization propertyListWithData:data
            options:NSPropertyListImmutable format:NULL error:&error] : nil;
        if (![entitlements isKindOfClass:NSDictionary.class]) {
            fprintf(stderr, "RuntimeInstaller invalid entitlements id=%s error=%s\n",
                [item[@"id"] UTF8String], error.description.UTF8String);
            return nil;
        }
        if ([entitlements count]) record[@"Entitlements"] = entitlements;
    }
    [record addEntriesFromDictionary:@{
        @"CFBundleIdentifier": item[@"id"],
        @"CFBundleDisplayName": item[@"name"],
        @"CFBundleShortVersionString": item[@"version"],
        @"CFBundleExecutable": item[@"executable"],
        @"Path": path,
        @"ApplicationType": @"User",
        @"Container": container,
        @"Containerized": @YES,
        @"EnvironmentVariables": @{@"HOME": container, @"CFFIXED_USER_HOME": container,
            @"TMPDIR": [container stringByAppendingPathComponent:@"tmp"]}
    }];
    return record;
}

static BOOL RemoveApplications(id<RuntimeApplicationWorkspace> workspace, NSArray *identifiers) {
    if (!identifiers.count) return YES;
    BOOL success = YES;
    for (id proxy in [workspace allInstalledApplications]) {
        NSString *identifier = [proxy valueForKey:@"bundleIdentifier"];
        if (![identifiers containsObject:identifier]) continue;
        NSURL *url = [proxy valueForKey:@"bundleURL"];
        BOOL result = [workspace unregisterApplication:url];
        if (!result) success = NO;
        fprintf(stderr, "RuntimeInstaller removed=%s path=%s result=%d\n", identifier.UTF8String,
            url.path.UTF8String, result);
    }
    return success;
}

static id ApplicationProxy(NSArray *installed, NSString *identifier) {
    for (id proxy in installed)
        if ([[proxy valueForKey:@"bundleIdentifier"] isEqual:identifier]) return proxy;
    return nil;
}

static BOOL RegisteredApplication(NSArray *installed, NSDictionary *record) {
    id proxy = ApplicationProxy(installed, record[@"CFBundleIdentifier"]);
    NSURL *url = [proxy valueForKey:@"bundleURL"];
    NSString *version = [proxy valueForKey:@"shortVersionString"];
    return proxy && [url.path isEqual:record[@"Path"]] &&
        (!record[@"CFBundleShortVersionString"] || [version isEqual:record[@"CFBundleShortVersionString"]]);
}

static BOOL SynchronizeApplications(id<RuntimeApplicationWorkspace> workspace, NSArray *catalog,
                                    NSArray *removals) {
    BOOL success = RemoveApplications(workspace, removals);
    NSArray *before = [workspace allInstalledApplications];
    for (NSDictionary *record in catalog) {
        if (RegisteredApplication(before, record)) continue;
        id context = [NSClassFromString(@"LSOperationRequestContext") new];
        [context setValue:@(getuid()) forKey:@"targetUserID"];
        NSError *error = nil;
        id result = [workspace registerContainerizedApplicationWithInfoDictionaries:@[record]
                  operationUUID:NSUUID.UUID requestContext:context saveObserver:nil registrationError:&error];
        if (!result || error) success = NO;
        fprintf(stderr, "RuntimeInstaller catalog=%s result=%s error=%s\n", [record[@"CFBundleIdentifier"] UTF8String],
                 object_getClassName(result), error.description.UTF8String);
    }
    NSArray *installed = [workspace allInstalledApplications];
    for (NSDictionary *record in catalog) {
        NSString *identifier = record[@"CFBundleIdentifier"];
        id found = ApplicationProxy(installed, identifier);
        NSURL *url = [found valueForKey:@"bundleURL"];
        NSString *version = [found valueForKey:@"shortVersionString"];
        BOOL matches = RegisteredApplication(installed, record);
        fprintf(stderr, "RuntimeInstaller lsd=%s path=%s version=%s verified=%d\n",
            identifier.UTF8String, url.path.UTF8String, version.UTF8String, matches);
        if (!matches) success = NO;
    }
    for (NSString *identifier in removals) {
        BOOL reinstalled = NO, present = NO;
        for (NSDictionary *record in catalog)
            if ([record[@"CFBundleIdentifier"] isEqual:identifier]) reinstalled = YES;
        for (id proxy in installed)
            if ([[proxy valueForKey:@"bundleIdentifier"] isEqual:identifier]) present = YES;
        fprintf(stderr, "RuntimeInstaller lsd removal=%s present=%d reinstalled=%d\n",
            identifier.UTF8String, present, reinstalled);
        if (present && !reinstalled) success = NO;
    }
    return success;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    FILE *log = fopen("/private/var/tmp/runtime-installer.log", "w");
    if (log) {
        dup2(fileno(log), STDERR_FILENO);
        fclose(log);
        setvbuf(stderr, NULL, _IONBF, 0);
    }
    fprintf(stderr, "RuntimeInstaller synchronizing applications\n");
    if (!dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)) return 2;
    Class<RuntimeApplicationWorkspace> cls = (Class)NSClassFromString(@"LSApplicationWorkspace");
    id<RuntimeApplicationWorkspace> workspace = [cls defaultWorkspace];
    if (!workspace) return 2;
    NSString *pending = @"/private/var/tmp/runtime-removed.json";
    NSArray *removals = ReadJSONList(pending);
    NSArray *users = ReadJSONList(@"/private/var/tmp/runtime-users.json");
    if (!removals || !users) return 2;
    NSString *target = argc > 1 && argv[1][0] ? [NSString stringWithUTF8String:argv[1]] : nil;
    BOOL success = YES;
    NSMutableArray *catalog = [NSMutableArray array];
    if (!target) {
        for (NSDictionary *record in [NSArray arrayWithContentsOfFile:@"/private/var/tmp/runtime-applications.plist"] ?: @[])
            [catalog addObject:record];
    }
    for (NSDictionary *item in users) {
        if (target && ![target isEqual:item[@"id"]]) continue;
        NSDictionary *record = ApplicationRecord(item);
        if (record) [catalog addObject:record];
        else success = NO;
    }
    if (!SynchronizeApplications(workspace, catalog, removals)) success = NO;
    if (!success) return 1;
    return 0;
  }
}
