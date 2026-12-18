// SPDX-License-Identifier: GPL-3.0-or-later
// Minimal MobileGestalt XPC helper for the runtime root.
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>

@protocol MobileGestaltHelper <NSObject>
- (void)getServerAnswerForQuestion:(id)question reply:(void (^)(NSDictionary *reply))reply;
@end

static NSDictionary *answers(void) {
    static NSDictionary *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"main-screen-class": @24,
            @"main-screen-scale": @3,
            @"main-screen-width": @1170,
            @"main-screen-height": @2532,
            @"main-screen-orientation": @0,
            @"DeviceClassNumber": @1,
            @"ResearchFuse": @0,
            @"DeviceSupportsUSBTypeC": @YES,
            @"MainDisplayRotation": @0,
            @"DeviceMemorySize": @6442450944LL,
            @"SupportsForceTouch": @NO,
            @"PearlIDCapability": @YES,
        };
    });
    return table;
}

@interface MGHelper : NSObject <MobileGestaltHelper>
@end
@implementation MGHelper
- (void)getServerAnswerForQuestion:(id)question reply:(void (^)(NSDictionary *))reply {
    id answer = nil;
    if ([question isKindOfClass:NSString.class])
        answer = answers()[question];
    dprintf(2, "MobileGestaltHelper question=%s class=%s answer=%s\n",
            [[question description] UTF8String], object_getClassName(question),
            answer ? [[answer description] UTF8String] : "(none)");
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if (answer) result[@"answer"] = answer;
    reply(result);
}
@end

@interface MGListenerDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) MGHelper *helper;
@end
@implementation MGListenerDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MobileGestaltHelper)];
    connection.exportedObject = self.helper;
    [connection resume];
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *service = argc > 1 ? argv[1] : "com.apple.mobilegestalt.xpc";
        dprintf(2, "MobileGestaltHelper start pid=%d service=%s\n", getpid(), service);
        MGListenerDelegate *delegate = [MGListenerDelegate new];
        delegate.helper = [MGHelper new];
        dprintf(2, "MobileGestaltHelper listenerClass=%s supportsInit=%d\n", object_getClassName(NSXPCListener.class), [NSXPCListener instancesRespondToSelector:@selector(initWithMachServiceName:)]);
        id (*sendInit)(id, SEL, id) = (void *)objc_msgSend;
        __attribute__((objc_precise_lifetime)) NSXPCListener *listener = sendInit([NSXPCListener alloc], @selector(initWithMachServiceName:), @(service));
        listener.delegate = delegate;
        [listener resume];
        dispatch_main();
    }
    return 0;
}
