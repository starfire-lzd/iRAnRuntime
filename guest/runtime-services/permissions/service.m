// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <string.h>
#import "../../xpc/listener.h"
#import "../motion/source.h"
#import "service.h"

extern pid_t runtime_peer_pid(xpc_connection_t) __asm__("_xpc_connection_get_pid");
static RuntimeXpcListener *listener;

static bool declaresMotion(xpc_connection_t peer) {
    int (*pathForPID)(int, void *, uint32_t) = dlsym(RTLD_DEFAULT, "proc_pidpath");
    char path[4096] = {0};
    pid_t pid = runtime_peer_pid(peer);
    if (pid <= 0 || !pathForPID || pathForPID(pid, path, sizeof path) <= 0) return false;
    NSURL *url = [NSURL fileURLWithPath:@(path)];
    NSURL *directory = url.URLByDeletingLastPathComponent;
    if ([directory.pathExtension isEqualToString:@"app"]) url = directory;
    NSDictionary *info = CFBridgingRelease(CFBundleCopyInfoDictionaryForURL((__bridge CFURLRef)url));
    NSString *purpose = info[@"NSMotionUsageDescription"];
    return [purpose isKindOfClass:NSString.class] &&
        [purpose stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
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
    bool declared = motion && declaresMotion(peer);
    bool allowed = declared && runtime_motion_authorized();
    if (motion && getenv("RUNTIME_TRACE_SERVICES"))
        dprintf(2, "Motion permission preflight=%d declared=%d allowed=%d\n",
                xpc_dictionary_get_bool(request, "preflight"), declared, allowed);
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
