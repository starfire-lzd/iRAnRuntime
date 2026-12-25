// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <string.h>
#import "../../xpc/listener.h"
#import <notify.h>
#import "../location/source.h"
#import "../../runtime-manager/running-board.h"
#import "service.h"

extern pid_t runtime_peer_pid(xpc_connection_t) __asm__("_xpc_connection_get_pid");
static RuntimeXpcListener *listener;

bool runtime_declares_usage(pid_t pid, NSString *key) {
    int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
    char path[4096] = {0};
    if (pid <= 0 || !pathForPID || pathForPID(pid, path, sizeof path) <= 0) return false;
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    NSURL *directory = url.URLByDeletingLastPathComponent;
    if ([directory.pathExtension isEqualToString:@"app"]) url = directory;
    NSDictionary *info = CFBridgingRelease(CFBundleCopyInfoDictionaryForURL((__bridge CFURLRef)url));
    NSString *purpose = info[key];
    return [purpose isKindOfClass:NSString.class] &&
        [purpose stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}

bool runtime_hardware_allowed(int operation, NSDictionary *state) {
    NSString *key;
    switch (operation) {
        case RB_BLUETOOTH: key = @"bluetoothAvailable"; break;
        case RB_RECORDING: key = @"microphoneAuthorized"; break;
        case RB_WORKOUT: key = @"motionAuthorized"; break;
        default: return true;
    }
    return [state[@"connected"] boolValue] && [state[key] boolValue];
}

// LocationService serializes host snapshots and the final disconnect.
void runtime_permissions_update(NSDictionary *state) {
    static NSDictionary *previous;
    bool microphone = runtime_hardware_allowed(RB_RECORDING, state);
    bool motion = runtime_hardware_allowed(RB_WORKOUT, state);
    bool bluetooth = runtime_hardware_allowed(RB_BLUETOOTH, state);
    bool changedMic = !previous || microphone != runtime_hardware_allowed(RB_RECORDING, previous);
    bool changedMotion = !previous || motion != runtime_hardware_allowed(RB_WORKOUT, previous);
    if (!changedMic && !changedMotion && bluetooth == runtime_hardware_allowed(RB_BLUETOOTH, previous)) return;
    previous = state;
    [[NSNotificationCenter defaultCenter] postNotificationName:RUNTIME_HARDWARE_STATE_CHANGED object:state];
    if (changedMic) notify_post("com.apple.TCC.kTCCServiceMicrophone.authorization.changed");
    if (changedMotion) notify_post("com.apple.TCC.kTCCServiceMotion.authorization.changed");
}

static void *acceptPeer(xpc_connection_t peer, void *context) {
    (void)context;
    return (__bridge void *)peer;
}

static void handleRequest(void *context, xpc_object_t request) {
    xpc_object_t reply = xpc_dictionary_create_reply(request);
    if (!reply) return;
    xpc_connection_t peer = (__bridge xpc_connection_t)context;
    const char *function = xpc_dictionary_get_string(request, "function");
    const char *service = xpc_dictionary_get_string(request, "service");
    bool motion = function && !strcmp(function, "TCCAccessRequest") &&
        service && !strcmp(service, "kTCCServiceMotion");
    bool microphone = function && !strcmp(function, "TCCAccessRequest") &&
        service && !strcmp(service, "kTCCServiceMicrophone");
    pid_t subject = runtime_peer_pid(peer);
    if (microphone) {
        // Core Audio preflights the requesting client on its XPC connection.
        int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
        char path[4096] = {0};
        if (pathForPID && pathForPID(subject, path, sizeof path) > 0 && !strcmp(path, "/usr/libexec/audiomxd")) {
            xpc_object_t credential = xpc_dictionary_get_value(request,
                "TCC_MSG_REQUEST_AUTHORIZATION_SUBJECT_CREDENTIAL_DICTIONARY_KEY");
            size_t length = 0;
            const void *bytes = credential ? xpc_dictionary_get_data(credential,
                "TCCD_MSG_CREDENTIAL_AUTHENTICATOR_AUDIT_TOKEN_KEY", &length) : NULL;
            audit_token_t token = {0};
            if (bytes && length == sizeof token) memcpy(&token, bytes, length);
            subject = token.val[5];
        }
    }
    bool declared = (motion || microphone) && runtime_declares_usage(subject,
        motion ? @"NSMotionUsageDescription" : @"NSMicrophoneUsageDescription");
    bool allowed = declared && runtime_hardware_allowed(motion ? RB_WORKOUT : RB_RECORDING,
        runtime_location_source_state());
    if (motion && getenv("RUNTIME_TRACE_SERVICES"))
        dprintf(2, "Motion permission preflight=%d declared=%d allowed=%d\n",
                xpc_dictionary_get_bool(request, "preflight"), declared, allowed);
    // Android AppOps can change during the lifetime of the same Guest process.
    if (motion || microphone) xpc_dictionary_set_bool(reply, "do_not_cache", true);
    if (motion || microphone) {
        xpc_dictionary_set_uint64(reply, "auth_value", allowed ? 2 : 0);
        xpc_dictionary_set_uint64(reply, "auth_reason", 2);
        xpc_dictionary_set_uint64(reply, "auth_version", 1);
    }
    xpc_dictionary_set_bool(reply, "result", allowed);
    xpc_connection_send_message(peer, reply);
}

static void closePeer(void *context) {
    (void)context;
}

int runtime_permissions_start(void) {
    int error = 0;
    RuntimeXpcCallbacks callbacks = {acceptPeer, handleRequest, closePeer};
    listener = runtime_xpc_listener_start("com.apple.tccd", "runtime.permissions", &callbacks, NULL, &error);
    return error;
}

void runtime_permissions_stop(void) {
    runtime_xpc_listener_stop(listener);
    listener = NULL;
}
