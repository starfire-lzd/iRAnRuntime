// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <mach/mach.h>
#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    unsigned char data[8192];
} NativeMessage;

typedef struct PendingLookup PendingLookup;
typedef struct {
    const char *name;
    const char *lookup_alias;
    const char *program;
    const void *provider;
    pid_t pid;
    mach_port_t port;
    bool checked_in;
    bool reset_at_close;
    bool supervised;
    mach_port_t backup;
    PendingLookup *pending;
    mach_port_t notify_watch;
} Service;

typedef int (*BootstrapActivate)(Service *, Service *, size_t, mach_port_t);
enum { BOOTSTRAP_UNKNOWN_SERVICE = 1102 };
void bootstrap_register(Service *service, const char *name, const char *program,
                        const void *provider, bool reset_at_close);
bool bootstrap_extension_attributes(NativeMessage *message, const Service *service, const char *version,
                                    pid_t host, const char *host_bundle, pid_t caller);
bool bootstrap_extension_request(const NativeMessage *message, const Service *service,
                                 pid_t host, pid_t caller);
void bootstrap_dispatch(NativeMessage *message, const mach_msg_audit_trailer_t *audit,
                        Service *services, size_t count, mach_port_t manager, BootstrapActivate activate);
void bootstrap_retry(Service *services, size_t count, mach_port_t manager, BootstrapActivate activate);
void bootstrap_provider_exited(Service *service);
void bootstrap_reset(Service *service);
