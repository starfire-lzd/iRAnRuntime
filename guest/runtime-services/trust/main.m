// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <xpc/xpc.h>
#include <arpa/inet.h>
#include "../../ipc/unix.h"
#include <sys/socket.h>
#include <unistd.h>
#include <math.h>
#include <errno.h>
#include <stdatomic.h>
#include "service.h"
#include "../../xpc/listener.h"

static NSArray *certificates(xpc_object_t value) {
    NSMutableArray *result = [NSMutableArray array];
    if (!value) return result;
    if (xpc_get_type(value) != XPC_TYPE_ARRAY) return nil;
    for (size_t i = 0; i < xpc_array_get_count(value); ++i) {
        xpc_object_t item = xpc_array_get_value(value, i);
        if (xpc_get_type(item) != XPC_TYPE_DATA) return nil;
        NSData *data = [NSData dataWithBytes:xpc_data_get_bytes_ptr(item) length:xpc_data_get_length(item)];
        [result addObject:[data base64EncodedStringWithOptions:0]];
    }
    return result;
}

// Security's trustd XPC interface: operation 8, certificates, policies,
// anchors, anchorsOnly and verifyDate. The host evaluates the public DER chain.
static NSDictionary *requestForTrust(xpc_object_t message) {
    if (xpc_dictionary_get_uint64(message, "operation") != 8) return nil;
    xpc_object_t policies = xpc_dictionary_get_value(message, "policies");
    xpc_object_t date = xpc_dictionary_get_value(message, "verifyDate");
    if (!policies || xpc_get_type(policies) != XPC_TYPE_ARRAY ||
        !date || xpc_get_type(date) != XPC_TYPE_DOUBLE) return nil;
    NSString *host = @"";
    // Apple Accessory certificates use policy 1.2.840.113635.100.1.52 and a
    // critical marker extension 1.2.840.113635.100.6.36 that the host PKIX
    // verifier explicitly recognizes while still validating signatures and
    // the chain to the supplied anchors.
    NSString *const appleAccessoryPolicy = @"1.2.840.113635.100.1.52";
    NSSet *standard = [NSSet setWithArray:@[@"BasicConstraints", @"BlackListedLeaf", @"CriticalExtensions",
        @"DuplicateExtension", @"ExtendedKeyUsage", @"GrayListedLeaf", @"IdLinkage", @"KeySize", @"KeyUsage",
        @"NonEmptySubject", @"OtherTrustValidityPeriod", @"SSLHostname", @"ServerAuthEKU",
        @"SignatureHashAlgorithms", @"SystemTrustValidityPeriod", @"SystemTrustedCTRequired",
        @"TemporalValidity", @"UnparseableExtension", @"WeakKeySize", @"WeakSignature", @"NoNetworkAccess"]];
    for (size_t i = 0; i < xpc_array_get_count(policies); ++i) {
        xpc_object_t policy = xpc_array_get_value(policies, i);
        if (xpc_get_type(policy) != XPC_TYPE_ARRAY || xpc_array_get_count(policy) != 2) return nil;
        const char *oidBytes = xpc_array_get_string(policy, 0);
        xpc_object_t options = xpc_array_get_value(policy, 1);
        if (!oidBytes || xpc_get_type(options) != XPC_TYPE_DICTIONARY) return nil;
        NSString *oid = [[NSString stringWithUTF8String:oidBytes] componentsSeparatedByString:@"++"][0];
        BOOL tls = [@[@"1.2.840.113635.100.1.3", @"1.2.840.113635.100.1.3.1", @"1.2.840.113635.100.1.2"] containsObject:oid];
        if (tls) {
            __block BOOL supported = YES;
            xpc_dictionary_apply(options, ^bool(const char *key, xpc_object_t value) {
                (void)value;
                if (![standard containsObject:@(key)]) supported = NO;
                return true;
            });
            if (!supported) return nil;
            const char *name = xpc_dictionary_get_string(options, "SSLHostname");
            if (name) host = @(name);
        } else if (![oid isEqualToString:appleAccessoryPolicy]) {
            return nil;
        }
    }
    double seconds = xpc_double_get_value(date) + 978307200.;
    NSArray *chain = certificates(xpc_dictionary_get_value(message, "certificates"));
    NSArray *anchors = certificates(xpc_dictionary_get_value(message, "anchors"));
    if (!isfinite(seconds) || !chain.count || !anchors) return nil;
    return @{@"hostname":host, @"certificates":chain, @"anchors":anchors,
             @"anchorsOnly":@(xpc_dictionary_get_bool(message, "anchorsOnly")), @"dateMillis":@((int64_t)(seconds*1000.))};
}

@interface RuntimeTrustRequest : NSObject {
    int _fd;
    BOOL _canceled;
}
- (BOOL)attach:(int)fd;
- (void)detach;
- (void)cancel;
@end
@implementation RuntimeTrustRequest
- (instancetype)init { if ((self = [super init])) _fd = -1; return self; }
- (BOOL)attach:(int)fd { @synchronized(self) { if (_canceled) return NO; _fd = fd; return YES; } }
- (void)detach { @synchronized(self) { if (_fd >= 0) close(_fd); _fd = -1; } }
- (void)cancel { @synchronized(self) { _canceled = YES; if (_fd >= 0) shutdown(_fd, SHUT_RDWR); } }
@end

@interface RuntimeTrustPeer : NSObject {
@public
    xpc_connection_t connection;
    BOOL active;
    NSMutableArray *requests;
}
- (void)cancel;
@end
@implementation RuntimeTrustPeer
- (instancetype)init { if ((self = [super init])) { active = YES; requests = [NSMutableArray new]; } return self; }
- (void)cancel {
    @synchronized(self) {
        active = NO;
        for (RuntimeTrustRequest *request in requests) [request cancel];
        if (connection) { xpc_connection_cancel(connection); xpc_release(connection); connection = NULL; }
    }
}
- (void)dealloc { [self cancel]; [requests release]; [super dealloc]; }
@end

static NSDictionary *evaluate(NSDictionary *request, RuntimeTrustRequest *pending) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    int fd = runtime_connect_unix("/private/var/tmp/runtime-trust.sock");
    if (fd < 0) return nil;
    if (![pending attach:fd]) { close(fd); return nil; }
    struct timeval timeout = {.tv_sec=15};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    int noSignal = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
    uint32_t length = htonl((uint32_t)body.length);
    BOOL ok = runtime_write_all(fd, &length, sizeof(length)) && runtime_write_all(fd, body.bytes, body.length) &&
        runtime_read_all(fd, &length, sizeof(length));
    length = ntohl(length);
    NSMutableData *response = ok && length && length <= 4*1024*1024 ? [NSMutableData dataWithLength:length] : nil;
    ok = response && runtime_read_all(fd, response.mutableBytes, length);
    [pending detach];
    id value = ok ? [NSJSONSerialization JSONObjectWithData:response options:0 error:NULL] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static void set_chain(xpc_object_t reply, NSArray *certificates) {
    xpc_object_t chain = xpc_array_create(NULL, 0);
    for (NSString *base64 in certificates) {
        NSData *der = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
        if (der) {
            xpc_object_t item = xpc_data_create(der.bytes, der.length);
            xpc_array_append_value(chain, item); xpc_release(item); [der release];
        }
    }
    xpc_dictionary_set_value(reply, "chain", chain); xpc_release(chain);
}

static void answer(RuntimeTrustPeer *peer, xpc_object_t message, RuntimeTrustRequest *pending) {
    @autoreleasepool {
        xpc_object_t reply = xpc_dictionary_create_reply(message);
        if (!reply) return;
        xpc_dictionary_set_int64(reply, "result", 5);
        NSDictionary *request = requestForTrust(message);
        NSDictionary *verified = request ? evaluate(request, pending) : nil;
        if ([verified[@"accepted"] boolValue]) {
            set_chain(reply, verified[@"chain"]);
            xpc_dictionary_set_int64(reply, "result", 4);
        }
        fprintf(stderr, "RuntimeTrust host=%s accepted=%d operation=%llu certs=%lu anchors=%lu anchorsOnly=%d\n",
                [request[@"hostname"] UTF8String], [verified[@"accepted"] boolValue],
                xpc_dictionary_get_uint64(message, "operation"),
                (unsigned long)[request[@"certificates"] count], (unsigned long)[request[@"anchors"] count],
                [request[@"anchorsOnly"] boolValue]);
        @synchronized(peer) {
            if (peer->active && peer->connection) xpc_connection_send_message(peer->connection, reply);
        }
        xpc_release(reply);
    }
}

static RuntimeXpcListener *trust_listener;
static NSMutableArray *trust_peers;
static dispatch_group_t trust_work;

static void *trust_peer_open(xpc_connection_t connection, void *context) {
    (void)context;
    RuntimeTrustPeer *peer = [RuntimeTrustPeer new];
    peer->connection = xpc_retain(connection);
    @synchronized(trust_peers) { [trust_peers addObject:peer]; }
    return peer;
}

static void trust_peer_message(void *context, xpc_object_t message) {
    RuntimeTrustPeer *peer = context;
    RuntimeTrustRequest *pending = [RuntimeTrustRequest new];
    @synchronized(peer) {
        if (!peer->active) { [pending release]; return; }
        [peer->requests addObject:pending];
    }
    xpc_retain(message);
    dispatch_group_async(trust_work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        answer(peer, message, pending);
        @synchronized(peer) { [peer->requests removeObject:pending]; }
        xpc_release(message);
    });
    [pending release];
}

static void trust_peer_close(void *context) {
    RuntimeTrustPeer *peer = context;
    [peer cancel];
    @synchronized(trust_peers) { [trust_peers removeObject:peer]; }
    [peer release];
}

int runtime_trust_start(void) {
    if (trust_listener) return 0;
    if (!trust_peers) trust_peers = [NSMutableArray new];
    trust_work = dispatch_group_create();
    const RuntimeXpcCallbacks callbacks = {trust_peer_open, trust_peer_message, trust_peer_close};
    int error = 0;
    trust_listener = runtime_xpc_listener_start("com.apple.trustd", "dev.iosruntime.trust.xpc", &callbacks, NULL, &error);
    if (!trust_listener) { dispatch_release(trust_work); trust_work = NULL; }
    return trust_listener ? 0 : error;
}

void runtime_trust_stop(void) {
    if (trust_listener) { runtime_xpc_listener_stop(trust_listener); trust_listener = NULL; }
    @synchronized(trust_peers) {
        for (RuntimeTrustPeer *peer in trust_peers) [peer cancel];
        [trust_peers removeAllObjects];
    }
    if (trust_work) {
        dispatch_group_wait(trust_work, DISPATCH_TIME_FOREVER);
        dispatch_release(trust_work);
        trust_work = NULL;
    }
}

#ifndef RUNTIME_BUILTIN_SERVICE
int main(void) {
    int error = runtime_trust_start();
    if (error) return error;
    dispatch_main();
}
#endif
