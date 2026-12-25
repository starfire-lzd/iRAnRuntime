// SPDX-License-Identifier: GPL-3.0-or-later
#include "bootstrap.h"
#include <limits.h>
#include <mach/notify.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <xpc/xpc.h>
extern xpc_object_t xpc_create_from_plist(const void *, size_t);
enum { RPC_TIMEOUT_MS = 5000 };

static bool trace_services(void) {
    static int trace = -1;
    if (trace < 0)
        trace = getenv("RUNTIME_TRACE_SERVICES") != NULL;
    return trace == 1;
}

static void release(mach_port_t port) {
    if (MACH_PORT_VALID(port))
        mach_port_deallocate(mach_task_self(), port);
}

static mach_port_t new_port(void) {
    mach_port_t port = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS)
        return MACH_PORT_NULL;
    return port;
}

enum {
    BOOTSTRAP_CHECK_IN = 0x400000ce,
    BOOTSTRAP_LOOK_UP = 0x400000cf,
    XPC_SERVICE_ATTRIBUTES = 0x400002c8,
    XPC_SERVICE_INFO = 0x400002ce,
    XPC_EVENT_SNAPSHOT = 0x40000193,
    XPC_EVENT_WATCH = 0x10000196,
    XPC_SERVICE_LOOK_UP = 0x40000324,
    XPC_SERVICE_CHECK_IN = 0x40000325,
    XPC_REPLY = 0x20000000,
    XPC_MAGIC = 0x40585043,
    XPC_VERSION = 5,
    XPC_DICTIONARY = 0xf000,
    XPC_ARRAY = 0xe000,
    XPC_BOOL = 0x2000,
    XPC_UINT64 = 0x4000,
    XPC_INT64 = 0x3000,
    XPC_STRING = 0x9000,
    XPC_UUID = 0xa000,
    XPC_MACH_SEND = 0xd000,
    XPC_MACH_RECEIVE = 0x15000,
    BOOTSTRAP_NAME_IN_USE = 1101,
};

static uint32_t wire_u32(const unsigned char *bytes) {
    uint32_t value;
    memcpy(&value, bytes, sizeof value);
    return value;
}

static bool matches_field(const NativeMessage *message, const char *field, uint32_t kind, const void *expected) {
    size_t offset = sizeof message->header;
    if (message->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) {
        if (message->body.msgh_descriptor_count != 1 || message->port.type != MACH_MSG_PORT_DESCRIPTOR)
            return false;
        offset += sizeof message->body + sizeof message->port;
    }
    if (message->header.msgh_size < offset + 20)
        return false;
    const unsigned char *cursor = (const unsigned char *)message + offset;
    const unsigned char *end = (const unsigned char *)message + message->header.msgh_size;
    if (wire_u32(cursor) != XPC_MAGIC || wire_u32(cursor + 4) != XPC_VERSION ||
        wire_u32(cursor + 8) != XPC_DICTIONARY || wire_u32(cursor + 12) != (size_t)(end - cursor - 16))
        return false;
    uint32_t count = wire_u32(cursor + 16);
    cursor += 20;
    for (uint32_t i = 0; i < count && cursor < end; ++i) {
        const unsigned char *zero = memchr(cursor, 0, end - cursor);
        if (!zero)
            return false;
        const char *key = (const char *)cursor;
        size_t width = ((size_t)(zero - cursor) + 4) & ~(size_t)3;
        if ((size_t)(end - cursor) < width + 4)
            return false;
        cursor += width;
        uint32_t type = wire_u32(cursor);
        cursor += 4;
        switch (type) {
        case XPC_BOOL:
        case XPC_UINT64:
        case XPC_INT64:
            width = type == XPC_BOOL ? 4 : 8;
            if (type == kind && !strcmp(key, field))
                return width <= (size_t)(end - cursor) && !memcmp(cursor, expected, width);
            break;
        case XPC_UUID:
            width = 16;
            break;
        case XPC_MACH_SEND:
        case XPC_MACH_RECEIVE:
            width = 0;
            break;
        case XPC_STRING: {
            if (end - cursor < 4)
                return false;
            size_t length = wire_u32(cursor);
            cursor += 4;
            width = (length + 3) & ~(size_t)3;
            if (kind == XPC_STRING && !strcmp(key, field))
                return width <= (size_t)(end - cursor) && length == strlen(expected) + 1 &&
                       memcmp(cursor, expected, length) == 0;
            break;
        }
        default:
            return false;
        }
        if (width > (size_t)(end - cursor))
            return false;
        cursor += width;
    }
    return false;
}

static bool matches_string(const NativeMessage *message, const char *field, const char *expected) {
    return matches_field(message, field, XPC_STRING, expected);
}

static unsigned char *xpc_field(unsigned char *out, const char *key, uint32_t type) {
    size_t length = strlen(key) + 1;
    memcpy(out, key, length);
    out += (length + 3) & ~(size_t)3;
    memcpy(out, &type, sizeof type);
    return out + sizeof type;
}

static unsigned char *xpc_number(unsigned char *out, const char *key, uint32_t type, uint64_t value) {
    out = xpc_field(out, key, type);
    memcpy(out, &value, sizeof value);
    return out + sizeof value;
}

static kern_return_t send_native_reply(NativeMessage *message, unsigned char *data,
                                        const unsigned char *out, uint32_t count) {
    uint32_t dictionary_size = (uint32_t)(out - data) - 16;
    const uint32_t dictionary[] = {XPC_MAGIC, XPC_VERSION, XPC_DICTIONARY, dictionary_size, count};
    memcpy(data, dictionary, sizeof dictionary);
    message->header.msgh_size = (mach_msg_size_t)(out - (unsigned char *)message);
    kern_return_t result_code = mach_msg(&message->header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                                         message->header.msgh_size, 0, MACH_PORT_NULL,
                                         RPC_TIMEOUT_MS, MACH_PORT_NULL);
    if (result_code != KERN_SUCCESS)
        release(message->header.msgh_remote_port);
    return result_code;
}

static kern_return_t native_reply(mach_port_t destination, int error, mach_port_t port, bool check_in, const mach_msg_audit_trailer_t *audit) {
    NativeMessage message = {0};
    message.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    message.header.msgh_remote_port = destination;
    message.header.msgh_id = XPC_REPLY;
    size_t offset = sizeof message.header;
    if (port) {
        message.header.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        message.body.msgh_descriptor_count = 1;
        message.port.name = port;
        message.port.type = MACH_MSG_PORT_DESCRIPTOR;
        message.port.disposition = check_in ? MACH_MSG_TYPE_MOVE_RECEIVE : MACH_MSG_TYPE_COPY_SEND;
        offset += sizeof message.body + sizeof message.port;
    }
    unsigned char *data = (unsigned char *)&message + offset;
    unsigned char *out = xpc_number(data + 20, "error", XPC_INT64, (uint64_t)error);
    uint32_t count = 1;
    if (port) {
        out = xpc_field(out, "port", check_in ? XPC_MACH_RECEIVE : XPC_MACH_SEND);
        ++count;
    }
    if (port && audit) {
        out = xpc_number(out, "req_pid", XPC_UINT64, audit->msgh_audit.val[5]);
        out = xpc_number(out, "rec_execcnt", XPC_UINT64, audit->msgh_audit.val[7]);
        count += 2;
    }
    return send_native_reply(&message, data, out, count);
}

static unsigned char *put_string(unsigned char *out, const char *key, const char *value) {
    out = xpc_field(out, key, XPC_STRING);
    uint32_t size = (uint32_t)strlen(value) + 1;
    memcpy(out, &size, sizeof size);
    memcpy(out + 4, value, size);
    return out + 4 + ((size + 3) & ~3u);
}

// libxpc asks launchd for its own embedded service configuration before check-in.
static bool send_service_info(mach_port_t destination, const char *executable) {
    const char *slash = strrchr(executable, '/');
    bool extension = slash && slash - executable >= 6 && !strncmp(slash - 6, ".appex", 6);
    if (!extension && (!slash || slash - executable < 4 || strncmp(slash - 4, ".xpc", 4)))
        return false;
    char path[PATH_MAX];
    if (snprintf(path, sizeof path, "%.*s/Info.plist", (int)(slash - executable), executable) >= (int)sizeof path)
        return false;
    FILE *file = fopen(path, "rb");
    if (!file) return false;
    unsigned char bytes[16384];
    size_t length = fread(bytes, 1, sizeof bytes, file);
    fclose(file);
    xpc_object_t plist = xpc_create_from_plist(bytes, length);
    if (!plist) return false;
    const char *identifier = xpc_dictionary_get_string(plist, "CFBundleIdentifier");
    xpc_object_t config = xpc_dictionary_get_value(plist, "XPCService");
    const char *type = config ? xpc_dictionary_get_string(config, "ServiceType") : NULL;
    if (!type && extension && (xpc_dictionary_get_value(plist, "NSExtension") ||
        xpc_dictionary_get_value(plist, "EXAppExtensionAttributes"))) type = "Application";
    bool supported = identifier && type && strlen(identifier) + strlen(type) < 8000;
    if (supported) {
        NativeMessage reply = {0};
        reply.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
        reply.header.msgh_remote_port = destination;
        reply.header.msgh_id = XPC_REPLY;
        unsigned char *data = (unsigned char *)&reply + sizeof reply.header;
        unsigned char *out = put_string(data + 20, "identifier", identifier);
        unsigned char *nested = xpc_field(out, "xpcservice-dict", XPC_DICTIONARY);
        out = put_string(nested + 8, "ServiceType", type);
        bool view = extension && xpc_dictionary_get_value(plist, "NSExtension");
        if (extension) {
            out = put_string(out, "RunLoopType", view ? "_UIApplicationMain" : "NSRunLoop");
        }
        if (view) {
            unsigned char *services = xpc_field(out, "_AdditionalSubServices", XPC_DICTIONARY);
            out = services + 8;
            const char *names[] = {"apple-extension-service", "viewservice"};
            for (size_t i = 0; i < 2; ++i) {
                out = xpc_field(out, names[i], XPC_BOOL);
                memcpy(out, &(uint32_t){1}, 4);
                out += 4;
            }
            uint32_t body[] = {(uint32_t)(out - services - 4), 2};
            memcpy(services, body, sizeof body);
        }
        uint32_t header[] = {(uint32_t)(out - nested - 4), view ? 3 : extension ? 2 : 1};
        memcpy(nested, header, sizeof header);
        send_native_reply(&reply, data, out, 2);
    }
    xpc_release(plist);
    return supported;
}

static kern_return_t send_event_snapshot(mach_port_t destination) {
    NativeMessage message = {0};
    message.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    message.header.msgh_remote_port = destination;
    message.header.msgh_id = XPC_REPLY;
    unsigned char *data = (unsigned char *)&message + sizeof message.header;
    unsigned char *out = xpc_field(data + 20, "events", XPC_ARRAY);
    const uint32_t empty_array[] = {sizeof(uint32_t), 0};
    memcpy(out, empty_array, sizeof empty_array);
    out = xpc_field(out + sizeof empty_array, "initial-load-completed", XPC_BOOL);
    const uint32_t completed = 1;
    memcpy(out, &completed, sizeof completed);
    return send_native_reply(&message, data, out + sizeof completed, 2);
}

typedef struct PendingLookup {
    mach_port_t sender;
    mach_msg_audit_trailer_t audit;
    struct PendingLookup *next;
} PendingLookup;

// libxpc looks up the launch attributes by PID before accepting an
// NSExtensionContext connection. The path refers to the bundle directory.
bool bootstrap_extension_attributes(NativeMessage *message, const Service *service, const char *version,
                                    pid_t host, const char *host_bundle, pid_t caller) {
    if (message->header.msgh_id != XPC_SERVICE_ATTRIBUTES || (caller != host && caller != service->pid) ||
        !matches_field(message, "pid", XPC_INT64, &(int64_t){service->pid})) return false;
    const char *slash = strrchr(service->program, '/');
    char path[PATH_MAX];
    if (!slash || slash - service->program >= (int)sizeof path ||
        strlen(service->program) + strlen(host_bundle) + strlen(service->name) + strlen(version) > 7600)
        return false;
    snprintf(path, sizeof path, "%.*s", (int)(slash - service->program), service->program);
    NativeMessage reply = {0};
    reply.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0);
    reply.header.msgh_remote_port = message->header.msgh_remote_port;
    reply.header.msgh_id = XPC_REPLY;
    unsigned char *data = (unsigned char *)&reply + sizeof reply.header;
    unsigned char *attrs = xpc_field(data + 20, "attrs", XPC_DICTIONARY);
    unsigned char *out = xpc_field(attrs + 8, "extension", XPC_BOOL);
    memcpy(out, &(uint32_t){1}, 4);
    out = put_string(out + 4, "path", path);
    out = put_string(out, "bundle-id", service->name);
    out = put_string(out, "version", version);
    out = put_string(out, "XPCExtensionHostBundleIdentifier", host_bundle);
    out = xpc_number(out, "XPCExtensionHostPID", XPC_INT64, host);
    out = xpc_number(out, "XPCExtensionPID", XPC_INT64, service->pid);
    uint32_t header[] = {(uint32_t)(out - attrs - 4), 7};
    memcpy(attrs, header, sizeof header);
    send_native_reply(&reply, data, out, 1);
    return true;
}

bool bootstrap_extension_request(const NativeMessage *message, const Service *service,
                                 pid_t host, pid_t caller) {
    int id = message->header.msgh_id;
    if (caller <= 0 || (caller != service->pid && caller != host)) return false;
    if (id == XPC_SERVICE_INFO) return caller == service->pid;
    if (id == BOOTSTRAP_CHECK_IN || id == XPC_SERVICE_CHECK_IN) {
        if (caller != service->pid) return false;
    } else if (id != BOOTSTRAP_LOOK_UP && id != XPC_SERVICE_LOOK_UP) return false;
    return matches_string(message, "name", service->name);
}

static Service *find_service(Service *services, size_t count, const NativeMessage *message, bool check_in,
                             const mach_msg_audit_trailer_t *audit) {
    Service *found = NULL;
    for (size_t i = 0; i < count; ++i) {
        Service *service = &services[i];
        if (!matches_string(message, "name", service->name) &&
            (check_in || !service->lookup_alias || !matches_string(message, "name", service->lookup_alias)))
            continue;
        if (audit && service->pid > 0 && audit->msgh_audit.val[5] == (uint32_t)service->pid)
            return service;
        if (!found && (!check_in || !service->program)) found = service;
    }
    return found;
}

static void complete_lookups(Service *service, int error) {
    while (service->pending) {
        PendingLookup *lookup = service->pending;
        service->pending = lookup->next;
        native_reply(lookup->sender, error, error ? MACH_PORT_NULL : service->port,
                     false, &lookup->audit);
        free(lookup);
    }
}

static int prepare_service(Service *service) {
    service->port = new_port();
    if (!service->port)
        return 1;
    if (mach_port_insert_right(mach_task_self(), service->port, service->port,
                               MACH_MSG_TYPE_MAKE_SEND) == KERN_SUCCESS)
        return 0;
    mach_port_mod_refs(mach_task_self(), service->port, MACH_PORT_RIGHT_RECEIVE, -1);
    service->port = MACH_PORT_NULL;
    return 1;
}

static bool provider_port_died(const Service *service) {
    if (!service->pid || !service->port || !service->checked_in)
        return false;
    mach_port_type_t type = 0;
    return mach_port_type(mach_task_self(), service->port, &type) != KERN_SUCCESS ||
           !(type & MACH_PORT_TYPE_SEND);
}

void bootstrap_retry(Service *services, size_t count, mach_port_t manager, BootstrapActivate activate_service) {
    for (size_t i = 0; i < count; ++i) {
        Service *service = &services[i];
        if (!service->pending || provider_port_died(service))
            continue;
        if (!service->port && prepare_service(service)) {
            complete_lookups(service, BOOTSTRAP_UNKNOWN_SERVICE);
            continue;
        }
        int error = activate_service(service, services, count, manager);
        if (error || service->port)
            complete_lookups(service, error);
    }
}

static Service *notify_publisher(Service *services, size_t count,
                                 const NativeMessage *message, const mach_msg_audit_trailer_t *audit) {
    if (!audit || !matches_string(message, "stream", "com.apple.notifyd.matching"))
        return NULL;
    for (size_t i = 0; i < count; ++i) {
        Service *service = &services[i];
        if (service->pid > 0 && audit->msgh_audit.val[5] == (uint32_t)service->pid &&
            !strcmp(service->name, "com.apple.system.notification_center"))
            return service;
    }
    return NULL;
}


void bootstrap_register(Service *service, const char *name, const char *program,
                        const void *provider, bool reset_at_close) {
    *service = (Service){.name = name, .program = program, .provider = provider, .reset_at_close = reset_at_close};
}

// A reconnecting libxpc client sends to its cached service right without another lookup.
static int backup_receive_right(Service *service) {
    if (!service->backup) service->backup = new_port();
    if (!service->backup) return KERN_RESOURCE_SHORTAGE;
    mach_port_t previous = MACH_PORT_NULL;
    kern_return_t error = mach_port_request_notification(mach_task_self(), service->port,
        MACH_NOTIFY_PORT_DESTROYED, 0, service->backup, MACH_MSG_TYPE_MAKE_SEND_ONCE, &previous);
    release(previous);
    return error;
}

static void discard_port(Service *service) {
    if (service->backup) {
        mach_port_mod_refs(mach_task_self(), service->backup, MACH_PORT_RIGHT_RECEIVE, -1);
        service->backup = MACH_PORT_NULL;
    }
    if (service->port && !service->checked_in)
        mach_port_mod_refs(mach_task_self(), service->port, MACH_PORT_RIGHT_RECEIVE, -1);
    release(service->port);
    service->port = MACH_PORT_NULL;
}

void bootstrap_provider_exited(Service *service) {
    release(service->notify_watch);
    service->notify_watch = MACH_PORT_NULL;
    service->pid = 0;
    if (service->backup && service->checked_in) {
        NativeMessage returned = {0};
        if (mach_msg(&returned.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof returned,
                     service->backup, 0, MACH_PORT_NULL) == KERN_SUCCESS) {
            if (returned.header.msgh_id == MACH_NOTIFY_PORT_DESTROYED && returned.port.name == service->port) {
                service->checked_in = false;
                return;
            }
            mach_msg_destroy(&returned.header);
        }
    }
    discard_port(service);
    service->checked_in = false;
}

void bootstrap_reset(Service *service) {
    complete_lookups(service, BOOTSTRAP_UNKNOWN_SERVICE);
    discard_port(service);
    release(service->notify_watch);
    service->notify_watch = MACH_PORT_NULL;
    service->checked_in = false;
    service->pid = 0;
}

void bootstrap_dispatch(NativeMessage *message, const mach_msg_audit_trailer_t *audit,
                        Service *services, size_t count, mach_port_t manager, BootstrapActivate activate_service) {
    mach_port_t sender = message->header.msgh_remote_port;
    int id = message->header.msgh_id;
    if (id == XPC_SERVICE_INFO && audit &&
        matches_field(message, "self", XPC_BOOL, &(uint32_t){1}) &&
        matches_field(message, "type", XPC_UINT64, &(uint64_t){6})) {
        for (size_t i = 0; i < count; ++i) {
            if (services[i].pid != (pid_t)audit->msgh_audit.val[5] || !services[i].program)
                continue;
            if (send_service_info(sender, services[i].program))
                return;
            break;
        }
    }
    if (id == XPC_EVENT_SNAPSHOT || id == XPC_EVENT_WATCH) {
        Service *publisher = notify_publisher(services, count, message, audit);
        message->header.msgh_remote_port = MACH_PORT_NULL;
        message->header.msgh_bits &= ~MACH_MSGH_BITS_REMOTE_MASK;
        mach_msg_destroy(&message->header);
        if (!sender)
            return;
        if (!publisher) {
            native_reply(sender, BOOTSTRAP_UNKNOWN_SERVICE, MACH_PORT_NULL, false, NULL);
        } else if (id == XPC_EVENT_SNAPSHOT) {
            // This namespace has no LaunchEvents registrations. Complete its initial snapshot.
            send_event_snapshot(sender);
        } else {
            // Hold the outstanding change request while the publisher lives. No registrations
            // can change in this namespace, so there is no update to return.
            release(publisher->notify_watch);
            publisher->notify_watch = sender;
        }
        return;
    }
    bool check_in = id == BOOTSTRAP_CHECK_IN || id == XPC_SERVICE_CHECK_IN;
    Service *service = (check_in || id == BOOTSTRAP_LOOK_UP || id == XPC_SERVICE_LOOK_UP)
        ? find_service(services, count, message, check_in, audit) : NULL;
    int error = BOOTSTRAP_UNKNOWN_SERVICE;
    bool owns_service = !check_in || !service || !service->program ||
        (audit && service->pid > 0 && audit->msgh_audit.val[5] == (uint32_t)service->pid);
    if (check_in && service && owns_service && service->reset_at_close && provider_port_died(service)) {
        release(service->port);
        service->port = MACH_PORT_NULL;
        service->checked_in = false;
    }
    if (service && owns_service && (service->port || !prepare_service(service))) {
        error = check_in && service->checked_in ? BOOTSTRAP_NAME_IN_USE : 0;
        if (!error && check_in && service->supervised && !service->reset_at_close)
            error = backup_receive_right(service);
        bool dead = !check_in && provider_port_died(service);
        if (!check_in && !dead)
            error = activate_service(service, services, count, manager);
        if (!error && dead) {
            PendingLookup *lookup = audit ? malloc(sizeof *lookup) : NULL;
            if (!lookup) {
                error = BOOTSTRAP_UNKNOWN_SERVICE;
            } else {
                *lookup = (PendingLookup){.sender = sender, .audit = *audit, .next = service->pending};
                service->pending = lookup;
                sender = MACH_PORT_NULL;
            }
        }
    }
    // Keep the reply right while releasing any optional domain descriptor.
    message->header.msgh_remote_port = MACH_PORT_NULL;
    message->header.msgh_bits &= ~MACH_MSGH_BITS_REMOTE_MASK;
    mach_msg_destroy(&message->header);
    if (service && (trace_services() || check_in) && (check_in || id == BOOTSTRAP_LOOK_UP || id == XPC_SERVICE_LOOK_UP))
        fprintf(stderr, "Bootstrap %s %s pid=%d error=%d checked_in=%d\n",
                check_in ? "check-in" : "lookup", service->name,
                audit ? (int)audit->msgh_audit.val[5] : -1, error, service->checked_in);
    if (sender && native_reply(sender, error, error ? MACH_PORT_NULL : service->port, check_in, check_in ? NULL : audit)
            == KERN_SUCCESS && check_in && !error)
        service->checked_in = true;
}

