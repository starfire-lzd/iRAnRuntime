# SPDX-License-Identifier: GPL-3.0-or-later
"""MobileGestalt NSXPC 业务与可重启的监听器生命周期。"""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(platform.system() == 'Darwin', '需要 macOS Foundation')
class MobileGestaltServiceTest(unittest.TestCase):
    def test_answers_connections_and_restart(self):
        source = ROOT / 'guest/runtime-services/mobilegestalt/service.m'
        harness = r'''
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
@interface TestListener : NSObject
@property(nonatomic, weak) id<NSXPCListenerDelegate> delegate;
@property(nonatomic, strong) NSString *name;
@property(nonatomic) BOOL resumed, invalidated;
- (instancetype)initWithMachServiceName:(NSString *)name;
- (void)resume;
- (void)invalidate;
@end
@implementation TestListener
- (instancetype)initWithMachServiceName:(NSString *)name {
    if ((self = [super init])) self.name = name;
    return self;
}
- (void)resume { self.resumed = YES; }
- (void)invalidate { self.invalidated = YES; }
@end
@interface TestConnection : NSObject
@property(nonatomic, strong) NSXPCInterface *exportedInterface;
@property(nonatomic, strong) id exportedObject;
@property(nonatomic, copy) void (^invalidationHandler)(void);
@property(nonatomic, copy) void (^interruptionHandler)(void);
@property(nonatomic) BOOL resumed, invalidated;
- (void)resume;
- (void)invalidate;
@end
@implementation TestConnection
- (void)resume { self.resumed = YES; }
- (void)invalidate {
    if (self.invalidated) return;
    self.invalidated = YES;
    if (self.invalidationHandler) self.invalidationHandler();
    self.invalidationHandler = nil;
    self.interruptionHandler = nil;
}
@end
#import "SOURCE"
static unsigned allocations;
static id AllocateListener(id self, SEL selector) __attribute__((ns_returns_retained));
static id AllocateListener(id self, SEL selector) {
    (void)self; (void)selector;
    ++allocations;
    return [TestListener alloc];
}
static NSDictionary *Answer(MGHelper *helper, id question) {
    __block NSDictionary *answer;
    __block unsigned replies = 0;
    [helper getServerAnswerForQuestion:question reply:^(NSDictionary *reply) { ++replies; answer = reply; }];
    NSCAssert(replies == 1, @"one reply per question");
    return answer;
}
int main(void) {
    Class meta = object_getClass(NSXPCListener.class);
    Method allocation = class_getClassMethod(NSXPCListener.class, @selector(alloc));
    IMP original = method_getImplementation(allocation);
    if (!class_addMethod(meta, @selector(alloc), (IMP)AllocateListener, method_getTypeEncoding(allocation)))
        method_setImplementation(class_getClassMethod(NSXPCListener.class, @selector(alloc)), (IMP)AllocateListener);
    __weak id oldListener, oldDelegate, oldHelper;
    @autoreleasepool {
        runtime_gestalt_stop();
        NSCAssert(runtime_gestalt_start() == 0 && runtime_gestalt_start() == 0, @"idempotent start");
        NSCAssert(allocations == 1, @"only one listener");
        TestListener *listener = (id)activeListener;
        MGListenerDelegate *delegate = activeDelegate;
        oldListener = listener; oldDelegate = delegate; oldHelper = delegate.helper;
        NSCAssert(listener.resumed && [listener.name isEqual:@"com.apple.mobilegestalt.xpc"], @"native service name");
        TestConnection *first = [TestConnection new], *second = [TestConnection new];
        NSCAssert([delegate listener:(id)listener shouldAcceptNewConnection:(id)first], @"first client");
        NSCAssert([delegate listener:(id)listener shouldAcceptNewConnection:(id)second], @"second client");
        NSCAssert(first.resumed && second.resumed && delegate.connections.count == 2, @"connections retained");
        NSCAssert(first.exportedInterface != nil && first.exportedObject == delegate.helper, @"NSXPC export");
        NSCAssert([Answer(first.exportedObject, @"main-screen-width")[@"answer"] isEqual:@1170], @"known numeric answer");
        NSCAssert([Answer(second.exportedObject, @"DeviceSupportsUSBTypeC")[@"answer"] isEqual:@YES], @"boolean answer");
        NSCAssert(Answer(second.exportedObject, @"unknown").count == 0 && Answer(second.exportedObject, @42).count == 0, @"unknown question reply");
        first.interruptionHandler();
        NSCAssert(first.invalidated && delegate.connections.count == 1, @"interrupted client released");
        NSCAssert(Answer(second.exportedObject, @"main-screen-width").count == 1, @"other client unaffected");
        runtime_gestalt_stop(); runtime_gestalt_stop();
        NSCAssert(listener.invalidated && second.invalidated && second.exportedObject == nil, @"stop releases clients");
        NSCAssert(activeListener == nil && activeDelegate == nil && delegate.helper == nil, @"service ownership released");
        NSCAssert(![delegate listener:(id)listener shouldAcceptNewConnection:(id)[TestConnection new]], @"stopped listener rejects clients");
        NSCAssert(runtime_gestalt_start() == 0 && allocations == 2, @"fresh listener on restart");
        NSCAssert(activeListener != (id)listener && activeDelegate.helper != nil, @"fresh service objects");
        runtime_gestalt_stop();
    }
    NSCAssert(oldListener == nil && oldDelegate == nil && oldHelper == nil, @"objects reclaimed");
    method_setImplementation(class_getClassMethod(NSXPCListener.class, @selector(alloc)), original);
    return 0;
}
'''.replace('SOURCE', str(source))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'service.m').write_text(harness)
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror',
                            '-framework', 'Foundation', str(work / 'service.m'), '-o', str(work / 'service')],
                           check=True, capture_output=True)
            subprocess.run([str(work / 'service')], check=True, capture_output=True)
