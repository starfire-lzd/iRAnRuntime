# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(platform.system() == 'Darwin', '需要 macOS Foundation')
class ApplicationRegistrationTest(unittest.TestCase):
    def test_user_records_and_native_removal(self):
        source = ROOT / 'guest/runtime-manager/register-applications.m'
        harness = r'''
#define main runtime_installer_main
#import "SOURCE"
#undef main
@interface TestWorkspace : NSObject
@property(nonatomic, strong) NSArray *applications;
@property(nonatomic, strong) NSMutableArray *removed;
@property(nonatomic, strong) NSMutableArray *registered;
@property(nonatomic) BOOL discardRegistration;
@end
@implementation TestWorkspace
- (NSArray *)allInstalledApplications { return self.applications; }
- (BOOL)unregisterApplication:(NSURL *)url {
    [self.removed addObject:url];
    NSMutableArray *remaining = [NSMutableArray array];
    for (id proxy in self.applications)
        if (![[proxy valueForKey:@"bundleURL"] isEqual:url]) [remaining addObject:proxy];
    self.applications = remaining;
    return YES;
}
- (id)registerContainerizedApplicationWithInfoDictionaries:(NSArray *)records
    operationUUID:(NSUUID *)operation requestContext:(id)context saveObserver:(id)observer
    registrationError:(NSError **)error {
    [self.registered addObjectsFromArray:records];
    if (self.discardRegistration) return @YES;
    NSMutableArray *applications = [self.applications mutableCopy] ?: [NSMutableArray array];
    for (NSDictionary *record in records) {
        NSString *identifier = record[@"CFBundleIdentifier"];
        for (id proxy in [applications copy])
            if ([[proxy valueForKey:@"bundleIdentifier"] isEqual:identifier]) [applications removeObject:proxy];
        [applications addObject:@{@"bundleIdentifier": identifier,
            @"bundleURL": [NSURL fileURLWithPath:record[@"Path"]],
            @"shortVersionString": record[@"CFBundleShortVersionString"] ?: @""}];
    }
    self.applications = applications;
    return @YES;
}
@end
int main(int argc, const char **argv) {
    @autoreleasepool {
        NSString *base = @(argv[1]);
        NSString *path = [base stringByAppendingPathComponent:@"Plain.app"];
        [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
        [@{@"CFBundleVersion": @"12", @"CFBundleURLTypes": @[@{@"CFBundleURLSchemes": @[@"plain"]}],
           @"UIApplicationSceneManifest": @{@"UIApplicationSupportsMultipleScenes": @YES}}
          writeToFile:[path stringByAppendingPathComponent:@"Info.plist"] atomically:YES];
        NSDictionary *item = @{@"id": @"dev.example.plain", @"name": @"普通应用", @"version": @"1.2",
            @"path": path, @"container": @"/private/var/mobile/Containers/Data/Application/plain",
            @"executable": @"Plain", @"bundle": @"plain"};
        NSString *json = [base stringByAppendingPathComponent:@"users.json"];
        [[NSJSONSerialization dataWithJSONObject:@[item] options:0 error:nil] writeToFile:json atomically:YES];
        NSDictionary *record = ApplicationRecord(ReadJSONList(json).firstObject);
        NSCAssert([record[@"CFBundleIdentifier"] isEqual:item[@"id"]], @"bundle identifier");
        NSCAssert([record[@"Path"] isEqual:path], @"guest app path");
        NSCAssert([record[@"Container"] isEqual:item[@"container"]], @"data container");
        NSCAssert([record[@"CFBundleShortVersionString"] isEqual:@"1.2"], @"version");
        NSCAssert([record[@"CFBundleVersion"] isEqual:@"12"], @"build version");
        NSCAssert([record[@"CFBundleExecutable"] isEqual:@"Plain"], @"executable");
        NSCAssert([record[@"CFBundleURLTypes"] count] == 1, @"URL metadata");
        NSCAssert(record[@"UIApplicationSceneManifest"] != nil, @"scene metadata");
        NSCAssert(record[@"Entitlements"] == nil, @"plain apps need no entitlement declaration");
        NSDictionary *capabilities = @{@"com.apple.developer.carplay-audio": @YES,
            @"com.apple.developer.associated-domains": @[@"applinks:example.org"],
            @"com.apple.developer.example-data": [@"payload" dataUsingEncoding:NSUTF8StringEncoding]};
        NSData *declared = [NSPropertyListSerialization dataWithPropertyList:capabilities
            format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        NSMutableDictionary *capable = [item mutableCopy];
        capable[@"entitlements"] = [declared base64EncodedStringWithOptions:0];
        NSDictionary *registered = ApplicationRecord(capable);
        NSCAssert([registered[@"Entitlements"] isEqual:capabilities], @"persisted signed declarations reach LS with their types");
        NSCAssert(ApplicationRecord(item)[@"Entitlements"] == nil, @"plain upgrade removes prior capabilities");
        capable[@"version"] = @"2.0";
        NSDictionary *replacement = @{@"com.apple.developer.associated-domains": @[@"applinks:updated.example.org"]};
        declared = [NSPropertyListSerialization dataWithPropertyList:replacement
            format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        capable[@"entitlements"] = [declared base64EncodedStringWithOptions:0];
        NSCAssert([ApplicationRecord(capable)[@"Entitlements"] isEqual:replacement], @"upgrade uses replacement capabilities");
        NSCAssert([record[@"EnvironmentVariables"][@"HOME"] isEqual:item[@"container"]], @"home");
        NSCAssert(ReadJSONList([base stringByAppendingPathComponent:@"missing.json"]).count == 0, @"first install");
        TestWorkspace *workspace = [TestWorkspace new];
        NSURL *removeURL = [NSURL fileURLWithPath:@"/Applications/Remove.app"];
        workspace.applications = @[@{@"bundleIdentifier": @"dev.example.remove", @"bundleURL": removeURL},
            @{@"bundleIdentifier": @"dev.example.keep", @"bundleURL": [NSURL fileURLWithPath:@"/Applications/Keep.app"]}];
        workspace.removed = [NSMutableArray array];
        NSCAssert(RemoveApplications((id)workspace, (@[@"dev.example.remove", @"dev.example.absent"])), @"removal succeeded");
        NSCAssert([workspace.removed isEqual:@[removeURL]], @"only removed IDs reach native unregister");
        workspace.registered = [NSMutableArray array];
        workspace.applications = @[@{@"bundleIdentifier": item[@"id"],
            @"bundleURL": [NSURL fileURLWithPath:path], @"shortVersionString": @"1.2"}];
        NSCAssert(SynchronizeApplications((id)workspace, @[record], @[]), @"matching native record");
        NSCAssert(workspace.registered.count == 0, @"matching path and version skip registration");
        NSMutableDictionary *updated = [record mutableCopy];
        updated[@"Path"] = [base stringByAppendingPathComponent:@"New.app"];
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[]), @"changed container path registers");
        NSCAssert(workspace.registered.count == 1, @"path replacement registered once");
        updated[@"CFBundleShortVersionString"] = @"2.0";
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[]), @"version replacement registers");
        NSCAssert(workspace.registered.count == 2, @"version replacement registered once");
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[]), @"reconnect retains native record");
        NSCAssert(workspace.registered.count == 2, @"reconnect skips unchanged registration");
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[item[@"id"]]), @"pending removal followed by reinstall");
        NSCAssert(workspace.registered.count == 3, @"removed native record restored");
        NSCAssert(SynchronizeApplications((id)workspace, @[], @[item[@"id"]]), @"uninstall verified absent");
        NSCAssert(workspace.applications.count == 0, @"uninstall removes native proxy");
        workspace.discardRegistration = YES;
        NSCAssert(!SynchronizeApplications((id)workspace, @[updated], @[]), @"final query detects native registration not retained");
        workspace.discardRegistration = NO;
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[]), @"missing record registered");
        NSDictionary *unrelated = @{@"bundleIdentifier": @"dev.example.unrelated",
            @"bundleURL": [NSURL fileURLWithPath:@"/Other.app"], @"shortVersionString": @"9"};
        workspace.applications = [workspace.applications arrayByAddingObject:unrelated];
        NSCAssert(SynchronizeApplications((id)workspace, @[updated], @[]), @"unrelated native apps do not affect verification");
        NSString *share = [path stringByAppendingPathComponent:@"PlugIns/Share.appex"];
        [[NSFileManager defaultManager] createDirectoryAtPath:share withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *info = [share stringByAppendingPathComponent:@"Info.plist"];
        NSMutableDictionary *metadata = [@{@"CFBundleIdentifier": @"dev.example.plain.share",
            @"CFBundleExecutable": @"Share", @"Entitlements": @{@"untrusted": @YES},
            @"NSExtension": @{@"NSExtensionPointIdentifier": @"com.apple.share-services"}} mutableCopy];
        [metadata writeToFile:info atomically:YES];
        NSDictionary *owner = ApplicationRecord(item);
        NSDictionary *plugin = owner[@"_LSBundlePlugins"][@"dev.example.plain.share"];
        NSCAssert([plugin[@"Path"] isEqual:share] && [plugin[@"PluginOwnerBundleID"] isEqual:item[@"id"]], @"extension ownership");
        NSCAssert(!plugin[@"Entitlements"] && [plugin[@"NSExtension"] isEqual:metadata[@"NSExtension"]], @"use extension declaration only");
        workspace.applications = @[];
        [workspace.registered removeAllObjects];
        NSCAssert(SynchronizeApplications((id)workspace, @[owner], @[]), @"register containing app");
        NSCAssert(workspace.registered.count == 2 && [workspace.registered.lastObject isEqual:plugin], @"send extension in same LS operation");
        metadata[@"CFBundleIdentifier"] = @"dev.example.plainother.share";
        [metadata writeToFile:info atomically:YES];
        NSCAssert(!ApplicationRecord(item)[@"_LSBundlePlugins"], @"reject extension outside owner namespace");
    }
    return 0;
}
'''.replace('SOURCE', str(source))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            test_source = work / 'registration.m'
            test_source.write_text(harness)
            executable = work / 'registration'
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-Wno-deprecated-declarations',
                            '-Wno-incompatible-pointer-types', '-framework', 'Foundation',
                            str(test_source), '-o', str(executable)], check=True, capture_output=True)
            subprocess.run([str(executable), directory], check=True, capture_output=True)


if __name__ == '__main__':
    unittest.main()
