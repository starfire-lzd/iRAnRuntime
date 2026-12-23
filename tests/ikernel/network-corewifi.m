// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <dlfcn.h>

@protocol RuntimeWifiInterface
- (void)activate;
- (void)invalidate;
- (NSString*)interfaceName;
- (BOOL)powerOn;
- (id)currentScanResult;
- (NSInteger)RSSI;
- (NSArray*)performScanWithParameters:(id)parameters error:(NSError**)error;
- (BOOL)associateWithParameters:(id)parameters error:(NSError**)error;
- (void)disassociateWithReason:(NSInteger)reason;
- (NSString*)networkName;
- (void)setSSID:(NSString*)ssid;
- (void)setPassword:(NSString*)password;
- (void)setScanResult:(id)result;
@end

static id<RuntimeWifiInterface> client;

int corewifi_status(void) {
    @autoreleasepool {
        if (!client) {
            if (!dlopen("/System/Library/PrivateFrameworks/CoreWiFi.framework/CoreWiFi", RTLD_LAZY)) {
                fprintf(stderr, "NetworkProbe CoreWiFi load failed %s\n", dlerror());
                return 0;
            }
            client = [[NSClassFromString(@"CWFInterface") alloc] init];
            if (!client) return 0;
            [client activate];
        }
        NSString* interface = [client interfaceName];
        BOOL power = [client powerOn];
        id result = [client currentScanResult];
        NSInteger rssi = [client RSSI];
        fprintf(stderr, "NetworkProbe CoreWiFi en0=%d power=%d scan=%d rssi=%ld\n",
                [interface isEqualToString:@"en0"], power, result != nil, (long)rssi);
        return [interface isEqualToString:@"en0"] && power && result && rssi < 0;
    }
}

extern int network_address_ready(void);
extern void network_service_status(void);

static BOOL waitForNetwork(NSString *target, BOOL connected) {
    for (int i = 0; i < 140; ++i) {
        NSString *name = [client networkName];
        if (name && [name isEqual:target] == connected && network_address_ready() && corewifi_status())
            return YES;
        [NSThread sleepForTimeInterval:0.25];
    }
    return NO;
}

int corewifi_control(void) {
    @autoreleasepool {
        NSString *path = @"/private/var/tmp/network-join";
        NSString *input = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        NSArray *fields = [input componentsSeparatedByString:@"\n"];
        if (fields.count < 2 || ![fields[0] length]) return 0;
        NSString *target = fields[0];
        if ([[client networkName] isEqual:target]) {
            fprintf(stderr, "NetworkProbe target already active\n");
            return 0;
        }
        for (int step = 1; step <= 2; ++step) {
            NSError *error = nil;
            id params = [[NSClassFromString(@"CWFScanParameters") alloc] init];
            [params setSSID:target];
            NSArray *rows = [client performScanWithParameters:params error:&error];
            id selected = nil;
            for (id<RuntimeWifiInterface> row in rows) {
                if ([[row networkName] isEqual:target] && (!selected || [row RSSI] > [selected RSSI]))
                    selected = row;
            }
            fprintf(stderr, "NetworkProbe scan=%lu selected=%d code=%ld\n",
                    (unsigned long)rows.count, !!selected, (long)error.code);
            if (!selected) return 0;
            id join = [[NSClassFromString(@"CWFAssocParameters") alloc] init];
            [join setScanResult:selected];
            [join setPassword:fields[1]];
            BOOL joined = [client associateWithParameters:join error:&error];
            fprintf(stderr, "NetworkProbe join=%d step=%d code=%ld\n", joined, step, (long)error.code);
            if (!joined || !waitForNetwork(target, YES)) return 0;
            fprintf(stderr, "NetworkProbe associated step=%d address=1\n", step);
            if (getenv("NETWORK_PROBE_HOLD")) {
                BOOL held = YES;
                for (int second = 0; held && second < 30; ++second) {
                    [NSThread sleepForTimeInterval:1];
                    held = [[client networkName] isEqual:target] && network_address_ready();
                }
                network_service_status();
                fprintf(stderr, "NetworkProbe held=%d step=%d\n", held, step);
                if (!held) return 0;
            }
            fprintf(stderr, "NetworkProbe release step=%d\n", step);
            [client disassociateWithReason:8];
            if (!waitForNetwork(target, NO)) return 0;
            fprintf(stderr, "NetworkProbe disconnected step=%d\n", step);
        }
        return 1;
    }
}
