// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <xpc/xpc.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <signal.h>
#import <errno.h>
#import <stdatomic.h>

static atomic_int verifiedServicePID;

@interface RuntimeServicesProbe : NSObject {
    dispatch_queue_t _queue;
    xpc_connection_t _dns, _trust;
    NSMutableSet<NSString *> *_pending;
    NSUInteger _phase, _failures, _retryToken;
    NSString *_client;
    BOOL _finished, _cancelConfirmed, _trustCanceled, _manualRetry;
    pid_t _dnsPID, _trustPID;
    uint64_t _started;
    BOOL _dnsReceived, _trustReceived;
}
- (void)retryAfter:(NSUInteger)seconds;
- (void)signalService:(int)signal;
@end

static NSArray<RuntimeServicesProbe *> *serviceProbes;

@implementation RuntimeServicesProbe
- (void)log:(NSString *)event {
    NSString *line = [NSString stringWithFormat:@"RuntimeServices bundle=%@ client=%@ phase=%lu pid=%d %@\n",
                      NSBundle.mainBundle.bundleIdentifier, _client, (unsigned long)_phase, getpid(), event];
    fprintf(stderr, "%s", line.UTF8String);
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/RuntimeServices.log"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) { NSData *bytes = [line dataUsingEncoding:NSUTF8StringEncoding]; (void)write(fd, bytes.bytes, bytes.length); close(fd); }
}
- (void)complete:(NSString *)key passed:(BOOL)passed {
    if (_finished || ![_pending containsObject:key]) return;
    BOOL dns = [key hasPrefix:@"dns-"];
    BOOL *received = dns ? &_dnsReceived : &_trustReceived;
    if (!*received && ![key hasSuffix:@"invalid"] && passed) {
        *received = YES;
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - _started;
        [self log:[NSString stringWithFormat:@"first-reply=%@ elapsed_us=%llu", key,
                   (unsigned long long)(elapsed / 1000)]];
    }
    [_pending removeObject:key];
    if (!passed) ++_failures;
    [self log:[NSString stringWithFormat:@"check=%@ result=%@ remaining=%lu", key,
               passed ? @"PASS" : @"FAIL", (unsigned long)_pending.count]];
    if (_pending.count) return;
    typedef pid_t (*PeerPID)(xpc_connection_t);
    PeerPID peerPID = dlsym(RTLD_DEFAULT, "xpc_connection_get_pid");
    _dnsPID = peerPID ? peerPID(_dns) : 0;
    _trustPID = peerPID ? peerPID(_trust) : 0;
    BOOL shared = _dnsPID > 1 && _dnsPID != getpid() && _dnsPID == _trustPID;
    if (shared) atomic_store(&verifiedServicePID, _dnsPID);
    if (!shared) ++_failures;
    [self log:[NSString stringWithFormat:@"check=shared-provider result=%@ dns_pid=%d trust_pid=%d",
               shared ? @"PASS" : @"FAIL", _dnsPID, _trustPID]];
    if (_phase % 2 == 0) [self cancelAndReconnect];
    else [self finish];
}
- (xpc_object_t)dnsMessage:(NSString *)command identifier:(uint64_t)identifier host:(NSString *)host {
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "command", command.UTF8String);
    xpc_dictionary_set_uint64(request, "id", identifier);
    if (host) {
        xpc_object_t params = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(params, "hostname", host.UTF8String);
        xpc_dictionary_set_value(request, "params", params);
    }
    return request;
}
- (xpc_object_t)trustMessage:(BOOL)valid {
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(request, "operation", 8);
    xpc_dictionary_set_double(request, "verifyDate", NSDate.timeIntervalSinceReferenceDate);
    xpc_dictionary_set_bool(request, "anchorsOnly", true);
    for (NSString *name in @[@"certificates", @"anchors"]) {
        NSString *resource = [name isEqualToString:@"anchors"] ? @"probe-root" : @"probe-leaf";
        NSData *der = [NSData dataWithContentsOfFile:[NSBundle.mainBundle pathForResource:resource ofType:@"der"]];
        xpc_object_t array = xpc_array_create(NULL, 0);
        if (der) xpc_array_append_value(array, xpc_data_create(der.bytes, der.length));
        xpc_dictionary_set_value(request, name.UTF8String, array);
    }
    xpc_object_t options = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(options, "SSLHostname", valid ? "runtime-probe.invalid" : "wrong.runtime-probe.invalid");
    xpc_object_t policy = xpc_array_create(NULL, 0);
    xpc_array_append_value(policy, xpc_string_create("1.2.840.113635.100.1.3"));
    xpc_array_append_value(policy, options);
    xpc_object_t policies = xpc_array_create(NULL, 0);
    xpc_array_append_value(policies, policy);
    xpc_dictionary_set_value(request, "policies", policies);
    return request;
}
- (void)runPhase {
    if (_phase % 2 == 0) { _cancelConfirmed = NO; _trustCanceled = NO; }
    _pending = [NSMutableSet setWithArray:@[@"dns-ack-0", @"dns-result-0", @"dns-ack-1", @"dns-result-1",
                                           @"dns-invalid", @"trust-valid", @"trust-invalid"]];
    NSUInteger phase = _phase;
    typedef xpc_connection_t (*Connect)(const char *, dispatch_queue_t, uint64_t);
    Connect connect = dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
    if (!connect) { ++_failures; [self log:@"FAIL missing-native-libxpc"]; [self finish]; return; }
    _dnsReceived = _trustReceived = NO;
    _started = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    _dns = connect("com.apple.dnssd.service", _queue, 0);
    _trust = connect("com.apple.trustd", _queue, 0);
    if (!_dns || !_trust) { ++_failures; [self log:@"FAIL create-connection"]; [self finish]; return; }
    xpc_connection_set_event_handler(_dns, ^(xpc_object_t event) {
        if (self->_finished || self->_phase != phase) return;
        if (xpc_get_type(event) == XPC_TYPE_ERROR) { [self log:@"dns-connection-ended"]; return; }
        if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
        uint64_t identifier = xpc_dictionary_get_uint64(event, "id");
        if (identifier == 999) {
            [self log:self->_cancelConfirmed ? @"FAIL dns-result-after-stop" : @"dns-result-before-stop"];
            if (self->_cancelConfirmed) ++self->_failures;
            return;
        }
        uint64_t first = 100 + phase * 10;
        if (identifier < first || identifier > first + 1) { ++self->_failures; [self log:@"FAIL dns-unmatched-id"]; return; }
        NSUInteger index = (NSUInteger)(identifier - first);
        const char *expected = index == 0 ? "localhost." : "127.0.0.1.";
        xpc_object_t results = xpc_dictionary_get_value(event, "results");
        BOOL valid = results && xpc_get_type(results) == XPC_TYPE_ARRAY, address = NO;
        if (valid) for (size_t i = 0; i < xpc_array_get_count(results); ++i) {
            xpc_object_t record = xpc_array_get_value(results, i);
            const char *name = xpc_dictionary_get_string(record, "rname");
            valid &= name && !strcmp(name, expected);
            size_t length = 0;
            const uint8_t *bytes = xpc_dictionary_get_data(record, "rdata", &length);
            if (xpc_dictionary_get_uint64(record, "rtype") == 1 && xpc_dictionary_get_int64(record, "error") == 0)
                address |= bytes && length == 4 && bytes[0] == 127;
        }
        [self complete:[NSString stringWithFormat:@"dns-result-%lu", (unsigned long)index] passed:valid && address];
    });
    xpc_connection_set_event_handler(_trust, ^(xpc_object_t event) {
        if (self->_phase == phase && xpc_get_type(event) == XPC_TYPE_ERROR) [self log:@"trust-connection-ended"];
    });
    xpc_connection_resume(_dns);
    xpc_connection_resume(_trust);
    [self log:@"parallel-requests-start"];
    for (NSUInteger i = 0; i < 2; ++i) {
        NSString *host = i == 0 ? @"localhost" : @"127.0.0.1";
        xpc_object_t request = [self dnsMessage:@"getaddrinfo" identifier:100 + phase * 10 + i host:host];
        xpc_connection_send_message_with_reply(_dns, request, _queue, ^(xpc_object_t reply) {
            if (self->_phase != phase) return;
            [self complete:[NSString stringWithFormat:@"dns-ack-%lu", (unsigned long)i]
                    passed:xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_int64(reply, "error") == 0];
        });
        BOOL valid = i == 0;
        xpc_connection_send_message_with_reply(_trust, [self trustMessage:valid], _queue, ^(xpc_object_t reply) {
            if (self->_phase != phase) return;
            BOOL matched = xpc_get_type(reply) == XPC_TYPE_DICTIONARY &&
                    xpc_dictionary_get_int64(reply, "result") == (valid ? 4 : 5);
            if (matched && valid) {
                xpc_object_t chain = xpc_dictionary_get_value(reply, "chain");
                matched = chain && xpc_get_type(chain) == XPC_TYPE_ARRAY && xpc_array_get_count(chain) > 0;
            }
            [self complete:valid ? @"trust-valid" : @"trust-invalid" passed:matched];
        });
    }
    xpc_connection_send_message_with_reply(_dns, [self dnsMessage:@"unknown" identifier:300 + phase host:nil], _queue,
                                         ^(xpc_object_t reply) {
        if (self->_phase != phase) return;
        [self complete:@"dns-invalid" passed:xpc_get_type(reply) == XPC_TYPE_DICTIONARY &&
            xpc_dictionary_get_int64(reply, "error") == -65544];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), _queue, ^{
        if (!self->_finished && self->_phase == phase && self->_pending.count) {
            self->_failures += self->_pending.count;
            [self log:[NSString stringWithFormat:@"FAIL timeout pending=%@", self->_pending]];
            [self finish];
        }
    });
}
- (void)cancelAndReconnect {
    NSUInteger phase = _phase;
    [self log:@"cancel-start"];
    xpc_connection_send_message_with_reply(_dns, [self dnsMessage:@"getaddrinfo" identifier:999 host:@"localhost"], _queue,
                                         ^(xpc_object_t reply) { (void)reply; });
    xpc_connection_send_message_with_reply(_dns, [self dnsMessage:@"stop" identifier:999 host:nil], _queue,
                                         ^(xpc_object_t reply) {
        self->_cancelConfirmed = xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_dictionary_get_int64(reply, "error") == 0;
        if (!self->_cancelConfirmed) ++self->_failures;
        [self log:self->_cancelConfirmed ? @"check=dns-stop result=PASS" : @"check=dns-stop result=FAIL"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), self->_queue, ^{ [self reconnect]; });
    });
    xpc_connection_send_message_with_reply(_trust, [self trustMessage:YES], _queue, ^(xpc_object_t reply) {
        self->_trustCanceled = xpc_get_type(reply) == XPC_TYPE_ERROR;
        [self log:self->_trustCanceled ? @"check=trust-cancel result=PASS" : @"trust-replied-before-cancel"];
    });
    xpc_connection_t canceled = _trust;
    xpc_connection_send_barrier(canceled, ^{ xpc_connection_cancel(canceled); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), _queue, ^{
        if (!self->_finished && self->_phase == phase) {
            ++self->_failures;
            [self log:@"FAIL cancel-timeout"];
            [self reconnect];
        }
    });
}
- (void)reconnect {
    if (_finished || _phase % 2 != 0) return;
    if (!_trustCanceled) { ++_failures; [self log:@"check=trust-cancel result=FAIL unconfirmed"]; }
    xpc_connection_cancel(_dns);
    xpc_connection_cancel(_trust);
    ++_phase;
    [self log:@"reconnect-both-services"];
    [self runPhase];
}
- (void)finish {
    if (_finished) return;
    _finished = YES;
    if (_dns) xpc_connection_cancel(_dns);
    if (_trust) xpc_connection_cancel(_trust);
    [self log:[NSString stringWithFormat:@"summary=%@ failures=%lu", _failures ? @"FAIL" : @"PASS", (unsigned long)_failures]];
    [self retryAfter:60];
}
- (void)retryAfter:(NSUInteger)seconds {
    dispatch_async(_queue, ^{
        if (seconds == 60 && self->_manualRetry) return;
        if (seconds < 60) self->_manualRetry = YES;
        NSUInteger token = ++self->_retryToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), self->_queue, ^{
            if (token != self->_retryToken) return;
            self->_manualRetry = NO;
            self->_finished = YES;
            if (self->_dns) xpc_connection_cancel(self->_dns);
            if (self->_trust) xpc_connection_cancel(self->_trust);
            self->_phase += self->_phase % 2 == 0 ? 2 : 1;
            self->_failures = 0;
            self->_finished = NO;
            [self log:@"retry-start"];
            [self runPhase];
        });
    });
}
- (void)signalService:(int)signal {
    dispatch_async(_queue, ^{
        pid_t pid = atomic_exchange(&verifiedServicePID, 0);
        if (pid <= 1 || pid == getpid() || (signal != SIGUSR1 && signal != SIGKILL)) {
            [self log:@"signal-skipped no-verified-service-pid"];
        } else {
            int result = kill(pid, signal);
            int error = result ? errno : 0;
            [self log:[NSString stringWithFormat:@"manual-signal service_pid=%d signal=%d result=%d errno=%d",
                       pid, signal, result, error]];
        }
        for (RuntimeServicesProbe *probe in serviceProbes) [probe retryAfter:3];
    });
}
- (void)start:(NSString *)client {
    _client = client;
    _queue = dispatch_queue_create("dev.iosruntime.probe.services", DISPATCH_QUEUE_SERIAL);
    dispatch_async(_queue, ^{ [self runPhase]; });
}
@end

void RuntimeServiceProbeStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        serviceProbes = @[[RuntimeServicesProbe new], [RuntimeServicesProbe new]];
        [serviceProbes[0] start:@"A"];
        [serviceProbes[1] start:@"B"];
    });
}

pid_t RuntimeServiceProbePID(void) { return atomic_load(&verifiedServicePID); }

void RuntimeServiceProbeSignal(int signal) {
    [serviceProbes.firstObject signalService:signal];
}
