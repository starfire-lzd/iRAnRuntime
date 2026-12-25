// SPDX-License-Identifier: GPL-3.0-or-later
// CarPlay setup prompt presenter. Runs with the same
// com.apple.private.carkit.setupPromptDirector entitlement as CarPlaySetup.
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <unistd.h>
#include "../../ipc/unix.h"
#include "prompt-protocol.h"
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <sys/socket.h>
#include <time.h>
#include "service.h"
#include "sharing.h"
#include "remote-alert.h"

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

static BOOL rt_send(int fd, uint32_t command, uint32_t identifier, BOOL accepted, NSString *kind) {
    NSData *payload = [kind dataUsingEncoding:NSUTF8StringEncoding];
    CP_PromptMessage message = { .magic = CP_PROMPT_MAGIC, .command = command,
        .requestId = identifier, .value = accepted, .length = (uint32_t)payload.length,
        .payload = payload.bytes };
    NSMutableData *packet = [NSMutableData dataWithLength:cp_size_PromptMessage(&message)];
    if (!cp_write_PromptMessage(packet.mutableBytes, packet.length, &message)) return NO;
    return runtime_write_all(fd, packet.bytes, packet.length);
}

@interface RTPromptPresenter : NSObject <CRSetupPromptPresenterService>
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *requests;
@property(nonatomic) int socket;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) BOOL invalidated;
@property(nonatomic) uint32_t nextIdentifier;
@property(nonatomic, strong) NSNumber *statusIdentifier;
- (void)invalidateRequests;
- (void)clearStatus;
- (void)showStatus:(NSString *)kind cancel:(void (^)(void))cancel;
@end

@implementation RTPromptPresenter
- (instancetype)init {
    self = [super init];
    if (self) {
        self.socket = -1;
        self.queue = dispatch_get_main_queue();
        self.requests = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)finishRequest:(NSNumber *)identifier accepted:(BOOL)accepted {
    NSDictionary *request = self.requests[identifier];
    if (!request) return;
    [self.requests removeObjectForKey:identifier];
    if ([identifier isEqual:self.statusIdentifier]) self.statusIdentifier = nil;
    dispatch_block_t timeout = request[@"timeout"];
    if (timeout) dispatch_block_cancel(timeout);
    if (self.socket >= 0) rt_send(self.socket, CP_PROMPT_CANCEL, identifier.unsignedIntValue, NO, nil);
    rt_log(@"prompt=%@ response=%@", request[@"kind"], accepted ? @"accepted" : @"declined");
    void (^handler)(BOOL) = request[@"handler"];
    if (handler) handler(accepted);
}
- (void)clearStatus {
    if (!self.statusIdentifier) return;
    [self.requests removeObjectForKey:self.statusIdentifier];
    if (self.socket >= 0) rt_send(self.socket, CP_PROMPT_CANCEL, self.statusIdentifier.unsignedIntValue, NO, nil);
    self.statusIdentifier = nil;
}
- (void)showStatus:(NSString *)kind cancel:(void (^)(void))cancel {
    dispatch_async(self.queue, ^{
        if (self.invalidated || self.socket < 0) return;
        [self clearStatus];
        NSNumber *identifier = @(++self.nextIdentifier);
        NSMutableDictionary *request = [@{@"kind": kind} mutableCopy];
        if (cancel) request[@"handler"] = [^(BOOL accepted) { if (!accepted) cancel(); } copy];
        self.requests[identifier] = request;
        self.statusIdentifier = identifier;
        if (!rt_send(self.socket, CP_PROMPT_REQUEST, identifier.unsignedIntValue, NO, kind))
            [self clearStatus];
    });
}
- (void)invalidateRequests {
    self.invalidated = YES;
    [self clearStatus];
    for (NSNumber *identifier in self.requests.allKeys) [self finishRequest:identifier accepted:NO];
}
- (void)confirmPrompt:(NSString *)kind handler:(void (^)(BOOL response))handler {
    if (!handler) return;
    dispatch_async(self.queue, ^{
        if (self.invalidated || self.socket < 0) { handler(NO); return; }
        [self clearStatus];
        NSNumber *identifier = @(++self.nextIdentifier);
        __weak RTPromptPresenter *active = self;
        dispatch_block_t timeout = dispatch_block_create(0, ^{ [active finishRequest:identifier accepted:NO]; });
        self.requests[identifier] = @{@"kind": kind, @"handler": [handler copy], @"timeout": timeout};
        if (!rt_send(self.socket, CP_PROMPT_REQUEST, identifier.unsignedIntValue, NO, kind)) {
            [self finishRequest:identifier accepted:NO];
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), self.queue, timeout);
        rt_log(@"prompt=%@ request=%@", kind, identifier);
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
    [self showStatus:@"waitingOnMessaging" cancel:nil];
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
    [self showStatus:@"waitingOnStartSession" cancel:handler];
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
    [self showStatus:@"assetProgress" cancel:cancelHandler];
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
    [self showStatus:@"setupCarKeys" cancel:cancelHandler];
}
- (void)presentCheckForSoftwareUpdatesWithCompletionHandler:(void (^)(BOOL response))handler {
    rt_log(@"prompt=checkForSoftwareUpdates");
    [self confirmPrompt:@"checkForSoftwareUpdates" handler:handler];
}
@end

static NSXPCConnection *g_connection;
static int g_attempt;
static BOOL g_directorRequested;
static dispatch_queue_t g_prompt_queue;
static unsigned g_prompt_generation;
static atomic_int g_prompt_running;
static atomic_bool g_prompt_ready;
static pthread_t g_prompt_reader;
static BOOL g_reader_started;
static pthread_mutex_t g_transport_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_retry = PTHREAD_COND_INITIALIZER;
static int g_prompt_fd = -1;

static int prompt_fd(void) {
    pthread_mutex_lock(&g_transport_lock);
    int fd = g_prompt_fd;
    pthread_mutex_unlock(&g_transport_lock);
    return fd;
}

static void connectDirector(void) {
    if (!atomic_load(&g_prompt_running) || g_connection || !g_directorRequested) return;
    int fd = prompt_fd();
    if (fd < 0) return;
    int attempt = g_attempt++;
    unsigned generation = g_prompt_generation;
    SEL initSelector = NSSelectorFromString(@"initWithMachServiceName:options:");
    typedef id (*InitMachFn)(id, SEL, NSString *, NSUInteger);
    NSXPCConnection *connection = ((InitMachFn)objc_msgSend)([NSXPCConnection alloc], initSelector,
                                                             @"com.apple.carkit.setupPromptDirector.service", 0);
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptDirectorService)];
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(CRSetupPromptPresenterService)];
    RTPromptPresenter *presenter = [[RTPromptPresenter alloc] init];
    presenter.queue = g_prompt_queue;
    presenter.socket = fd;
    connection.exportedObject = presenter;
    __weak NSXPCConnection *activeConnection = connection;
    connection.invalidationHandler = ^{
        rt_log(@"connection invalidated attempt=%d", attempt);
        dispatch_async(g_prompt_queue, ^{
            if (g_prompt_generation != generation || g_connection != activeConnection) return;
            presenter.socket = -1;
            [presenter invalidateRequests];
            g_connection = nil;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), g_prompt_queue, ^{
                if (g_prompt_generation == generation) connectDirector();
            });
        });
    };
    connection.interruptionHandler = ^{
        rt_log(@"connection interrupted attempt=%d", attempt);
        [activeConnection invalidate];
    };
    [connection resume];
    g_connection = connection;
    rt_log(@"connection start attempt=%d pid=%d", attempt, getpid());
    id<CRSetupPromptDirectorService> director = [connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        rt_log(@"connection error=%@ attempt=%d", error, attempt);
        dispatch_async(g_prompt_queue, ^{
            if (activeConnection && g_connection == activeConnection && g_prompt_generation == generation)
                runtime_prompt_alert_ready(NO, error);
        });
        [activeConnection invalidate];
    }];
    [director presenterIsReadyWithCompletion:^(BOOL accepted, NSError *error) {
        rt_log(@"presenterIsReady ok accepted=%d error=%@ attempt=%d", accepted, error, attempt);
        dispatch_async(g_prompt_queue, ^{
            if (activeConnection && g_connection == activeConnection && g_prompt_generation == generation)
                runtime_prompt_alert_ready(accepted, error);
        });
    }];
}

static void disconnectDirector(void) {  // g_prompt_queue
    NSXPCConnection *connection = g_connection;
    g_connection = nil;
    RTPromptPresenter *presenter = (RTPromptPresenter *)connection.exportedObject;
    presenter.socket = -1;
    [presenter invalidateRequests];
    [connection invalidate];
}

static void *readPrompts(void *unused) {
    (void)unused;
    while (atomic_load(&g_prompt_running)) {
        @autoreleasepool {
            int fd = runtime_connect_unix("/private/var/tmp/carplay-prompt.sock");
            pthread_mutex_lock(&g_transport_lock);
            if (!atomic_load(&g_prompt_running)) {
                pthread_mutex_unlock(&g_transport_lock);
                if (fd >= 0) close(fd);
                break;
            }
            g_prompt_fd = fd;
            pthread_mutex_unlock(&g_transport_lock);
            if (fd >= 0 && rt_send(fd, CP_PROMPT_HELLO, 0, NO, nil)) {
                dispatch_sync(g_prompt_queue, ^{ connectDirector(); });
                uint8_t packet[CP_PROMPT_HEADER_MIN_BYTES];
                while (atomic_load(&g_prompt_running) && runtime_read_all(fd, packet, sizeof packet)) {
                    CP_PromptHeader message;
                    if (!cp_read_PromptHeader(packet, sizeof packet, &message) || message.length) break;
                    dispatch_sync(g_prompt_queue, ^{
                        if (!atomic_load(&g_prompt_running)) return;
                        if (message.command == CP_PROMPT_STATE) {
                            atomic_store(&g_prompt_ready, message.value == 1);
                            if (!message.value) {
                                runtime_sharing_reset();
                                runtime_prompt_alert_disconnect();
                            }
                        }
                        if (message.command == CP_PROMPT_PRESENTED)
                            runtime_prompt_alert_shown(message.requestId, message.value == 1);
                        if (message.command == CP_PROMPT_DISMISSED)
                            runtime_prompt_alert_dismissed(message.requestId, nil);
                        if (message.command == CP_PROMPT_CONNECT) {
                            g_directorRequested = YES;
                            connectDirector();
                        }
                        RTPromptPresenter *presenter = (RTPromptPresenter *)g_connection.exportedObject;
                        if (message.command == CP_PROMPT_RESPONSE)
                            [presenter finishRequest:@(message.requestId) accepted:message.value == 1];
                    });
                }
            }
            atomic_store(&g_prompt_ready, false);
            runtime_sharing_reset();
            runtime_prompt_alert_disconnect();
            dispatch_sync(g_prompt_queue, ^{ disconnectDirector(); });
            pthread_mutex_lock(&g_transport_lock);
            g_prompt_fd = -1;
            if (fd >= 0) close(fd);
            if (atomic_load(&g_prompt_running)) {
                struct timespec retry = {.tv_sec = time(NULL) + 1};
                pthread_cond_timedwait(&g_retry, &g_transport_lock, &retry);
            }
            pthread_mutex_unlock(&g_transport_lock);
        }
    }
    return NULL;
}

int runtime_prompt_start(void) {
    if (g_reader_started) return 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_prompt_queue = dispatch_queue_create("dev.iosruntime.prompt", DISPATCH_QUEUE_SERIAL); });
    dispatch_sync(g_prompt_queue, ^{
        ++g_prompt_generation;
        g_directorRequested = NO;
    });
    int error = runtime_sharing_start(^BOOL { return atomic_load(&g_prompt_ready); });
    if (error) return error;
    unsigned generation = g_prompt_generation;
    error = runtime_prompt_alert_start(^BOOL { return atomic_load(&g_prompt_ready); }, ^(uint32_t token) {
        dispatch_async(g_prompt_queue, ^{
            if (g_prompt_generation != generation || !atomic_load(&g_prompt_running)) return;
            g_directorRequested = YES;
            if (!rt_send(prompt_fd(), CP_PROMPT_PRESENT, token, NO, @"carplaySetup")) {
                runtime_prompt_alert_shown(token, NO);
                return;
            }
            connectDirector();
        });
    }, ^(uint32_t token) {
        dispatch_async(g_prompt_queue, ^{
            if (g_prompt_generation != generation) return;
            rt_send(prompt_fd(), CP_PROMPT_DISMISS, token, NO, nil);
            g_directorRequested = NO;
            disconnectDirector();
        });
    });
    if (error) { runtime_sharing_stop(); return error; }
    atomic_store(&g_prompt_running, 1);
    error = pthread_create(&g_prompt_reader, NULL, readPrompts, NULL);
    if (error) {
        atomic_store(&g_prompt_running, 0);
        runtime_prompt_alert_stop();
        runtime_sharing_stop();
        return error;
    }
    g_reader_started = YES;
    rt_log(@"start pid=%d", getpid());
    return 0;
}

void runtime_prompt_stop(void) {
    if (!g_reader_started) return;
    atomic_store(&g_prompt_ready, false);
    runtime_prompt_alert_stop();
    runtime_sharing_stop();
    atomic_store(&g_prompt_running, 0);
    pthread_mutex_lock(&g_transport_lock);
    if (g_prompt_fd >= 0) shutdown(g_prompt_fd, SHUT_RDWR);
    pthread_cond_signal(&g_retry);
    pthread_mutex_unlock(&g_transport_lock);
    pthread_join(g_prompt_reader, NULL);
    g_reader_started = NO;
    dispatch_sync(g_prompt_queue, ^{
        ++g_prompt_generation;
        g_directorRequested = NO;
        disconnectDirector();
    });
    rt_log(@"stopped pid=%d", getpid());
}

#ifndef RUNTIME_PROMPT_EMBEDDED
int main(void) {
    @autoreleasepool {
        int error = runtime_prompt_start();
        if (error) return error;
        [[NSRunLoop mainRunLoop] run];
        runtime_prompt_stop();
    }
    return 0;
}
#endif
