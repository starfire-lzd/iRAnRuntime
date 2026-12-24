// SPDX-License-Identifier: GPL-3.0-or-later
#define RUNTIME_BUILTIN_SERVICE
#import "../../guest/runtime-services/trust/main.m"

static void check(BOOL value) { if (!value) abort(); }
int main(void) {
    @autoreleasepool {
        int first[2], second[2];
        check(!socketpair(AF_UNIX, SOCK_STREAM, 0, first));
        check(!socketpair(AF_UNIX, SOCK_STREAM, 0, second));
        RuntimeTrustPeer *a=[RuntimeTrustPeer new], *b=[RuntimeTrustPeer new];
        RuntimeTrustRequest *one=[RuntimeTrustRequest new], *two=[RuntimeTrustRequest new];
        check([one attach:first[0]] && [two attach:second[0]]);
        [a->requests addObject:one]; [b->requests addObject:two];
        int read_a=first[0],read_b=second[0];
        dispatch_semaphore_t done_a=dispatch_semaphore_create(0), done_b=dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            char byte; check(!runtime_read_all(read_a, &byte, 1)); [one detach]; dispatch_semaphore_signal(done_a);
        });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            char byte; check(!runtime_read_all(read_b, &byte, 1)); [two detach]; dispatch_semaphore_signal(done_b);
        });
        [a cancel]; [a cancel];
        check(!dispatch_semaphore_wait(done_a, dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        check(dispatch_semaphore_wait(done_b, dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_MSEC)) != 0 && b->active);
        trust_peers=[NSMutableArray new]; [trust_peers addObject:b];
        runtime_trust_stop(); runtime_trust_stop();
        check(!dispatch_semaphore_wait(done_b, dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)) && !b->active);
        check(![one attach:first[1]]);
        close(first[1]); close(second[1]);
        [one release]; [two release]; [a release]; [b release];
        xpc_object_t request=xpc_dictionary_create(NULL,NULL,0);
        xpc_dictionary_set_uint64(request,"operation",8);
        xpc_dictionary_set_double(request,"verifyDate",0);
        xpc_object_t policies=xpc_array_create(NULL,0), policy=xpc_array_create(NULL,0), options=xpc_dictionary_create(NULL,NULL,0);
        xpc_array_set_string(policy,XPC_ARRAY_APPEND,"1.2.840.113635.100.1.3");
        xpc_dictionary_set_string(options,"SSLHostname","example.com");
        xpc_array_append_value(policy,options); xpc_array_append_value(policies,policy);
        xpc_dictionary_set_value(request,"policies",policies);
        xpc_object_t chain=xpc_array_create(NULL,0), cert=xpc_data_create("abc",3), anchors=xpc_array_create(NULL,0);
        xpc_array_append_value(chain,cert); xpc_dictionary_set_value(request,"certificates",chain); xpc_dictionary_set_value(request,"anchors",anchors);
        NSDictionary *parsed=requestForTrust(request);
        check([parsed[@"hostname"] isEqual:@"example.com"] && [parsed[@"certificates"][0] isEqual:@"YWJj"]);
        xpc_dictionary_set_bool(options,"UnknownPolicy",true);
        check(requestForTrust(request)==nil);
        xpc_release(anchors);xpc_release(cert);xpc_release(chain);xpc_release(options);xpc_release(policy);xpc_release(policies);xpc_release(request);
    }
    return 0;
}
