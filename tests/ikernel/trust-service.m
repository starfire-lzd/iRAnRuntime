// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static BOOL evaluate(NSData *leafData, NSData *rootData, NSString *host, NSTimeInterval offset, BOOL anchor) {
    SecCertificateRef leaf = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)leafData);
    SecCertificateRef root = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)rootData);
    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)host);
    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates((__bridge CFArrayRef)@[(__bridge id)leaf], policy, &trust);
    NSArray *anchors = anchor ? @[(__bridge id)root] : @[];
    if (!status) status = SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)anchors);
    if (!status) status = SecTrustSetAnchorCertificatesOnly(trust, true);
    if (!status) status = SecTrustSetVerifyDate(trust, (__bridge CFDateRef)[NSDate dateWithTimeIntervalSinceNow:offset]);
    CFErrorRef error = NULL;
    BOOL accepted = !status && SecTrustEvaluateWithError(trust, &error);
    if (error) CFRelease(error);
    if (trust) CFRelease(trust);
    CFRelease(policy); CFRelease(root); CFRelease(leaf);
    return accepted;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSString *directory = @(argv[1]);
        NSData *leaf = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"leaf.der"]];
        NSData *root = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"root.der"]];
        if (!leaf || !root) return 2;
        NSMutableData *changed = [leaf mutableCopy];
        ((uint8_t *)changed.mutableBytes)[changed.length-1] ^= 1;
        struct { const char *name; NSData *certificate; NSString *host; double date; BOOL anchor, expected; } cases[] = {
            {"trusted", leaf, @"trust.runtime.test", 0, YES, YES},
            {"wrong-host", leaf, @"wrong.runtime.test", 0, YES, NO},
            {"untrusted-root", leaf, @"trust.runtime.test", 0, NO, NO},
            {"expired-at-verify-date", leaf, @"trust.runtime.test", 4*86400, YES, NO},
            {"changed-signature", changed, @"trust.runtime.test", 0, YES, NO},
        };
        int failures = 0;
        for (unsigned i=0; i<sizeof(cases)/sizeof(*cases); ++i) {
            BOOL accepted = evaluate(cases[i].certificate, root, cases[i].host, cases[i].date, cases[i].anchor);
            printf("%s accepted=%d expected=%d\n", cases[i].name, accepted, cases[i].expected);
            failures += accepted != cases[i].expected;
        }
        printf("%s\n", failures ? "FAILED" : "PASSED");
        return failures != 0;
    }
}
