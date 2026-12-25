// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <errno.h>
#include <string.h>
#include <stdatomic.h>
#include "builtins.h"
#include "dns/service.h"
#include "trust/service.h"
#include "board/service.h"
#include "mobilegestalt/service.h"
#include "carplay-prompt/service.h"
#include "acc-transport/service.h"
#include "location/service.h"
#include "motion/service.h"
#include "permissions/service.h"
#include "text-input/service.h"

typedef struct {
    const char *name;
    const char *alias;
    int (*start)(void);
    void (*stop)(void);
    dispatch_queue_t queue;
    atomic_bool active;
    bool boot, device;
} BuiltinService;

static BuiltinService services[] = {
    {.name = "com.apple.dnssd.service", .start = runtime_dns_start, .stop = runtime_dns_stop, .boot = true},
    {.name = "com.apple.trustd", .start = runtime_trust_start, .stop = runtime_trust_stop, .boot = true},
    {.name = "com.apple.runningboard", .start = runtime_board_start, .stop = runtime_board_stop, .boot = true},
    {.name = "com.apple.mobilegestalt.xpc", .start = runtime_gestalt_start, .stop = runtime_gestalt_stop, .boot = true},
    {.name = "com.apple.locationd.registration", .alias = "com.apple.locationd.synchronous",
     .start = runtime_location_start, .stop = runtime_location_stop, .boot = true},
    {.name = "dev.iosruntime.motion", .start = runtime_motion_start, .stop = runtime_motion_stop, .boot = true},
    {.name = "com.apple.tccd", .start = runtime_permissions_start, .stop = runtime_permissions_stop, .boot = true},
    {.name = RUNTIME_TEXT_MACH, .start = runtime_text_start, .stop = runtime_text_stop, .boot = true},
    {.name = "com.apple.SharingServices", .alias = "dev.iosruntime.remote-alert-presenter",
     .start = runtime_prompt_start, .stop = runtime_prompt_stop, .device = true},
    {.name = "dev.iosruntime.acc-transport", .start = runtime_acc_start, .stop = runtime_acc_stop, .device = true},
};
static atomic_bool device_connected;
static atomic_uint pending_operations;
static atomic_bool stopping;

static BuiltinService *find_service(const char *name) {
    if (!name) return NULL;
    for (size_t i = 0; i < sizeof services / sizeof *services; ++i)
        if (!strcmp(name, services[i].name) ||
            (services[i].alias && !strcmp(name, services[i].alias))) return &services[i];
    return NULL;
}

static dispatch_queue_t lifecycle(BuiltinService *service) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (size_t i = 0; i < sizeof services / sizeof *services; ++i)
            services[i].queue = dispatch_queue_create(services[i].name, DISPATCH_QUEUE_SERIAL);
    });
    return service->queue;
}

bool runtime_builtin_handles(const char *name) { return find_service(name) != NULL; }

int runtime_builtin_start(const char *name) {
    BuiltinService *service = find_service(name);
    if (!service) return ENOENT;
    if (atomic_load(&stopping)) return ECANCELED;
    atomic_fetch_add(&pending_operations, 1);
    dispatch_async(lifecycle(service), ^{
        @autoreleasepool {
            if (atomic_load(&stopping)) { atomic_fetch_sub(&pending_operations, 1); return; }
            int error = service->start();
            atomic_store(&service->active, error == 0);
            if (error) fprintf(stderr, "RuntimeServices %s: %s\n", service->name, strerror(error));
            atomic_fetch_sub(&pending_operations, 1);
        }
    });
    return 0;
}

void runtime_builtin_stop(const char *name) {
    BuiltinService *service = find_service(name);
    if (!service) return;
    atomic_fetch_add(&pending_operations, 1);
    dispatch_async(lifecycle(service), ^{
        @autoreleasepool {
            service->stop();
            atomic_store(&service->active, false);
            atomic_fetch_sub(&pending_operations, 1);
        }
    });
}

static void stop_reverse(size_t count) {
    if (!count) { atomic_fetch_sub(&pending_operations, 1); return; }
    BuiltinService *service = &services[count - 1];
    dispatch_async(lifecycle(service), ^{
        @autoreleasepool {
            service->stop();
            atomic_store(&service->active, false);
            stop_reverse(count - 1);
        }
    });
}

void runtime_builtins_stop(void) {
    if (atomic_exchange(&stopping, true)) return;
    atomic_fetch_add(&pending_operations, 1);
    stop_reverse(sizeof services / sizeof *services);
}

bool runtime_builtins_stopped(void) {
    if (atomic_load(&pending_operations)) return false;
    for (size_t i = 0; i < sizeof services / sizeof *services; ++i)
        if (atomic_load(&services[i].active)) return false;
    return true;
}

void runtime_services_start(void) {
    for (size_t i = 0; i < sizeof services / sizeof *services; ++i)
        if (services[i].boot) runtime_builtin_start(services[i].name);
}

void runtime_services_device(bool connected) {
    if (atomic_load(&stopping) || atomic_exchange(&device_connected, connected) == connected) return;
    if (connected) {
        for (size_t i = 0; i < sizeof services / sizeof *services; ++i)
            if (services[i].device) runtime_builtin_start(services[i].name);
    } else {
        for (size_t i = sizeof services / sizeof *services; i; --i)
            if (services[i - 1].device) runtime_builtin_stop(services[i - 1].name);
    }
}
