// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-services/carplay-prompt/sharing.m"
#include <assert.h>

@interface SFDeviceDiscovery : NSObject <NSSecureCoding>
@end
@implementation SFDeviceDiscovery
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder { [coder encodeObject:@"discovery" forKey:@"identifier"]; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    assert([[coder decodeObjectOfClass:NSString.class forKey:@"identifier"] isEqual:@"discovery"]);
    return [super init];
}
@end

static void requestDiscovery(NSXPCConnection *connection) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    id<RuntimeSharingRequests> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
    [proxy deviceDiscoveryActivate:[SFDeviceDiscovery new] completion:^(NSError *error) {
        assert([error.domain isEqual:NSPOSIXErrorDomain] && error.code == ENOTSUP);
        dispatch_semaphore_signal(done);
    }];
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
}

static BOOL request(NSXPCConnection *connection) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL answer = NO;
    id<RuntimeSharingRequests> proxy = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        NSLog(@"Sharing transaction failed: %@", error);
        abort();
    }];
    [proxy startProxCardTransactionWithOptions:0x100000001UL completion:^(BOOL accepted) {
        answer = accepted;
        dispatch_semaphore_signal(done);
    }];
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    return answer;
}

static NSXPCConnection *connectTo(NSXPCListener *listener) {
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
    connection.remoteObjectInterface = sharingInterface();
    [connection resume];
    return connection;
}

int main(void) {
    @autoreleasepool {
        SEL selector = @selector(startProxCardTransactionWithOptions:completion:);
        struct objc_method_description method = protocol_getMethodDescription(@protocol(RuntimeSharingRequests), selector, YES, YES);
        NSMethodSignature *signature = [NSMethodSignature signatureWithObjCTypes:method.types];
        assert(!strcmp([signature getArgumentTypeAtIndex:2], "Q"));
        __block BOOL available = NO;
        SharingDelegate *delegate = [SharingDelegate new];
        delegate.connections = [NSMutableSet new];
        delegate.available = ^{ return available; };
        NSXPCListener *listener = [NSXPCListener anonymousListener];
        listener.delegate = delegate;
        dispatch_sync(sharingQueue(), ^{ activeDelegate = delegate; activeListener = listener; });
        [listener resume];
        NSXPCConnection *a = connectTo(listener);
        NSXPCConnection *b = connectTo(listener);
        assert(!request(a));
        dispatch_sync(sharingQueue(), ^{ available = YES; });
        requestDiscovery(a);
        assert(request(a));
        assert(request(a));
        assert(!request(b));
        runtime_sharing_reset();
        assert(request(b));
        [b invalidate];
        // Wait for server-side invalidation, without assuming client invalidate is synchronous.
        for (unsigned i = 0; i < 100; ++i) {
            __block BOOL released;
            dispatch_sync(sharingQueue(), ^{ released = delegate.reservation == nil; });
            if (released) break;
            usleep(10000);
        }
        assert(request(a));
        __block SharingClient *endpoint;
        dispatch_sync(sharingQueue(), ^{ endpoint = (SharingClient *)delegate.reservation; });
        runtime_sharing_stop();
        assert(delegate.stopping && !delegate.connections.count && !delegate.reservation);
        assert(!activeListener && !activeDelegate);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [endpoint startProxCardTransactionWithOptions:0 completion:^(BOOL accepted) {
            assert(!accepted);
            dispatch_semaphore_signal(done);
        }];
        assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
        [a invalidate];
    }
    return 0;
}
