// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <xpc/xpc.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <math.h>
#include <errno.h>

extern xpc_connection_t mach_listener(const char *, dispatch_queue_t, uint64_t)
    __asm__("_xpc_connection_create_mach_service");

static BOOL transfer(int fd, void *bytes, size_t length, BOOL writing) {
    while (length) {
        ssize_t count = writing ? write(fd, bytes, length) : read(fd, bytes, length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return NO;
        bytes = (char *)bytes + count; length -= count;
    }
    return YES;
}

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

static NSDictionary *evaluate(NSDictionary *request) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return nil;
    struct timeval timeout = {.tv_sec=15};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    int noSignal = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
    struct sockaddr_in address = {.sin_len=sizeof(address), .sin_family=AF_INET, .sin_port=htons(37978)};
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    uint32_t length = htonl((uint32_t)body.length);
    BOOL ok = connect(fd, (void *)&address, sizeof(address)) == 0 &&
        transfer(fd, &length, sizeof(length), YES) && transfer(fd, (void *)body.bytes, body.length, YES) &&
        transfer(fd, &length, sizeof(length), NO);
    length = ntohl(length);
    NSMutableData *response = ok && length && length <= 4*1024*1024 ? [NSMutableData dataWithLength:length] : nil;
    ok = response && transfer(fd, response.mutableBytes, length, NO);
    close(fd);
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

static void answer(xpc_connection_t peer, xpc_object_t message) {
    @autoreleasepool {
        xpc_object_t reply = xpc_dictionary_create_reply(message);
        if (!reply) return;
        xpc_dictionary_set_int64(reply, "result", 5);
        NSDictionary *request = requestForTrust(message);
        NSDictionary *verified = request ? evaluate(request) : nil;
        if ([verified[@"accepted"] boolValue]) {
            set_chain(reply, verified[@"chain"]);
            xpc_dictionary_set_int64(reply, "result", 4);
        }
        fprintf(stderr, "RuntimeTrust host=%s accepted=%d operation=%llu certs=%lu anchors=%lu anchorsOnly=%d\n",
                [request[@"hostname"] UTF8String], [verified[@"accepted"] boolValue],
                xpc_dictionary_get_uint64(message, "operation"),
                (unsigned long)[request[@"certificates"] count], (unsigned long)[request[@"anchors"] count],
                [request[@"anchorsOnly"] boolValue]);
        xpc_connection_send_message(peer, reply); xpc_release(reply);
    }
}

int main(void) {
    xpc_connection_t listener = mach_listener("com.apple.trustd", NULL, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peer) {
        if (xpc_get_type(peer) != XPC_TYPE_CONNECTION) return;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t message) {
            if (xpc_get_type(message) != XPC_TYPE_DICTIONARY) return;
            xpc_retain(message); xpc_retain(peer);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                answer(peer, message); xpc_release(message); xpc_release(peer);
            });
        });
        xpc_connection_resume(peer);
    });
    xpc_connection_resume(listener);
    dispatch_main();
}
