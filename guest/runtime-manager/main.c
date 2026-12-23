// SPDX-License-Identifier: GPL-3.0-or-later
#include "running-board.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <limits.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <xpc/xpc.h>
extern xpc_object_t xpc_create_from_plist(const void *, size_t);

extern char **environ;
extern int posix_spawnattr_setspecialport_np(posix_spawnattr_t *, mach_port_t, int);

// Private bootstrap messages shared by the manager and its probe binaries.
extern int posix_spawnattr_set_persona_np(posix_spawnattr_t *, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(posix_spawnattr_t *, uid_t);
extern int posix_spawnattr_set_persona_gid_np(posix_spawnattr_t *, gid_t);

typedef struct {
    uid_t id;
    uid_t uid;
    gid_t gid;
} Persona;

enum { REGISTER = 5100, LOOKUP, PING, STOP, REPLY };
enum { RPC_TIMEOUT_MS = 5000 };
static const char echo_name[] = "dev.iosruntime.echo";

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    int status;
    char name[64];
} Message;

typedef struct {
    Message message;
    mach_msg_max_trailer_t trailer;
} Envelope;

static bool trace_services(void) {
    static int trace = -1;
    if (trace < 0)
        trace = getenv("RUNTIME_CARPLAY_TRACE_SERVICES") != NULL;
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

static kern_return_t send_message(mach_port_t destination, mach_msg_type_name_t disposition,
                                  mach_port_t reply, int id, int status,
                                  const char *name, mach_port_t port, bool make_send) {
    Message message = {0};
    message.header.msgh_bits = MACH_MSGH_BITS(disposition, reply ? MACH_MSG_TYPE_MAKE_SEND_ONCE : 0);
    message.header.msgh_remote_port = destination;
    message.header.msgh_local_port = reply;
    message.header.msgh_size = sizeof message;
    message.header.msgh_id = id;
    message.status = status;
    if (name)
        snprintf(message.name, sizeof message.name, "%s", name);
    if (port) {
        message.header.msgh_bits |= MACH_MSGH_BITS_COMPLEX;
        message.body.msgh_descriptor_count = 1;
        message.port.name = port;
        message.port.disposition = make_send ? MACH_MSG_TYPE_MAKE_SEND : MACH_MSG_TYPE_COPY_SEND;
        message.port.type = MACH_MSG_PORT_DESCRIPTOR;
    }
    kern_return_t result = mach_msg(&message.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                                    sizeof message, 0, MACH_PORT_NULL, RPC_TIMEOUT_MS, MACH_PORT_NULL);
    if (result != KERN_SUCCESS && disposition == MACH_MSG_TYPE_MOVE_SEND_ONCE)
        release(destination);
    return result;
}

static kern_return_t receive(mach_port_t port, Envelope *envelope, unsigned timeout) {
    memset(envelope, 0, sizeof *envelope);
    Message *message = &envelope->message;
    kern_return_t result = mach_msg(&message->header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                                    sizeof *envelope, port, timeout, MACH_PORT_NULL);
    if (result == KERN_SUCCESS && message->header.msgh_size != sizeof *message) {
        mach_msg_destroy(&message->header);
        return MACH_RCV_INVALID_DATA;
    }
    return result;
}

static mach_port_t attached_port(const Message *message) {
    if ((message->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) &&
        message->body.msgh_descriptor_count == 1 && message->port.type == MACH_MSG_PORT_DESCRIPTOR)
        return message->port.name;
    return MACH_PORT_NULL;
}

static kern_return_t reply(mach_port_t destination, int status, mach_port_t port) {
    return send_message(destination, MACH_MSG_TYPE_MOVE_SEND_ONCE, MACH_PORT_NULL,
                        REPLY, status, NULL, port, false);
}

static int call(mach_port_t destination, int id, const char *name,
                mach_port_t registration, mach_port_t *result_port) {
    mach_port_t response = new_port();
    if (!response)
        return ENOMEM;
    kern_return_t result = send_message(destination, MACH_MSG_TYPE_COPY_SEND, response,
                                        id, 0, name, registration, true);
    Envelope envelope;
    if (result == KERN_SUCCESS)
        result = receive(response, &envelope, RPC_TIMEOUT_MS);
    mach_port_mod_refs(mach_task_self(), response, MACH_PORT_RIGHT_RECEIVE, -1);
    if (result != KERN_SUCCESS) {
        fprintf(stderr, "RuntimeManager RPC %d: Mach error %#x\n", id, result);
        return EIO;
    }
    Message *message = &envelope.message;
    mach_port_t port = attached_port(message);
    if (result_port)
        *result_port = port;
    else
        release(port);
    return message->header.msgh_id == REPLY ? message->status : EPROTO;
}

static mach_port_t bootstrap(void) {
    mach_port_t port = MACH_PORT_NULL;
    if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &port) != KERN_SUCCESS)
        return MACH_PORT_NULL;
    return port;
}

static int service(void) {
    mach_port_t manager = bootstrap();
    mach_port_t port = new_port();
    if (!manager || !port || call(manager, REGISTER, echo_name, port, NULL))
        return 1;
    release(manager);
    for (;;) {
        Envelope envelope;
        kern_return_t result = receive(port, &envelope, RPC_TIMEOUT_MS);
        if (result != KERN_SUCCESS)
            return 1;
        Message *message = &envelope.message;
        int id = message->header.msgh_id;
        release(attached_port(message));
        result = reply(message->header.msgh_remote_port, id == PING || id == STOP ? 0 : EINVAL,
                       MACH_PORT_NULL);
        if (result != KERN_SUCCESS || id == STOP)
            return result == KERN_SUCCESS ? 0 : 1;
    }
}

static int client(void) {
    mach_port_t manager = bootstrap();
    mach_port_t port = MACH_PORT_NULL;
    if (!manager || call(manager, LOOKUP, "dev.iosruntime.unknown", 0, NULL) != ENOENT ||
        call(manager, LOOKUP, echo_name, 0, &port) || !port)
        return 1;
    release(manager);
    int error = call(port, PING, NULL, 0, NULL);
    if (!error)
        error = call(port, STOP, NULL, 0, NULL);
    release(port);
    return error ? 1 : 0;
}

static int spawn_managed(pid_t *pid, char **args, char **env, mach_port_t manager,
                         const Persona *persona) {
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (error)
        return error;
    if (manager)
        error = posix_spawnattr_setspecialport_np(&attributes, manager, TASK_BOOTSTRAP_PORT);
    if (!error && persona && persona->id) {
        error = posix_spawnattr_set_persona_np(&attributes, persona->id, 1);
        if (!error)
            error = posix_spawnattr_set_persona_uid_np(&attributes, persona->uid);
        if (!error)
            error = posix_spawnattr_set_persona_gid_np(&attributes, persona->gid);
    }
    if (!error)
        error = posix_spawn(pid, args[0], NULL, &attributes, args, env);
    posix_spawnattr_destroy(&attributes);
    if (error)
        fprintf(stderr, "RuntimeManager spawn %s: %s\n", args[0], strerror(error));
    return error;
}

static int spawn_role(pid_t *pid, char *path, char *role, mach_port_t manager) {
    char *args[] = {path, role, NULL};
    return spawn_managed(pid, args, environ, manager, NULL);
}

static pid_t wait_child(pid_t pid, int *status, int options) {
    pid_t result;
    do {
        result = waitpid(pid, status, options);
    } while (result < 0 && errno == EINTR);
    return result;
}

static bool succeeded(int status) {
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void stop_child(pid_t pid) {
    if (pid > 0) {
        kill(pid, SIGKILL);
        int status;
        wait_child(pid, &status, 0);
    }
}

static int run_probe(char *path, mach_port_t manager) {
    pid_t client_pid = 0, service_pid = 0;
    mach_port_t service_port = MACH_PORT_NULL, pending_lookup = MACH_PORT_NULL;
    if (spawn_role(&client_pid, path, "--probe-client", manager))
        return 1;

    unsigned registrations = 0;
    int failure = 1;
    while (client_pid || service_pid) {
        int status;
        if (client_pid) {
            pid_t exited = wait_child(client_pid, &status, WNOHANG);
            if (exited < 0)
                break;
            if (exited) {
                client_pid = 0;
                if (!succeeded(status))
                    break;
            }
        }
        if (service_pid) {
            pid_t exited = wait_child(service_pid, &status, WNOHANG);
            if (exited < 0)
                break;
            if (exited) {
                service_pid = 0;
                release(service_port);
                service_port = MACH_PORT_NULL;
                if (!succeeded(status))
                    break;
            }
        }
        if (!client_pid && !service_pid) {
            failure = registrations != 1;
            break;
        }

        Envelope envelope;
        kern_return_t result = receive(manager, &envelope, 100);
        if (result == MACH_RCV_TIMED_OUT)
            continue;
        if (result != KERN_SUCCESS)
            break;

        Message *message = &envelope.message;
        mach_port_t sender = message->header.msgh_remote_port;
        mach_port_t port = attached_port(message);
        int error = ENOENT;
        if (!strncmp(message->name, echo_name, sizeof message->name)) {
            switch (message->header.msgh_id) {
            case REGISTER:
                error = EINVAL;
                if (service_pid && !service_port && port) {
                    service_port = port;
                    port = MACH_PORT_NULL;
                    ++registrations;
                    error = 0;
                    if (pending_lookup) {
                        reply(pending_lookup, 0, service_port);
                        pending_lookup = MACH_PORT_NULL;
                    }
                }
                break;
            case LOOKUP:
                error = 0;
                if (!service_port) {
                    if (pending_lookup) {
                        error = EBUSY;
                    } else if (service_pid || !spawn_role(&service_pid, path, "--probe-service", manager)) {
                        pending_lookup = sender;
                        sender = MACH_PORT_NULL;
                    } else {
                        service_pid = 0;
                        error = EIO;
                    }
                }
                break;
            default:
                error = EINVAL;
                break;
            }
        }
        if (sender)
            reply(sender, error, !error && message->header.msgh_id == LOOKUP ? service_port : MACH_PORT_NULL);
        release(port);
    }
    release(pending_lookup);
    release(service_port);
    stop_child(client_pid);
    stop_child(service_pid);
    return failure;
}

static int self_test(void) {
    char path[PATH_MAX];
    uint32_t capacity = sizeof path;
    if (_NSGetExecutablePath(path, &capacity))
        return 1;
    mach_port_t manager = new_port();
    if (!manager)
        return 1;
    int result = mach_port_insert_right(mach_task_self(), manager, manager, MACH_MSG_TYPE_MAKE_SEND)
        != KERN_SUCCESS;
    if (!result)
        result = run_probe(path, manager);
    if (!result)
        result = run_probe(path, manager);
    release(manager);
    mach_port_mod_refs(mach_task_self(), manager, MACH_PORT_RIGHT_RECEIVE, -1);
    printf("RuntimeManager --self-test: %s\n", result ? "FAIL" : "PASS");
    return result;
}


static int native_client(const char *symbol) {
    typedef kern_return_t (*bootstrap_method)(mach_port_t, const char *, mach_port_t *);
    bootstrap_method method = (bootstrap_method)dlsym(RTLD_DEFAULT, symbol);
    if (!method) {
        fprintf(stderr, "RuntimeManager %s: %s\n", symbol, dlerror());
        return 1;
    }
    mach_port_t endpoint = MACH_PORT_NULL;
    mach_port_t manager = bootstrap();
    kern_return_t result = method(manager, echo_name, &endpoint);
    printf("RuntimeManager %s: returned %#x\n", symbol, result);
    release(endpoint);
    release(manager);
    return 0;
}

static int bootstrap_probe(const char *symbol) {
    char path[PATH_MAX];
    uint32_t capacity = sizeof path;
    if (_NSGetExecutablePath(path, &capacity))
        return 1;
    mach_port_t manager = new_port();
    if (!manager)
        return 1;
    int error = mach_port_insert_right(mach_task_self(), manager, manager, MACH_MSG_TYPE_MAKE_SEND)
        != KERN_SUCCESS;
    pid_t pid = 0;
    if (!error)
        error = spawn_role(&pid, path, (char *)symbol, manager);
    if (!error) {
        union {
            mach_msg_header_t header;
            unsigned char bytes[16384];
        } envelope = {0};
        mach_msg_header_t *message = &envelope.header;
        kern_return_t result = mach_msg(message, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0,
                                        sizeof envelope, manager, RPC_TIMEOUT_MS, MACH_PORT_NULL);
        if (result == KERN_SUCCESS) {
            printf("RuntimeManager native %s: id=%d size=%u bits=%#x reply=%u\n",
                   symbol, message->msgh_id, message->msgh_size, message->msgh_bits,
                   MACH_MSGH_BITS_REMOTE(message->msgh_bits));
            unsigned offset = sizeof *message;
            if (message->msgh_bits & MACH_MSGH_BITS_COMPLEX) {
                mach_msg_body_t body;
                memcpy(&body, envelope.bytes + offset, sizeof body);
                printf("RuntimeManager native %s: descriptors=%u\n", symbol,
                       body.msgh_descriptor_count);
            }
            unsigned limit = message->msgh_size < offset + 160 ? message->msgh_size : offset + 160;
            printf("RuntimeManager native %s: body=", symbol);
            for (; offset < limit; ++offset)
                printf("%02x", envelope.bytes[offset]);
            putchar('\n');
            mach_msg_destroy(message);
        } else {
            fprintf(stderr, "RuntimeManager native %s: receive %#x\n", symbol, result);
            error = 1;
        }
        stop_child(pid);
    }
    release(manager);
    mach_port_mod_refs(mach_task_self(), manager, MACH_PORT_RIGHT_RECEIVE, -1);
    return error != 0;
}

enum {
    BOOTSTRAP_CHECK_IN = 0x400000ce,
    BOOTSTRAP_LOOK_UP = 0x400000cf,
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
    BOOTSTRAP_UNKNOWN_SERVICE = 1102,
};

typedef struct {
    mach_msg_header_t header;
    mach_msg_body_t body;
    mach_msg_port_descriptor_t port;
    unsigned char data[8192];
} NativeMessage;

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
    if (!slash || slash - executable < 4 || strncmp(slash - 4, ".xpc", 4))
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
        uint32_t header[] = {(uint32_t)(out - nested - 4), 1};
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

typedef struct {
    char *name;
    char *executable;
    bool no_arguments;
    bool autostart;
    char **arguments;
    size_t argument_count;
    Persona persona;
    pid_t pid;
    mach_port_t port;
    bool checked_in;
    bool reset_at_close;
    PendingLookup *pending;
    mach_port_t notify_watch;
    char *env[16];
    size_t env_count;
} Service;

static char **application_environment(const char *home, char *home_env, char *fixed_env, char *tmp_env,
                                      char **extra, size_t extra_count);

static Service *find_service(Service *services, size_t count, const NativeMessage *message) {
    for (size_t i = 0; i < count; ++i)
        if (matches_string(message, "name", services[i].name))
            return &services[i];
    return NULL;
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

static void reap_services(Service *services, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        pid_t pid = services[i].pid;
        int status;
        if (!pid || wait_child(pid, &status, WNOHANG) != pid)
            continue;
        rb_exited(pid, status);
        for (size_t j = i; j < count; ++j) {
            Service *service = &services[j];
            if (service->pid != pid)
                continue;
            service->pid = 0;
            release(service->notify_watch);
            service->notify_watch = MACH_PORT_NULL;
            if (service->port && !service->checked_in)
                mach_port_mod_refs(mach_task_self(), service->port, MACH_PORT_RIGHT_RECEIVE, -1);
            release(service->port);
            service->port = MACH_PORT_NULL;
            service->checked_in = false;
        }
    }
}

static bool same_provider(const Service *a, const Service *b) {
    if (!a->no_arguments || !b->no_arguments || strcmp(a->executable, b->executable) ||
        a->persona.id != b->persona.id || a->persona.uid != b->persona.uid ||
        a->persona.gid != b->persona.gid || a->argument_count != b->argument_count)
        return false;
    for (size_t i = 1; i < a->argument_count; ++i)
        if (strcmp(a->arguments[i], b->arguments[i]))
            return false;
    if (a->env_count != b->env_count)
        return false;
    for (size_t i = 0; i < a->env_count; ++i)
        if (strcmp(a->env[i], b->env[i]))
            return false;
    return true;
}

static int activate_service(Service *service, Service *services, size_t count, mach_port_t manager) {
    if (!service->executable || service->pid)
        return 0;
    char *args[] = {service->executable, service->no_arguments ? NULL : service->name, NULL};
    char **arguments = service->arguments ? service->arguments : args;
    char **env = environ;
    char **extra_env = NULL;
    if (service->env_count) {
        char home_env[PATH_MAX], fixed_env[PATH_MAX], tmp_env[PATH_MAX];
        extra_env = application_environment(NULL, home_env, fixed_env, tmp_env, service->env, service->env_count);
        if (!extra_env)
            return ENOMEM;
        env = extra_env;
    }
    int spawn_error = spawn_managed(&service->pid, arguments, env, manager, &service->persona);
    free(extra_env);
    if (spawn_error) return BOOTSTRAP_UNKNOWN_SERVICE;
    if (!strcmp(service->name, RB_SCENE_SERVICE) ||
        !strcmp(service->name, "com.apple.frontboard.systemappservices"))
        rb_started(RB_HOST, service->pid);
    if (!strcmp(service->name, "com.apple.runningboard"))
        rb_set_provider(service->pid);
    for (size_t i = 0; i < count; ++i)
        if (same_provider(service, &services[i]))
            services[i].pid = service->pid;
    return 0;
}

static bool provider_port_died(const Service *service) {
    if (!service->pid || !service->port || !service->checked_in)
        return false;
    mach_port_type_t type = 0;
    return mach_port_type(mach_task_self(), service->port, &type) != KERN_SUCCESS ||
           !(type & MACH_PORT_TYPE_SEND);
}

static void retry_lookups(Service *services, size_t count, mach_port_t manager) {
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

typedef struct {
    const char *bundle;
    const char *app;
    const char *home;
    char *env[32];
    size_t env_count;
} AlternateApp;

static AlternateApp g_alt;
static pid_t g_alt_pid;
static mach_port_t g_manager_port;
static const Persona *g_alt_persona;

static int launch_alternate_app(void) {
    if (!g_alt.app || !g_manager_port || g_alt_pid)
        return EINVAL;
    char home_env[PATH_MAX], fixed_env[PATH_MAX], tmp_env[PATH_MAX];
    char **env = application_environment(g_alt.home, home_env, fixed_env, tmp_env,
                                         g_alt.env, g_alt.env_count);
    if (!env)
        return ENOMEM;
    char *args[] = {(char *)g_alt.app, NULL};
    pid_t pid = 0;
    int error = spawn_managed(&pid, args, env, g_manager_port, g_alt_persona);
    free(env);
    if (error)
        return error;
    g_alt_pid = pid;
    rb_started(RB_APP, pid);
    fprintf(stderr, "RuntimeManager alternate app pid=%d bundle=%s\n", pid, g_alt.bundle ?: "(unknown)");
    return 0;
}

static void handle_native(NativeMessage *message, mach_msg_size_t capacity,
                          Service *services, size_t count, mach_port_t manager) {
    mach_port_t sender = message->header.msgh_remote_port;
    size_t offset = ((size_t)message->header.msgh_size + 3) & ~(size_t)3;
    const mach_msg_audit_trailer_t *audit = NULL;
    if (offset <= capacity - sizeof(mach_msg_audit_trailer_t)) {
        const void *bytes = (const unsigned char *)message + offset;
        const mach_msg_audit_trailer_t *trailer = bytes;
        if (trailer->msgh_trailer_size >= sizeof *trailer)
            audit = trailer;
    }
    int id = message->header.msgh_id;
    if (id == RB_LAUNCH_APP) {
        size_t max = message->header.msgh_size > sizeof(mach_msg_header_t)
            ? message->header.msgh_size - sizeof(mach_msg_header_t) : 0;
        if (max && max < RB_LAUNCH_PAYLOAD_MAX) {
            char bundle[RB_LAUNCH_PAYLOAD_MAX];
            memcpy(bundle, (const unsigned char *)message + sizeof(mach_msg_header_t), max);
            bundle[max] = 0;
            if (!g_alt.bundle || !strcmp(bundle, g_alt.bundle))
                launch_alternate_app();
        }
        message->header.msgh_remote_port = MACH_PORT_NULL;
        message->header.msgh_bits &= ~MACH_MSGH_BITS_REMOTE_MASK;
        mach_msg_destroy(&message->header);
        return;
    }
    if ((id >= RB_QUERY && id <= RB_RELEASE) || id == RB_QUERY_ALT) {
        rb_handle(&message->header, audit ? (pid_t)audit->msgh_audit.val[5] : 0);
        return;
    }
    if (id == XPC_SERVICE_INFO && audit &&
        matches_field(message, "self", XPC_BOOL, &(uint32_t){1}) &&
        matches_field(message, "type", XPC_UINT64, &(uint64_t){6})) {
        for (size_t i = 0; i < count; ++i) {
            if (services[i].pid != (pid_t)audit->msgh_audit.val[5] || !services[i].executable)
                continue;
            if (send_service_info(sender, services[i].executable))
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
        ? find_service(services, count, message) : NULL;
    int error = BOOTSTRAP_UNKNOWN_SERVICE;
    bool owns_service = !check_in || !service || !service->executable ||
        (audit && service->pid > 0 && audit->msgh_audit.val[5] == (uint32_t)service->pid);
    if (check_in && service && owns_service && service->reset_at_close && provider_port_died(service)) {
        release(service->port);
        service->port = MACH_PORT_NULL;
        service->checked_in = false;
    }
    if (service && owns_service && (service->port || !prepare_service(service))) {
        error = check_in && service->checked_in ? BOOTSTRAP_NAME_IN_USE : 0;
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
    if (trace_services() && service && (check_in || id == BOOTSTRAP_LOOK_UP || id == XPC_SERVICE_LOOK_UP))
        fprintf(stderr, "RuntimeManager %s %s pid=%d error=%d checked_in=%d\n",
                check_in ? "check-in" : "lookup", service->name,
                audit ? (int)audit->msgh_audit.val[5] : -1, error, service->checked_in);
    if (sender && native_reply(sender, error, error ? MACH_PORT_NULL : service->port, check_in, check_in ? NULL : audit)
            == KERN_SUCCESS && check_in && !error)
        service->checked_in = true;
}

static char **application_environment(const char *home, char *home_env, char *fixed_env, char *tmp_env,
                                      char **extra, size_t extra_count) {
    if (home && (snprintf(home_env, PATH_MAX, "HOME=%s", home) >= PATH_MAX ||
        snprintf(fixed_env, PATH_MAX, "CFFIXED_USER_HOME=%s", home) >= PATH_MAX ||
        snprintf(tmp_env, PATH_MAX, "TMPDIR=%s/tmp/", home) >= PATH_MAX))
        return NULL;
    size_t count = 0;
    while (environ[count])
        ++count;
    char **env = calloc(count + extra_count + 4, sizeof *env);
    if (!env)
        return NULL;
    size_t used = 0;
    for (size_t i = 0; i < count; ++i) {
        bool replaced = home && (!strncmp(environ[i], "HOME=", 5) ||
            !strncmp(environ[i], "CFFIXED_USER_HOME=", 18) || !strncmp(environ[i], "TMPDIR=", 7));
        for (size_t j = 0; j < extra_count && !replaced; ++j)
            replaced = !strncmp(environ[i], extra[j], (size_t)(strchr(extra[j], '=') - extra[j]) + 1);
        if (!replaced) env[used++] = environ[i];
    }
    if (home) {
        env[used++] = home_env;
        env[used++] = fixed_env;
        env[used++] = tmp_env;
    }
    for (size_t i = 0; i < extra_count; ++i) {
        bool replaced = false;
        size_t length = (size_t)(strchr(extra[i], '=') - extra[i]) + 1;
        for (size_t j = i + 1; j < extra_count; ++j)
            if (!strncmp(extra[i], extra[j], length)) replaced = true;
        if (!replaced) env[used++] = extra[i];
    }
    return env;
}

static int launch_app(char **args, Service *services, size_t count, const char *home,
                      const Persona *persona, char **extra_env, size_t extra_count) {
    mach_port_t manager = MACH_PORT_NULL;
    if (count) {
        manager = new_port();
        if (!manager || mach_port_insert_right(mach_task_self(), manager, manager, MACH_MSG_TYPE_MAKE_SEND))
            return 1;
    }
    char home_env[PATH_MAX], fixed_env[PATH_MAX], tmp_env[PATH_MAX];
    char **env = home || extra_count ?
        application_environment(home, home_env, fixed_env, tmp_env, extra_env, extra_count) : environ;
    if (!env) {
        fputs("RuntimeManager could not set container environment\n", stderr);
        return 1;
    }
    pid_t installer = 0;
    if (manager && g_alt.app && access("/usr/local/bin/runtime-installer", X_OK) == 0) {
        char *install_args[] = {"/usr/local/bin/runtime-installer", NULL};
        int rc = spawn_managed(&installer, install_args, environ, manager, persona);
        if (rc) fprintf(stderr, "RuntimeManager installer: %s\n", strerror(rc));
    }
    pid_t pid = 0;
    int error = manager || persona ? spawn_managed(&pid, args, env, manager, persona)
                        : posix_spawn(&pid, args[0], NULL, NULL, args, env);
    if (home || extra_count)
        free(env);
    if (error) {
        fprintf(stderr, "RuntimeManager spawn %s: %s\n", args[0], strerror(error));
        return 126;
    }

    for (size_t i = 0; i < count; ++i) {
        if (services[i].autostart && services[i].executable && !services[i].pid)
            activate_service(&services[i], services, count, manager);
    }
    rb_started(RB_APP, pid);
    g_manager_port = manager;
    g_alt_persona = persona;
    g_alt_pid = 0;
    NativeMessage small_message;
    NativeMessage *message = &small_message;
    mach_msg_size_t capacity = sizeof small_message;
    int status;
    for (;;) {
        pid_t exited = wait_child(pid, &status, manager ? WNOHANG : 0);
        if (exited == pid)
            break;
        if (exited < 0) {
            perror("RuntimeManager waitpid");
            status = 1 << 8;
            break;
        }
        if (installer) {
            int install_status;
            if (wait_child(installer, &install_status, WNOHANG) == installer)
                installer = 0;
        }
        if (g_alt_pid) {
            int alt_status = 0;
            pid_t alt = wait_child(g_alt_pid, &alt_status, WNOHANG);
            if (alt == g_alt_pid) {
                rb_exited(g_alt_pid, alt_status);
                g_alt_pid = 0;
            }
        }
        reap_services(services, count);
        retry_lookups(services, count, manager);
        kern_return_t result = mach_msg(&message->header,
                                        MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_LARGE |
                                            MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                                        0, capacity, manager, 100, MACH_PORT_NULL);
        if (result == MACH_RCV_TIMED_OUT)
            continue;
        if (result == MACH_RCV_TOO_LARGE) {
            // XNU reports the message size alone. iDroid includes the trailer.
            size_t needed = (size_t)message->header.msgh_size + sizeof(mach_msg_max_trailer_t);
            NativeMessage *larger = needed > capacity && needed <= UINT32_MAX ?
                realloc(message == &small_message ? NULL : message, needed) : NULL;
            if (larger) {
                message = larger;
                capacity = (mach_msg_size_t)needed;
                continue;
            }
            fputs("RuntimeManager could not resize bootstrap receive buffer\n", stderr);
        }
        if (result != KERN_SUCCESS) {
            stop_child(pid);
            status = 1 << 8;
            break;
        }
        handle_native(message, capacity, services, count, manager);
    }
    if (installer) stop_child(installer);
    if (g_alt_pid) {
        stop_child(g_alt_pid);
        rb_exited(g_alt_pid, 15 << 8);
        g_alt_pid = 0;
    }
    g_manager_port = MACH_PORT_NULL;
    rb_exited(pid, status);
    if (message != &small_message)
        free(message);
    for (size_t i = 0; i < count; ++i) {
        complete_lookups(&services[i], BOOTSTRAP_UNKNOWN_SERVICE);
        release(services[i].notify_watch);
    }
    for (size_t i = 0; i < count; ++i) {
        pid_t provider = services[i].pid;
        if (!provider)
            continue;
        stop_child(provider);
        for (size_t j = i + 1; j < count; ++j)
            if (services[j].pid == provider)
                services[j].pid = 0;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static int initialize_user(void) {
    char *args[] = {"/usr/libexec/usermanagerd", "--init", NULL};
    pid_t pid;
    int error = posix_spawn(&pid, args[0], NULL, NULL, args, environ);
    if (error) {
        fprintf(stderr, "RuntimeManager spawn %s --init: %s\n", args[0], strerror(error));
        return 126;
    }
    int status;
    if (wait_child(pid, &status, 0) != pid) {
        perror("RuntimeManager wait for user initialization");
        return 1;
    }
    if (succeeded(status))
        return 0;
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    fprintf(stderr, "RuntimeManager user initialization exited %d\n", code);
    return code;
}

static bool uid_argument(const char *text, uid_t *id) {
    char *end;
    unsigned long value = strtoul(text, &end, 10);
    if (end == text || *end || value > UINT32_MAX)
        return false;
    *id = (uid_t)value;
    return true;
}

static int initialize_standard_descriptors(void) {
    // Managed processes inherit stdio; application files must not reuse these slots.
    for (int fd = 0; fd < 3; ++fd) {
        if (fcntl(fd, F_GETFD) >= 0)
            continue;
        int opened = open("/dev/null", fd == STDIN_FILENO ? O_RDONLY : O_WRONLY);
        if (opened < 0)
            return 1;
        if (opened != fd) {
            int result = dup2(opened, fd);
            close(opened);
            if (result < 0)
                return 1;
        }
    }
    return 0;
}

int main(int argc, char **argv) {
    if (initialize_standard_descriptors())
        return 1;
    if (argc == 2 && !strcmp(argv[1], "--probe-client"))
        return client();
    if (argc == 2 && !strcmp(argv[1], "--probe-service"))
        return service();
    if (argc == 2 && !strcmp(argv[1], "--self-test"))
        return self_test();
    if (argc == 2 && (!strcmp(argv[1], "bootstrap_look_up") || !strcmp(argv[1], "bootstrap_check_in")))
        return native_client(argv[1]);
    if (argc == 2 && !strcmp(argv[1], "--bootstrap-probe")) {
        int lookup = bootstrap_probe("bootstrap_look_up");
        int check_in = bootstrap_probe("bootstrap_check_in");
        return lookup || check_in;
    }
    const char *home = NULL;
    char *app_env[argc];
    size_t app_env_count = 0;
    bool init_user = false;
    const Persona mobile = {.id = 1000, .uid = 501, .gid = 501};
    const Persona *app_persona = NULL;
    Service services[argc];
    size_t count = 0;
    int arg = 1;
    while (arg + 1 < argc) {
        if (!strcmp(argv[arg], "--init-user")) {
            init_user = true;
            ++arg;
            continue;
        }
        if (!strcmp(argv[arg], "--reset-at-close") && count && services[count - 1].executable) {
            services[count - 1].reset_at_close = true;
            ++arg;
            continue;
        }
        if (!strcmp(argv[arg], "--home") && argv[arg + 1][0] == '/') {
            home = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--alt-bundle") && argv[arg + 1][0]) {
            g_alt.bundle = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--alt-app") && argv[arg + 1][0] == '/') {
            g_alt.app = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--alt-home") && argv[arg + 1][0] == '/') {
            g_alt.home = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--alt-env") && strchr(argv[arg + 1], '=') &&
                   g_alt.env_count < sizeof g_alt.env / sizeof *g_alt.env) {
            g_alt.env[g_alt.env_count++] = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--app-env") && strchr(argv[arg + 1], '=') && argv[arg + 1][0] != '=') {
            app_env[app_env_count++] = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--autostart-provider") && argv[arg + 1][0] &&
                   arg + 2 < argc && argv[arg + 2][0] == '/') {
            services[count++] = (Service){.name = argv[arg + 1], .executable = argv[arg + 2],
                                           .no_arguments = true, .autostart = true};
            ++arg;
        } else if (!strcmp(argv[arg], "--service") && argv[arg + 1][0]) {
            services[count++] = (Service){.name = argv[arg + 1]};
        } else if (!strcmp(argv[arg], "--app-persona") && !strcmp(argv[arg + 1], "mobile")) {
            app_persona = &mobile;
        } else if (!strcmp(argv[arg], "--provider-persona") && count &&
                   services[count - 1].executable && arg + 3 < argc) {
            Persona *persona = &services[count - 1].persona;
            if (!uid_argument(argv[arg + 1], &persona->id) || !persona->id ||
                !uid_argument(argv[arg + 2], &persona->uid) ||
                !uid_argument(argv[arg + 3], &persona->gid))
                return 2;
            arg += 2;
        } else if (!strcmp(argv[arg], "--provider-env") && count &&
                   services[count - 1].executable && strchr(argv[arg + 1], '=') &&
                   services[count - 1].env_count < sizeof services[count - 1].env / sizeof *services[count - 1].env) {
            services[count - 1].env[services[count - 1].env_count++] = argv[arg + 1];
        } else if (!strcmp(argv[arg], "--provider-arg") && count && services[count - 1].no_arguments) {
            Service *service = &services[count - 1];
            if (!service->arguments) {
                service->arguments = calloc((size_t)argc + 1, sizeof *service->arguments);
                if (!service->arguments)
                    return 1;
                service->arguments[service->argument_count++] = service->executable;
            }
            service->arguments[service->argument_count++] = argv[arg + 1];
        } else if ((!strcmp(argv[arg], "--provider") || !strcmp(argv[arg], "--provider-no-args")) &&
                   argv[arg + 1][0] &&
                   arg + 2 < argc && argv[arg + 2][0] == '/') {
            services[count++] = (Service){.name = argv[arg + 1], .executable = argv[arg + 2],
                                           .no_arguments = !strcmp(argv[arg], "--provider-no-args")};
            ++arg;
        } else {
            break;
        }
        arg += 2;
    }
    if (arg + 1 < argc && !strcmp(argv[arg], "--app") && argv[arg + 1][0] == '/') {
        int status = init_user ? initialize_user() : 0;
        return status ? status : launch_app(argv + arg + 1, services, count, home, app_persona, app_env, app_env_count);
    }
    fprintf(stderr, "usage: %s --self-test | --bootstrap-probe | [--init-user] [--home /container] "
                    "[--service name] [--autostart-provider name /absolute/executable] [--provider name /absolute/executable] "
                    "[--provider-no-args name /absolute/executable] [--provider-arg arg] [--provider-env NAME=VALUE] "
                    "[--provider-persona id uid gid] [--reset-at-close] [--app-persona mobile] [--app-env NAME=VALUE] --app /absolute/executable [args...]\n", argv[0]);
    return 2;
}
