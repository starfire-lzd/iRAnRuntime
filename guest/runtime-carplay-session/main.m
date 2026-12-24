#define _XOPEN_SOURCE 700
#define _DARWIN_C_SOURCE 1
// SPDX-License-Identifier: GPL-3.0-or-later
// Trace the native CarPlay session handler owned by airplayd.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <errno.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <CoreFoundation/CoreFoundation.h>
#include "../ipc/unix.h"
#include "../runtime-services/carplay-prompt/prompt-protocol.h"

static void rt_log(NSString *message) {
    NSString *line = [message stringByAppendingString:@"\n"];
    fprintf(stderr, "[CarPlaySession] %s", line.UTF8String);
    int fd = open("/private/var/tmp/carplay-session.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    write(fd, line.UTF8String, strlen(line.UTF8String));
    close(fd);
}

static int (*g_real_connect)(int, const struct sockaddr *, socklen_t);
static int (*g_real_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **);

static const char *rt_addr_desc(const struct sockaddr *sa, char *buf, size_t n) {
    if (!sa) return "null";
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)sa;
        char ip[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip));
        snprintf(buf, n, "AF_INET %s:%u", ip, ntohs(a->sin_port));
    } else if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *a = (const struct sockaddr_in6 *)sa;
        char ip[INET6_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET6, &a->sin6_addr, ip, sizeof(ip));
        snprintf(buf, n, "AF_INET6 [%s]:%u scope=%u", ip, ntohs(a->sin6_port), a->sin6_scope_id);
    } else {
        snprintf(buf, n, "family=%d", sa->sa_family);
    }
    return buf;
}

static int rt_connect(int fd, const struct sockaddr *sa, socklen_t len) {
    if (!g_real_connect) g_real_connect = dlsym(RTLD_NEXT, "connect");
    char desc[160];
    rt_addr_desc(sa, desc, sizeof(desc));
    errno = 0;
    int r = g_real_connect(fd, sa, len);
    int e = errno;
    rt_log([NSString stringWithFormat:@"connect fd=%d target=%s len=%u ret=%d errno=%d(%s)", fd, desc, len, r, e, strerror(e)]);
    errno = e;
    return r;
}

static int rt_getaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    if (!g_real_getaddrinfo) g_real_getaddrinfo = dlsym(RTLD_NEXT, "getaddrinfo");
    errno = 0;
    int r = g_real_getaddrinfo(node, service, hints, res);
    int e = errno;
    rt_log([NSString stringWithFormat:@"getaddrinfo node=%s service=%s family=%d ret=%d errno=%d(%s)", node ? node : "(null)", service ? service : "(null)", hints ? hints->ai_family : -1, r, e, strerror(e)]);
    errno = e;
    return r;
}

#define RT_INTERPOSE(replacement, replacee) \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } \
    _rt_interpose_##replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&replacee };
RT_INTERPOSE(rt_connect, connect)
RT_INTERPOSE(rt_getaddrinfo, getaddrinfo)

static IMP g_client_advertise_wifi_uuid_imp;
static IMP g_client_advertise_wifi_host_imp;
static IMP g_air_start_imp;
static IMP g_air_add_helper_imp;
static IMP g_air_remove_helper_imp;
static IMP g_air_advertise_wifi_uuid_imp;
static IMP g_air_advertise_wifi_host_imp;
static IMP g_air_check_advertising_imp;
static IMP g_air_bonjour_imp;
static IMP g_client_start_imp;
static IMP g_client_bonjour_imp;
static IMP g_client_set_connection_imp;
static IMP g_client_get_connection_imp;

static void rt_air_start(id self, SEL _cmd, id host, id requestIdentifier, id completion) {
    rt_log([NSString stringWithFormat:@"air.startSessionWithHost self=%p host=%@ request=%@ completion=%p", self, host, requestIdentifier, completion]);
    ((void (*)(id, SEL, id, id, id))g_air_start_imp)(self, _cmd, host, requestIdentifier, completion);
    rt_log(@"air.startSessionWithHost returned");
}

static void rt_air_add_helper(id self, SEL _cmd, void *helper) {
    rt_log([NSString stringWithFormat:@"air.addCarPlayHelper self=%p helper=%p", self, helper]);
    ((void (*)(id, SEL, void *))g_air_add_helper_imp)(self, _cmd, helper);
}

static void rt_air_remove_helper(id self, SEL _cmd, void *helper) {
    rt_log([NSString stringWithFormat:@"air.removeCarPlayHelper self=%p helper=%p", self, helper]);
    ((void (*)(id, SEL, void *))g_air_remove_helper_imp)(self, _cmd, helper);
}

static void rt_air_advertise_wifi_uuid(id self, SEL _cmd, id uuid) {
    rt_log([NSString stringWithFormat:@"air.startAdvertisingWiFiUUID self=%p uuid=%@", self, uuid]);
    ((void (*)(id, SEL, id))g_air_advertise_wifi_uuid_imp)(self, _cmd, uuid);
}

static void rt_air_advertise_wifi_host(id self, SEL _cmd, id uuid, id host) {
    rt_log([NSString stringWithFormat:@"air.startAdvertisingWiFiUUIDHost self=%p uuid=%@ host=%@", self, uuid, host]);
    ((void (*)(id, SEL, id, id))g_air_advertise_wifi_host_imp)(self, _cmd, uuid, host);
}

static void rt_air_check_advertising(id self, SEL _cmd, id uuid) {
    rt_log([NSString stringWithFormat:@"air.checkAdvertisingWiFiUUID self=%p uuid=%@", self, uuid]);
    ((void (*)(id, SEL, id))g_air_check_advertising_imp)(self, _cmd, uuid);
}

static void rt_air_bonjour(id self, SEL _cmd, id host, id completion) {
    rt_log([NSString stringWithFormat:@"air.updateBonjourHost host=%@ completion=%p", host, completion]);
    ((void (*)(id, SEL, id, id))g_air_bonjour_imp)(self, _cmd, host, completion);
}

static void rt_client_advertise_wifi_uuid(id self, SEL _cmd, id uuid) {
    rt_log([NSString stringWithFormat:@"client.startAdvertisingWiFiUUID self=%p uuid=%@", self, uuid]);
    ((void (*)(id, SEL, id))g_client_advertise_wifi_uuid_imp)(self, _cmd, uuid);
}

static void rt_client_advertise_wifi_host(id self, SEL _cmd, id uuid, id host) {
    rt_log([NSString stringWithFormat:@"client.startAdvertisingWiFiUUIDHost self=%p uuid=%@ host=%@", self, uuid, host]);
    ((void (*)(id, SEL, id, id))g_client_advertise_wifi_host_imp)(self, _cmd, uuid, host);
}

static void rt_client_start(id self, SEL _cmd, id host, id requestIdentifier, id completion) {
    rt_log([NSString stringWithFormat:@"client.startSessionWithHost host=%@ request=%@ completion=%p", host, requestIdentifier, completion]);
    ((void (*)(id, SEL, id, id, id))g_client_start_imp)(self, _cmd, host, requestIdentifier, completion);
    rt_log(@"client.startSessionWithHost returned");
}

static void rt_client_bonjour(id self, SEL _cmd, id host, id completion) {
    rt_log([NSString stringWithFormat:@"client.updateBonjourHost host=%@ completion=%p", host, completion]);
    ((void (*)(id, SEL, id, id))g_client_bonjour_imp)(self, _cmd, host, completion);
}

static void rt_client_set_connection(id self, SEL _cmd, id connection) {
    rt_log([NSString stringWithFormat:@"client.setServiceConnection connection=%@", connection]);
    ((void (*)(id, SEL, id))g_client_set_connection_imp)(self, _cmd, connection);
}

static id rt_client_get_connection(id self, SEL _cmd) {
    id connection = ((id (*)(id, SEL))g_client_get_connection_imp)(self, _cmd);
    rt_log([NSString stringWithFormat:@"client.serviceConnection connection=%@", connection]);
    return connection;
}

static void rt_install_hook(Class cls, const char *selectorName, IMP replacement, IMP *original) {
    if (!cls) return;
    Method method = class_getInstanceMethod(cls, sel_registerName(selectorName));
    if (!method) {
        rt_log([NSString stringWithFormat:@"hook missing class=%s sel=%s", class_getName(cls), selectorName]);
        return;
    }
    *original = method_getImplementation(method);
    method_setImplementation(method, replacement);
    rt_log([NSString stringWithFormat:@"hook installed class=%s sel=%s", class_getName(cls), selectorName]);
}

static IMP g_launch_setup;

static void rt_launch_setup(id self, SEL cmd, id info, id errorHandler) {
    // The director has installed its session semaphore before requesting the UI.
    int fd = runtime_connect_unix("/private/var/tmp/carplay-prompt.sock");
    if (fd < 0) {
        ((void (*)(id, SEL, id, id))g_launch_setup)(self, cmd, info, errorHandler);
        return;
    }
    CP_PromptMessage message = { .magic = CP_PROMPT_MAGIC, .command = CP_PROMPT_CONNECT };
    uint8_t packet[CP_PROMPT_MESSAGE_MIN_BYTES];
    cp_write_PromptMessage(packet, sizeof packet, &message);
    int sent = runtime_write_all(fd, packet, sizeof packet);
    close(fd);
    if (!sent) {
        ((void (*)(id, SEL, id, id))g_launch_setup)(self, cmd, info, errorHandler);
        return;
    }
    rt_log(@"setup presenter requested");
}

__attribute__((constructor))
static void rt_carplay_session_init(void) {
    rt_log([NSString stringWithFormat:@"loaded pid=%d", getpid()]);
    rt_install_hook(NSClassFromString(@"CRSetupLauncher"), "launchCarPlaySetupWithUserInfo:errorHandler:",
                    (IMP)rt_launch_setup, &g_launch_setup);
    Class cls = NSClassFromString(@"APCarSessionRequestHandler");
    if (cls) {
        rt_install_hook(cls, "startSessionWithHost:requestIdentifier:completion:", (IMP)rt_air_start, &g_air_start_imp);
        rt_install_hook(cls, "updateBonjourHost:completion:", (IMP)rt_air_bonjour, &g_air_bonjour_imp);
        rt_install_hook(cls, "addCarPlayHelper:", (IMP)rt_air_add_helper, &g_air_add_helper_imp);
        rt_install_hook(cls, "removeCarPlayHelper:", (IMP)rt_air_remove_helper, &g_air_remove_helper_imp);
        rt_install_hook(cls, "startAdvertisingCarPlayControlForWiFiUUID:", (IMP)rt_air_advertise_wifi_uuid, &g_air_advertise_wifi_uuid_imp);
        rt_install_hook(cls, "startAdvertisingCarPlayControlForWiFiUUID:host:", (IMP)rt_air_advertise_wifi_host, &g_air_advertise_wifi_host_imp);
        rt_install_hook(cls, "checkCarPlayControlAdvertisingForWiFiUUID:", (IMP)rt_air_check_advertising, &g_air_check_advertising_imp);
    }
    Class requestClient = NSClassFromString(@"CARSessionRequestClient");
    if (requestClient) {
        rt_install_hook(requestClient, "startSessionWithHost:requestIdentifier:completion:", (IMP)rt_client_start, &g_client_start_imp);
        rt_install_hook(requestClient, "updateBonjourHost:completion:", (IMP)rt_client_bonjour, &g_client_bonjour_imp);
        rt_install_hook(requestClient, "startAdvertisingCarPlayControlForWiFiUUID:", (IMP)rt_client_advertise_wifi_uuid, &g_client_advertise_wifi_uuid_imp);
        rt_install_hook(requestClient, "startAdvertisingCarPlayControlForWiFiUUID:host:", (IMP)rt_client_advertise_wifi_host, &g_client_advertise_wifi_host_imp);
        rt_install_hook(requestClient, "setServiceConnection:", (IMP)rt_client_set_connection, &g_client_set_connection_imp);
        rt_install_hook(requestClient, "serviceConnection", (IMP)rt_client_get_connection, &g_client_get_connection_imp);
    }
}
