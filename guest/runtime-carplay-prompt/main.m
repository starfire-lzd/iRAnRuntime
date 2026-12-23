// SPDX-License-Identifier: GPL-3.0-or-later
// Standalone CarPlay setup prompt presenter. Runs with the same
// com.apple.private.carkit.setupPromptDirector entitlement as CarPlaySetup.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <unistd.h>

static void rt_log(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *message = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    fprintf(stderr, "[CarPlayPrompt] %s\n", message.UTF8String);
    FILE *file = fopen("/private/var/tmp/carplay-prompt.log", "a");
    if (file) {
        fprintf(file, "[CarPlayPrompt] %s\n", message.UTF8String);
        fclose(file);
    }
}

@protocol CRSetupPromptDirectorService <NSObject>
- (void)presenterIsReadyWithCompletion:(void (^)(BOOL accepted, NSError *error))completion;
- (void)presenterDidDismissWithCompletion:(void (^)(BOOL accepted))completion;
- (void)presenterRequestsAssetProgressWithCompletion:(void (^)(id progress))completion;
@end

@protocol CRSetupPromptPresenterService <NSObject>
- (void)presentBluetoothConfirmationPromptForVehicleName:(NSString *)name numericCode:(id)code responseHandler:(void (^)(BOOL response))handler;
- (void)presentBluetoothContactsSyncPromptWithResponseHandler:(void (^)(BOOL response))handler;
- (void)presentBluetoothFailedPromptForVehicleName:(NSString *)name isTimeout:(BOOL)timeout responseHandler:(void (^)(BOOL response))handler;
- (void)presentWaitingOnMessagingPrompt;
- (void)presentAllowWhileLockedPromptForVehicleName:(NSString *)name responseHandler:(void (^)(BOOL response))handler;
- (void)presentRouteSharingInfoPromptForBrand:(id)brand reason:(id)reason responseHandler:(void (^)(BOOL response))handler;
- (void)presentRouteSharingPermissionPromptForVehicleName:(NSString *)name brand:(id)brand responseHandler:(void (^)(BOOL response))handler;
- (void)presentUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(BOOL response))handler;
- (void)presentConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(BOOL response))handler;
- (void)presentWaitingOnStartSessionPromptWithResponseHandler:(void (^)(void))handler;
- (void)presentEnhancedIntegrationPromptForVehicleName:(NSString *)name responseHandler:(void (^)(BOOL response))handler;
- (void)presentAssetSupportingUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(BOOL response))handler;
- (void)presentAssetSupportingConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(BOOL response))handler;
- (void)presentAssetProgressPromptForVehicleName:(NSString *)name cancelHandler:(void (^)(void))cancelHandler;
- (void)presentAssetUnavailablePromptWithDescription:(NSString *)description responseHandler:(void (^)(BOOL response))handler;
- (void)presentOnboardingPromptForVehicleName:(NSString *)name features:(NSUInteger)features appClipIDs:(id)clips confirmationHandler:(void (^)(BOOL response))handler;
- (void)presentAssetReadySoonPromptForVehicleName:(NSString *)name confirmationHandler:(void (^)(BOOL response))handler;
- (void)presentSetupCarKeysPromptForVehicleName:(NSString *)name carKeyInfo:(id)info cancelHandler:(void (^)(void))cancelHandler;
- (void)presentCheckForSoftwareUpdatesWithCompletionHandler:(void (^)(BOOL response))handler;
@end

@interface RTPromptPresenter : NSObject <CRSetupPromptPresenterService>
@property(nonatomic, copy) NSString *requestDirectory;
@property(nonatomic, strong) NSMutableDictionary *requests;
@property(nonatomic, strong) NSTimer *requestTimer;
- (void)invalidateRequests;
@end

@implementation RTPromptPresenter
- (instancetype)init {
    self = [super init];
    if (self) {
        char directory[] = "/private/var/tmp/carplay-prompts.XXXXXX";
        if (mkdtemp(directory)) self.requestDirectory = @(directory);
        self.requests = [NSMutableDictionary dictionary];
        __weak RTPromptPresenter *presenter = self;
        self.requestTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
            [presenter pollRequests];
        }];
    }
    return self;
}
- (void)finishRequest:(NSString *)identifier accepted:(BOOL)accepted {
    NSDictionary *request = self.requests[identifier];
    if (!request) return;
    [self.requests removeObjectForKey:identifier];
    NSFileManager *files = [NSFileManager defaultManager];
    [files removeItemAtPath:request[@"path"] error:NULL];
    [files removeItemAtPath:request[@"choice"] error:NULL];
    rt_log(@"prompt=%@ response=%@", request[@"kind"], accepted ? @"accepted" : @"declined");
    void (^handler)(BOOL) = request[@"handler"];
    handler(accepted);
}
- (void)pollRequests {
    NSFileManager *files = [NSFileManager defaultManager];
    for (NSString *identifier in self.requests.allKeys) {
        NSDictionary *request = self.requests[identifier];
        if ([request[@"deadline"] timeIntervalSinceNow] <= 0 ||
            ![files fileExistsAtPath:request[@"path"]]) {
            [self finishRequest:identifier accepted:NO];
            continue;
        }
        NSString *choice = [NSString stringWithContentsOfFile:request[@"choice"] encoding:NSUTF8StringEncoding error:NULL];
        if ([files fileExistsAtPath:request[@"choice"]]) {
            choice = [choice stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            [self finishRequest:identifier accepted:[choice isEqualToString:@"yes"]];
        }
    }
}
- (void)invalidateRequests {
    [self.requestTimer invalidate];
    self.requestTimer = nil;
    for (NSString *identifier in self.requests.allKeys) [self finishRequest:identifier accepted:NO];
    if (self.requestDirectory) [[NSFileManager defaultManager] removeItemAtPath:self.requestDirectory error:NULL];
    self.requestDirectory = nil;
}
- (void)confirmPrompt:(NSString *)kind handler:(void (^)(BOOL response))handler {
    if (!handler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.requestDirectory) { handler(NO); return; }
        NSString *identifier = [NSUUID UUID].UUIDString;
        NSString *path = [self.requestDirectory stringByAppendingPathComponent:[identifier stringByAppendingString:@".request"]];
        NSString *choice = [path stringByAppendingString:@".choice"];
        // A choice belongs only to a published request, never to future prompts.
        [[NSFileManager defaultManager] removeItemAtPath:choice error:NULL];
        NSString *prompt = [NSString stringWithFormat:
            @"prompt=%@\nExpires in 60 seconds. In the guest temporary directory, approve: printf 'yes\\n' > '%@'\nDecline/cancel: printf 'no\\n' > '%@'\n", kind, choice, choice];
        if (![prompt writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]) {
            handler(NO);
            return;
        }
        self.requests[identifier] = @{@"kind": kind, @"path": path, @"choice": choice,
            @"deadline": [NSDate dateWithTimeIntervalSinceNow:60], @"handler": [handler copy]};
        rt_log(@"%@request=%@", prompt, path);
    });
}
- (void)presentBluetoothConfirmationPromptForVehicleName:(NSString *)name numericCode:(id)code responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=bluetoothConfirmation vehicle=%@", name);
    (void)code;
    [self confirmPrompt:@"bluetoothConfirmation" handler:handler];
}
- (void)presentBluetoothContactsSyncPromptWithResponseHandler:(void (^)(BOOL response))handler {
    [self confirmPrompt:@"bluetoothContactsSync" handler:handler];
}
- (void)presentBluetoothFailedPromptForVehicleName:(NSString *)name isTimeout:(BOOL)timeout responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=bluetoothFailed vehicle=%@ timeout=%d", name, timeout);
    if (handler) handler(NO);
}
- (void)presentWaitingOnMessagingPrompt {
    rt_log(@"prompt=waitingOnMessaging");
}
- (void)presentAllowWhileLockedPromptForVehicleName:(NSString *)name responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=allowWhileLocked vehicle=%@", name);
    [self confirmPrompt:@"allowWhileLocked" handler:handler];
}
- (void)presentRouteSharingInfoPromptForBrand:(id)brand reason:(id)reason responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=routeSharingInfo brand=%@ reason=%@", brand, reason);
    [self confirmPrompt:@"routeSharingInfo" handler:handler];
}
- (void)presentRouteSharingPermissionPromptForVehicleName:(NSString *)name brand:(id)brand responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=routeSharingPermission vehicle=%@ brand=%@", name, brand);
    [self confirmPrompt:@"routeSharingPermission" handler:handler];
}
- (void)presentUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=useWireless enablement=%lu variant=%lu", (unsigned long)enablement, (unsigned long)variant);
    [self confirmPrompt:@"useWireless" handler:handler];
}
- (void)presentConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=connect bluetoothOnly=%d enablement=%lu", bluetoothOnly, (unsigned long)enablement);
    [self confirmPrompt:@"connect" handler:handler];
}
- (void)presentWaitingOnStartSessionPromptWithResponseHandler:(void (^)(void))handler {
    // The handler is carkitd's dismiss/cancel callback; keep it pending while waiting for StartSession.
    rt_log(@"prompt=waitingOnStartSession pending");
}
- (void)presentEnhancedIntegrationPromptForVehicleName:(NSString *)name responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=enhancedIntegration vehicle=%@", name);
    [self confirmPrompt:@"enhancedIntegration" handler:handler];
}
- (void)presentAssetSupportingUseWirelessPromptWithWirelessEnablement:(NSUInteger)enablement declineVariant:(NSUInteger)variant responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=assetUseWireless enablement=%lu variant=%lu", (unsigned long)enablement, (unsigned long)variant);
    [self confirmPrompt:@"assetUseWireless" handler:handler];
}
- (void)presentAssetSupportingConnectPromptWithBluetoothOnlyOption:(BOOL)bluetoothOnly wirelessEnablement:(NSUInteger)enablement responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=assetConnect bluetoothOnly=%d enablement=%lu", bluetoothOnly, (unsigned long)enablement);
    [self confirmPrompt:@"assetConnect" handler:handler];
}
- (void)presentAssetProgressPromptForVehicleName:(NSString *)name cancelHandler:(void (^)(void))cancelHandler {
    rt_log(@"prompt=assetProgress vehicle=%@", name);
}
- (void)presentAssetUnavailablePromptWithDescription:(NSString *)description responseHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=assetUnavailable description=%@", description);
    [self confirmPrompt:@"assetUnavailable" handler:handler];
}
- (void)presentOnboardingPromptForVehicleName:(NSString *)name features:(NSUInteger)features appClipIDs:(id)clips confirmationHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=onboarding vehicle=%@", name);
    [self confirmPrompt:@"onboarding" handler:handler];
}
- (void)presentAssetReadySoonPromptForVehicleName:(NSString *)name confirmationHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=assetReadySoon vehicle=%@", name);
    [self confirmPrompt:@"assetReadySoon" handler:handler];
}
- (void)presentSetupCarKeysPromptForVehicleName:(NSString *)name carKeyInfo:(id)info cancelHandler:(void (^)(void))cancelHandler {
    rt_log(@"prompt=setupCarKeys vehicle=%@", name);
}
- (void)presentCheckForSoftwareUpdatesWithCompletionHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=checkForSoftwareUpdates");
    [self confirmPrompt:@"checkForSoftwareUpdates" handler:handler];
}
@end

static NSXPCConnection *g_connection;
static int g_attempt;

static void connectDirector(void) {
    int attempt = g_attempt++;
    SEL initSelector = NSSelectorFromString(@"initWithMachServiceName:options:");
    typedef id (*InitMachFn)(id, SEL, NSString *, NSUInteger);
    NSXPCConnection *connection = ((InitMachFn)objc_msgSend)([NSXPCConnection alloc], initSelector,
                                                             @"com.apple.carkit.setupPromptDirector.service", 0);
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptDirectorService)];
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptPresenterService)];
    RTPromptPresenter *presenter = [[RTPromptPresenter alloc] init];
    connection.exportedObject = presenter;
    connection.invalidationHandler = ^{
        rt_log(@"connection invalidated attempt=%d", attempt);
        dispatch_async(dispatch_get_main_queue(), ^{
            [presenter invalidateRequests];
            g_connection = nil;
        });
    };
    __weak NSXPCConnection *activeConnection = connection;
    connection.interruptionHandler = ^{
        rt_log(@"connection interrupted attempt=%d", attempt);
        [activeConnection invalidate];
    };
    [connection resume];
    g_connection = connection;
    rt_log(@"connection start attempt=%d pid=%d", attempt, getpid());
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_connection != connection) return;
        id<CRSetupPromptDirectorService> director = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
            rt_log(@"connection error=%@ attempt=%d", error, attempt);
            [connection invalidate];
        }];
        [director presenterIsReadyWithCompletion:^(BOOL accepted, NSError *error) {
            rt_log(@"presenterIsReady ok accepted=%d error=%@ attempt=%d", accepted, error, attempt);
        }];
    });
}

int main(void) {
    @autoreleasepool {
        rt_log(@"start pid=%d", getpid());
        [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *timer) {
            (void)timer;
            if (!g_connection && unlink("/private/var/tmp/carplay-prompt-connect") == 0) {
                rt_log(@"connect requested");
                connectDirector();
            }
        }];
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
