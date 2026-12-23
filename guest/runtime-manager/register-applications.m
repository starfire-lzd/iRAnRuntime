// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <unistd.h>

@protocol RuntimeApplicationWorkspace <NSObject>
+ (id)defaultWorkspace;
- (NSArray *)allInstalledApplications;
- (id)registerContainerizedApplicationWithInfoDictionaries:(NSArray *)records
    operationUUID:(NSUUID *)operation requestContext:(id)context saveObserver:(id)observer
    registrationError:(NSError **)error;
@end

int main(void) {
  @autoreleasepool {
    if (!dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_NOW)) return 2;
    Class<RuntimeApplicationWorkspace> cls = (Class)NSClassFromString(@"LSApplicationWorkspace");
    id<RuntimeApplicationWorkspace> workspace = [cls defaultWorkspace];
    NSArray *catalog = [NSArray arrayWithContentsOfFile:@"/private/var/tmp/runtime-applications.plist"];
    for (NSDictionary *record in catalog) {
        id context = [NSClassFromString(@"LSOperationRequestContext") new];
        [context setValue:@(getuid()) forKey:@"targetUserID"];
        NSError *error = nil;
        id result = [workspace registerContainerizedApplicationWithInfoDictionaries:@[record]
                  operationUUID:NSUUID.UUID requestContext:context saveObserver:nil registrationError:&error];
        fprintf(stderr, "RuntimeInstaller catalog=%s result=%s error=%s\n", [record[@"CFBundleIdentifier"] UTF8String],
                 object_getClassName(result), error.description.UTF8String);
    }
    for (id proxy in [workspace allInstalledApplications]) {
        id identifier = [proxy valueForKey:@"bundleIdentifier"];
        NSDictionary *ent = [proxy valueForKey:@"entitlements"];
        fprintf(stderr, "RuntimeInstaller installed=%s entitlements=%lu\n", [identifier UTF8String], (unsigned long)ent.count);
    }
    return 0;
  }
}
