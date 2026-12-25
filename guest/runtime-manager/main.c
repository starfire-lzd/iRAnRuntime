// SPDX-License-Identifier: GPL-3.0-or-later
#include "running-board.h"
#include "resource-policy.h"
#include "catalog.h"
#include "firmware.h"
#include "../xpc/bootstrap.h"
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
#include <time.h>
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

static int spawn_program(pid_t *pid, const char *path, char **args, char **env, mach_port_t manager,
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
        error = posix_spawn(pid, path, NULL, &attributes, args, env);
    posix_spawnattr_destroy(&attributes);
    if (error)
        fprintf(stderr, "RuntimeManager spawn %s: %s\n", args[0], strerror(error));
    return error;
}

static int spawn_managed(pid_t *pid, char **args, char **env, mach_port_t manager, const Persona *persona) {
    return spawn_program(pid, args[0], args, env, manager, persona);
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

static int stop_child(pid_t pid) {
    if (pid <= 0) return 0;
    kill(pid, SIGKILL);
    int status;
    return wait_child(pid, &status, 0) == pid ? status : 1 << 8;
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

static const FirmwareJob *service_job(const Service *service) {
    return service->provider;
}

static Service *registry;
static size_t registry_count;
static bool stopping;
static bool connected;

static char **application_environment(const char *home, char *home_env, char *fixed_env, char *tmp_env,
                                      char **extra, size_t extra_count);
static char **application_runtime_environment(const char *executable, const char *home,
        char *home_env, char *fixed_env, char *tmp_env, char **extra, size_t extra_count, char **owned);


static void reap_services(Service *services, size_t count) {
    for (size_t i = 0; i < count; ++i) {
        pid_t pid = services[i].pid;
        int status;
        if (!pid || pid == getpid() || wait_child(pid, &status, WNOHANG) != pid)
            continue;
        rb_exited(pid, status);
        for (size_t j = 0; j < count; ++j) {
            Service *service = &services[j];
            if (service->pid != pid)
                continue;
            if (!stopping && service_job(service)->supervised) bootstrap_provider_exited(service);
            else bootstrap_reset(service);
        }
    }
}

static int activate_service(Service *service, Service *services, size_t count, mach_port_t manager) {
    if (!service->provider && service->pid) return 0;
    const FirmwareJob *job = service_job(service);
    if (job->requires_device && !connected) return BOOTSTRAP_UNKNOWN_SERVICE;
    if (service->pid) return 0;
    if (stopping) return BOOTSTRAP_UNKNOWN_SERVICE;
    if (!job->program) return 0;
    for (size_t d = 0; d < job->dependency_count; ++d) {
        size_t i = 0;
        while (i < count && strcmp(service_job(&services[i])->label, job->dependencies[d])) ++i;
        if (i == count) return BOOTSTRAP_UNKNOWN_SERVICE;
        int error = activate_service(&services[i], services, count, manager);
        if (error) return error;
    }
    char **extra = NULL;
    if (job->environment_count) {
        extra = application_environment(NULL, NULL, NULL, NULL, job->environment, job->environment_count);
        if (!extra) return ENOMEM;
    }
    Persona persona = {job->persona.id, job->persona.uid, job->persona.gid};
    int error = spawn_program(&service->pid, job->program, job->arguments, extra ?: environ, manager, &persona);
    free(extra);
    if (error) return BOOTSTRAP_UNKNOWN_SERVICE;
    int role = RB_DAEMON;
    fprintf(stderr, "RuntimeManager started %s pid=%d\n", job->label, service->pid);
    for (size_t i = 0; i < count; ++i) {
        if (service_job(&services[i]) != job) continue;
        services[i].pid = service->pid;
        if (!strcmp(services[i].name, RB_SCENE_SERVICE)) role = RB_HOST;
        if (!strcmp(services[i].name, "com.apple.runningboard")) rb_set_provider(service->pid);
    }
    rb_started(role, service->pid);
    return 0;
}

static Application *applications;
static size_t application_count;
static Application desktop = {
    .bundle = "com.apple.CarPlayApp", .app = "/Applications/CarPlay.app/CarPlay", .home = "/private/var/mobile"
};
static mach_port_t g_manager_port;
static const Persona *app_persona;
static struct {
    pid_t pid;
    mach_port_t reply;
    RBRecord record;
    Application *entries;
    size_t count;
    time_t deadline;
} catalog_sync;

static void catalog_reply(mach_port_t port, const RBRecord *record, int error) {
    if (!port) return;
    RBMessage response = {.header = {
        .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
        .msgh_remote_port = port, .msgh_size = sizeof response, .msgh_id = RB_RESPONSE},
        .record = *record, .error = error};
    if (mach_msg(&response.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof response,
            0, MACH_PORT_NULL, 0, MACH_PORT_NULL) != KERN_SUCCESS)
        mach_port_deallocate(mach_task_self(), port);
}

static int start_catalog_sync(const RBRecord *record, mach_port_t reply) {
    if (stopping) return ESHUTDOWN;
    if (catalog_sync.pid) return EBUSY;
    Application *next = NULL;
    size_t count = 0;
    int error = catalog_load("/private/var/tmp/runtime-users.json", &next, &count);
    if (!error) error = catalog_preserve_running(next, count, applications, application_count, record->bundle);
    pid_t pid = 0;
    if (!error) {
        char *args[] = {"/usr/local/bin/runtime-installer", (char *)record->bundle, NULL};
        error = spawn_managed(&pid, args, environ, g_manager_port, app_persona);
    }
    if (error) { catalog_free(next, count); return error; }
    catalog_sync.pid = pid;
    catalog_sync.reply = reply;
    catalog_sync.record = *record;
    catalog_sync.entries = next;
    catalog_sync.count = count;
    catalog_sync.deadline = time(NULL) + 10;
    return 0;
}

static void finish_catalog_sync(int error) {
    if (!error) {
        // Processes may exit during native registration. Refresh only their PIDs;
        // RuntimeBoard retains ownership of generations, visibility and assertions.
        for (size_t i = 0; i < catalog_sync.count; ++i) {
            catalog_sync.entries[i].pid = 0;
            for (size_t j = 0; j < application_count; ++j)
                if (!strcmp(catalog_sync.entries[i].bundle, applications[j].bundle))
                    catalog_sync.entries[i].pid = applications[j].pid;
        }
        catalog_free(applications, application_count);
        applications = catalog_sync.entries;
        application_count = catalog_sync.count;
        catalog_sync.entries = NULL;
        catalog_sync.count = 0;
    }
    fprintf(stderr, "RuntimeManager catalog sync bundle=%s result=%d applications=%zu\n",
        catalog_sync.record.bundle, error, application_count);
    catalog_reply(catalog_sync.reply, &catalog_sync.record, error);
    catalog_free(catalog_sync.entries, catalog_sync.count);
    memset(&catalog_sync, 0, sizeof catalog_sync);
}

static bool catalog_blocks_launch(const char *bundle) {
    if (!catalog_sync.pid) return false;
    if (catalog_sync.record.bundle[0] && !strcmp(catalog_sync.record.bundle, bundle)) return true;
    Application *old = NULL, *next = NULL;
    for (size_t i = 0; i < application_count; ++i)
        if (!strcmp(applications[i].bundle, bundle)) old = &applications[i];
    for (size_t i = 0; i < catalog_sync.count; ++i)
        if (!strcmp(catalog_sync.entries[i].bundle, bundle)) next = &catalog_sync.entries[i];
    return !old || !next || strcmp(old->app, next->app) || strcmp(old->home, next->home) ||
        strcmp(old->version ?: "", next->version ?: "");
}


static Application *find_application(const char *bundle) {
    if (!bundle || !*bundle) return NULL;
    if (!strcmp(desktop.bundle, bundle)) return &desktop;
    for (size_t i = 0; i < application_count; ++i)
        if (!strcmp(applications[i].bundle, bundle)) return &applications[i];
    return NULL;
}

extern int __proc_info(int, int, int, uint64_t, void *, int);

int runtime_resource_get(int32_t pid, struct runtime_resource_policy *policy) {
    return __proc_info(RUNTIME_RESOURCE_CALL, pid, RUNTIME_RESOURCE_GET, 0, policy, sizeof *policy);
}

int runtime_resource_set(int32_t pid, const struct runtime_resource_policy *policy) {
    return __proc_info(RUNTIME_RESOURCE_CALL, pid, RUNTIME_RESOURCE_SET, 0, (void *)policy, sizeof *policy);
}

int runtime_prefetch(pid_t pid) {
    for (size_t i = 0; i < application_count; ++i) {
        Application *app = &applications[i];
        if (app->pid != pid || !app->app) continue;
        int fd = open(app->app, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return errno;
        struct radvisory range = {.ra_offset = 0, .ra_count = 1024 * 1024};
        int error = fcntl(fd, F_RDADVISE, &range) < 0 ? errno : 0;
        close(fd);
        return error;
    }
    return ESRCH;
}

int runtime_background_mode(pid_t pid, const char *mode) {
    if (pid <= 0) return ESRCH;
    Application *item = desktop.pid == pid ? &desktop : NULL;
    for (size_t i = 0; !item && i < application_count; ++i)
        if (applications[i].pid == pid) item = &applications[i];
    if (!item || !item->app) return ESRCH;
    const char *slash = strrchr(item->app, '/');
    char path[PATH_MAX];
    if (!slash || snprintf(path, sizeof path, "%.*s/Info.plist", (int)(slash - item->app), item->app) >= (int)sizeof path)
        return EPERM;
    FILE *file = fopen(path, "rb");
    if (!file) return EPERM;
    long size = fseek(file, 0, SEEK_END) ? -1 : ftell(file);
    unsigned char *bytes = size > 0 ? malloc((size_t)size) : NULL;
    xpc_object_t plist = NULL;
    if (bytes && !fseek(file, 0, SEEK_SET) && fread(bytes, 1, (size_t)size, file) == (size_t)size)
        plist = xpc_create_from_plist(bytes, (size_t)size);
    free(bytes);
    fclose(file);
    bool allowed = false;
    if (plist && xpc_get_type(plist) == XPC_TYPE_DICTIONARY) {
        xpc_object_t modes = xpc_dictionary_get_value(plist, "UIBackgroundModes");
        if (modes && xpc_get_type(modes) == XPC_TYPE_ARRAY)
            for (size_t i = 0; i < xpc_array_get_count(modes); ++i) {
                const char *entry = xpc_array_get_string(modes, i);
                if (entry && !strcmp(entry, mode)) { allowed = true; break; }
            }
    }
    if (plist) xpc_release(plist);
    return allowed ? 0 : EPERM;
}

int runtime_background_location(pid_t pid) { return runtime_background_mode(pid, "location"); }
int runtime_background_audio(pid_t pid) { return runtime_background_mode(pid, "audio"); }

int runtime_can_launch(const char *bundle) {
    Application *item = find_application(bundle);
    if (catalog_blocks_launch(bundle)) return EBUSY;
    return item && item->app && item->home ? 0 : ENOENT;
}

// PlugInKit children have their own process identity, not an application scene.
typedef struct ExtensionChild {
    Application item;
    pid_t host;
    char host_bundle[RB_LAUNCH_PAYLOAD_MAX];
    Service services[3];
    char names[2][RB_LAUNCH_PAYLOAD_MAX + 32];
    char view_alias[64];
    struct ExtensionChild *next;
} ExtensionChild;
static ExtensionChild *extensions;

static int launch_extension(RBRecord *request) {
    if (stopping || catalog_sync.pid) return EBUSY;
    bool live = false;
    for (size_t i = 0; i < application_count; ++i)
        if (applications[i].pid == request->pid && request->pid > 0) live = true;
    if (!live) return ESRCH;
    ExtensionChild *child = calloc(1, sizeof *child);
    if (!child) return ENOMEM;
    int error = ENOENT;
    bool main_service = false;
    Application *item = &child->item;
    for (size_t i = 0; i < application_count && error == ENOENT; ++i) {
        if (applications[i].pid != request->pid) continue;
        error = catalog_resolve_extension(&applications[i], request->bundle, item);
    }
    if (!error) {
        char home[PATH_MAX], fixed[PATH_MAX], tmp[PATH_MAX];
        char name[RB_LAUNCH_PAYLOAD_MAX + 32], identity[RB_LAUNCH_PAYLOAD_MAX + 32];
        snprintf(name, sizeof name, "XPC_SERVICE_NAME=%s", item->bundle);
        snprintf(identity, sizeof identity, "__CFBundleIdentifier=%s", item->bundle);
        char *extra[] = {name, identity, "XPC_FLAGS=0x1"};
        char **env = application_environment(item->home, home, fixed, tmp, extra, 3);
        char *launch = catalog_extension_arguments(item);
        main_service = launch != NULL;
        char *args[] = {item->app, NULL};
        char *service_args[] = {item->app, "-LaunchArguments", launch, "-BSServiceDomains",
                                "{\"XPCService\":{\"Services\":{\"MainService\":{}}}}", NULL};
        error = env ? spawn_managed(&item->pid, main_service ? service_args : args, env,
                                    g_manager_port, app_persona) : ENOMEM;
        free(launch);
        free(env);
    }
    if (error) {
        catalog_release_extension(item);
        free(child);
        return error;
    }
    snprintf(child->names[0], sizeof child->names[0], "%s.apple-extension-service", item->bundle);
    snprintf(child->names[1], sizeof child->names[1], "%s.viewservice", item->bundle);
    for (size_t i = 0; i < 3; ++i) {
        bootstrap_register(&child->services[i], i ? child->names[i-1] : item->bundle, item->app, NULL, true);
        child->services[i].pid = item->pid;
    }
    snprintf(child->view_alias, sizeof child->view_alias, "runtime.viewservice.%d", item->pid);
    child->services[main_service ? 0 : 2].lookup_alias = child->view_alias;
    child->host = request->pid;
    for (size_t i = 0; i < application_count; ++i)
        if (applications[i].pid == child->host)
            strlcpy(child->host_bundle, applications[i].bundle, sizeof child->host_bundle);
    child->next = extensions;
    extensions = child;
    request->pid = item->pid;
    rb_started(RB_DAEMON, item->pid);
    fprintf(stderr, "RuntimeManager extension=%s host=%d pid=%d\n", item->bundle, child->host, item->pid);
    return 0;
}

static void reap_extensions(pid_t host) {
    ExtensionChild **next = &extensions;
    while (*next) {
        ExtensionChild *child = *next;
        int status = 0;
        if (host < 0 || (host > 0 && host == child->host)) status = stop_child(child->item.pid);
        else if (!wait_child(child->item.pid, &status, WNOHANG)) {
            next = &child->next;
            continue;
        }
        rb_exited(child->item.pid, status);
        *next = child->next;
        for (size_t i = 0; i < 3; ++i) bootstrap_reset(&child->services[i]);
        catalog_release_extension(&child->item);
        free(child);
    }
}

int runtime_terminate(pid_t pid) {
    if (pid <= 0) return ESRCH;
    if (desktop.pid == pid) return rb_request_termination(pid);
    for (size_t i = 0; i < application_count; ++i)
        if (applications[i].pid == pid) return rb_request_termination(pid);
    return ESRCH;
}

static int launch_registered(const char *bundle, const char *probe_library) {
    Application *item = find_application(bundle);
    if (stopping) return ESHUTDOWN;
    if (catalog_blocks_launch(bundle)) return EBUSY;
    if (!item || !item->app || !item->home || !g_manager_port) return ENOENT;
    if (item->pid) return 0;
    char home_env[PATH_MAX], fixed_env[PATH_MAX], tmp_env[PATH_MAX];
    char xpc[RB_LAUNCH_PAYLOAD_MAX + 32], identity[RB_LAUNCH_PAYLOAD_MAX + 32];
    snprintf(xpc, sizeof xpc, "XPC_SERVICE_NAME=%s", bundle);
    snprintf(identity, sizeof identity, "__CFBundleIdentifier=%s", bundle);
    char injection[PATH_MAX + 32];
    char *defaults[] = {
        xpc, identity, "FEATUREFLAGS_ENABLED=RemoteTextInput/rti_oneness",
        "FEATUREFLAGS_DISABLED=KeyboardArbiter/DeferringGraph", NULL
    };
    size_t count = 4;
    if (probe_library && *probe_library) {
        if (snprintf(injection, sizeof injection, "DYLD_INSERT_LIBRARIES=%s", probe_library)
                >= (int)sizeof injection) return ENAMETOOLONG;
        defaults[count++] = injection;
    }
    char *owned = NULL;
    char **env = application_runtime_environment(item->app, item->home, home_env, fixed_env, tmp_env,
            defaults, count, &owned);
    if (!env) { free(owned); return ENOMEM; }
    char *args[] = {(char *)item->app, NULL};
    pid_t pid = 0;
    int error = spawn_managed(&pid, args, env, g_manager_port, app_persona);
    free(env);
    free(owned);
    if (error) return error;
    item->pid = pid;
    rb_started_app(pid, item->bundle);
    return 0;
}

int runtime_control(int op, int state) {
    if (op == RB_SHUTDOWN) {
        stopping = true;
        return 0;
    }
    if (stopping || op != RB_DEVICE || (state != 0 && state != 1)) return EINVAL;
    if (connected == (bool)state) return 0;
    connected = state;
    for (size_t i = 0; i < registry_count; ++i) {
        Service *service = &registry[i];
        if (state ? !service_job(service)->on_device : !service_job(service)->requires_device) continue;
        if (!state && i && service_job(&registry[i - 1]) == service_job(service)) continue;
        if (state) {
            int error = activate_service(service, registry, registry_count, g_manager_port);
            if (error) {
                runtime_control(RB_DEVICE, 0);
                return error;
            }
        } else if (service->pid && service_job(service)->requires_device) {
            kill(service->pid, SIGTERM);
        }
    }
    if (!state && desktop.pid) runtime_terminate(desktop.pid);
    return 0;
}

static void handle_native(NativeMessage *message, mach_msg_size_t capacity,
                          Service *services, size_t count, mach_port_t manager) {
    size_t offset = ((size_t)message->header.msgh_size + 3) & ~(size_t)3;
    const mach_msg_audit_trailer_t *audit = NULL;
    if (offset <= capacity - sizeof(mach_msg_audit_trailer_t)) {
        const void *bytes = (const unsigned char *)message + offset;
        const mach_msg_audit_trailer_t *trailer = bytes;
        if (trailer->msgh_trailer_size >= sizeof *trailer)
            audit = trailer;
    }
    if (audit) rb_identify_service(audit->msgh_audit);
    int id = message->header.msgh_id;
    if (id == RB_SYNC_CATALOG || id == RB_LAUNCH_EXTENSION) {
        RBMessage *request = (RBMessage *)message;
        if (message->header.msgh_size != sizeof *request ||
                (message->header.msgh_bits & MACH_MSGH_BITS_COMPLEX) ||
                MACH_MSGH_BITS_REMOTE(message->header.msgh_bits) != MACH_MSG_TYPE_PORT_SEND_ONCE) {
            mach_msg_destroy(&message->header);
            return;
        }
        bool authorized = false;
        pid_t caller = audit ? (pid_t)audit->msgh_audit.val[5] : 0;
        const char *authority = id == RB_LAUNCH_EXTENSION ? "com.apple.runningboard" : RB_SCENE_SERVICE;
        for (size_t i = 0; i < count; ++i)
            if (caller > 0 && services[i].pid == caller && !strcmp(services[i].name, authority))
                authorized = true;
        RBRecord key = request->record;
        mach_port_t reply = message->header.msgh_remote_port;
        message->header.msgh_remote_port = MACH_PORT_NULL;
        mach_msg_destroy(&message->header);
        if (id == RB_LAUNCH_EXTENSION) {
            int result = !authorized ? EPERM : !memchr(key.bundle, 0, sizeof key.bundle) ? EINVAL :
                launch_extension(&key);
            catalog_reply(reply, &key, result);
            return;
        }
        int error = !authorized || key.role != RB_HOST ? EPERM :
            !memchr(key.bundle, 0, sizeof key.bundle) ? EINVAL : start_catalog_sync(&key, reply);
        if (error) catalog_reply(reply, &key, error);
        return;
    }
    if (id == RB_LAUNCH_APP) {
        size_t max = message->header.msgh_size > sizeof(mach_msg_header_t)
            ? message->header.msgh_size - sizeof(mach_msg_header_t) : 0;
        if (max && max < RB_LAUNCH_PAYLOAD_MAX) {
            char bundle[RB_LAUNCH_PAYLOAD_MAX];
            memcpy(bundle, (const unsigned char *)message + sizeof(mach_msg_header_t), max);
            bundle[max] = 0;
            launch_registered(bundle, NULL);
        }
        message->header.msgh_remote_port = MACH_PORT_NULL;
        message->header.msgh_bits &= ~MACH_MSGH_BITS_REMOTE_MASK;
        mach_msg_destroy(&message->header);
        return;
    }
    if (id == RB_ENDPOINT_QUERY || (id >= RB_QUERY && id <= RB_RELEASE) || id == RB_CAN_LAUNCH || id == RB_TERMINATE
            || id == RB_WATCH_APPS || id == RB_NEXT_APP || id == RB_NEXT_SERVICE || id == RB_VISIBLE || id == RB_HIDDEN
            || rb_grant_operation(id) || id == RB_PREFETCH || id == RB_WATCH_DEVICE || id == RB_DEVICE || id == RB_SHUTDOWN) {
        pid_t endpoint_pid = 0;
        if (id == RB_ENDPOINT_QUERY && message->header.msgh_size == sizeof(RBMessage)) {
            mach_port_t endpoint = ((RBMessage *)message)->events.name;
            for (size_t i = 0; i < count; ++i) {
                if (services[i].checked_in && services[i].port == endpoint) {
                    endpoint_pid = services[i].pid;
                    break;
                }
            }
            for (ExtensionChild *child = extensions; !endpoint_pid && child; child = child->next) {
                for (size_t i = 0; i < 3; ++i) {
                    Service *service = &child->services[i];
                    if (service->checked_in && service->port == endpoint) endpoint_pid = service->pid;
                }
            }
        }
        rb_handle(&message->header, audit ? (pid_t)audit->msgh_audit.val[5] : 0, endpoint_pid);
        return;
    }
    for (ExtensionChild *child = extensions; audit && child; child = child->next) {
        pid_t caller = (pid_t)audit->msgh_audit.val[5];
        if (caller != child->host && caller != child->item.pid) {
            Service lookup = {.name = child->view_alias, .pid = child->item.pid};
            if (!bootstrap_extension_request(message, &lookup, caller, caller)) continue;
            for (size_t i = 0; i < count; ++i) {
                if (services[i].pid != caller || strcmp(services[i].name, "com.apple.runningboard")) continue;
                bootstrap_dispatch(message, audit, child->services, 3, manager, activate_service);
                return;
            }
            continue;
        }
        if (bootstrap_extension_attributes(message, child->services, child->item.version,
                                            child->host, child->host_bundle, caller)) return;
        for (size_t i = 0; i < 3; ++i) {
            if (!bootstrap_extension_request(message, &child->services[i], child->host, caller)) continue;
            bootstrap_dispatch(message, audit, &child->services[i], 1, manager, activate_service);
            return;
        }
    }
    bootstrap_dispatch(message, audit, services, count, manager, activate_service);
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

static bool carplay_application(const char *executable) {
    const char *slash = strrchr(executable, '/');
    if (!slash || slash - executable < 4 || strncmp(slash - 4, ".app", 4)) return false;
    char path[PATH_MAX];
    if (snprintf(path, sizeof path, "%.*s/Info.plist", (int)(slash - executable), executable) >= (int)sizeof path)
        return false;
    FILE *file = fopen(path, "rb");
    if (!file) return false;
    long size = fseek(file, 0, SEEK_END) ? -1 : ftell(file);
    unsigned char *bytes = size > 0 ? malloc((size_t)size) : NULL;
    xpc_object_t plist = NULL;
    if (bytes && !fseek(file, 0, SEEK_SET) && fread(bytes, 1, (size_t)size, file) == (size_t)size)
        plist = xpc_create_from_plist(bytes, (size_t)size);
    free(bytes);
    fclose(file);
    if (!plist) return false;
    bool supported = false;
    if (xpc_get_type(plist) == XPC_TYPE_DICTIONARY) {
        xpc_object_t manifest = xpc_dictionary_get_value(plist, "UIApplicationSceneManifest");
        xpc_object_t configurations = manifest && xpc_get_type(manifest) == XPC_TYPE_DICTIONARY
            ? xpc_dictionary_get_value(manifest, "UISceneConfigurations") : NULL;
        if (configurations && xpc_get_type(configurations) == XPC_TYPE_DICTIONARY) {
            const char *roles[] = {
                "CPTemplateApplicationSceneSessionRoleApplication",
                "CPTemplateApplicationDashboardSceneSessionRoleApplication",
                "CPTemplateApplicationInstrumentClusterSceneSessionRoleApplication",
            };
            for (size_t i = 0; i < sizeof roles / sizeof *roles; ++i) {
                xpc_object_t declarations = xpc_dictionary_get_value(configurations, roles[i]);
                if (declarations && xpc_get_type(declarations) == XPC_TYPE_ARRAY && xpc_array_get_count(declarations))
                    supported = true;
            }
        }
    }
    xpc_release(plist);
    return supported;
}

static const char *application_env_value(const char *name, char **extra, size_t count) {
    size_t length = strlen(name);
    while (count) {
        const char *entry = extra[--count];
        if (!strncmp(entry, name, length) && entry[length] == '=') return entry + length + 1;
    }
    return getenv(name);
}

static void application_insert_library(char *output, const char *library, size_t length) {
    if (!length) return;
    char *libraries = output + strlen("DYLD_INSERT_LIBRARIES=");
    for (const char *cursor = libraries; *cursor;) {
        const char *end = strchr(cursor, ':');
        size_t size = end ? (size_t)(end - cursor) : strlen(cursor);
        if (size == length && !memcmp(cursor, library, length)) return;
        if (!end) break;
        cursor = end + 1;
    }
    size_t used = strlen(output);
    if (*libraries) output[used++] = ':';
    memcpy(output + used, library, length);
    output[used + length] = 0;
}

static char **application_runtime_environment(const char *executable, const char *home,
        char *home_env, char *fixed_env, char *tmp_env, char **extra, size_t extra_count, char **owned) {
    *owned = NULL;
    if (!carplay_application(executable))
        return application_environment(home, home_env, fixed_env, tmp_env, extra, extra_count);
    char *combined[extra_count + 1];
    for (size_t i = 0; i < extra_count; ++i) combined[i] = extra[i];
    const char *existing = application_env_value("DYLD_INSERT_LIBRARIES", combined, extra_count);
    const char *required[] = {
        "/usr/local/lib/libRuntimeTouch.dylib",
        "/usr/local/lib/libRuntimeCarPlayApp.dylib",
    };
    size_t capacity = strlen("DYLD_INSERT_LIBRARIES=") + (existing ? strlen(existing) : 0) + 1;
    for (size_t i = 0; i < sizeof required / sizeof *required; ++i) capacity += strlen(required[i]) + 1;
    *owned = calloc(capacity, 1);
    if (!*owned) return NULL;
    strcpy(*owned, "DYLD_INSERT_LIBRARIES=");
    if (existing) {
        for (const char *cursor = existing; *cursor;) {
            const char *end = strchr(cursor, ':');
            application_insert_library(*owned, cursor, end ? (size_t)(end - cursor) : strlen(cursor));
            if (!end) break;
            cursor = end + 1;
        }
    }
    for (size_t i = 0; i < sizeof required / sizeof *required; ++i)
        application_insert_library(*owned, required[i], strlen(required[i]));
    combined[extra_count] = *owned;
    return application_environment(home, home_env, fixed_env, tmp_env, combined, extra_count + 1);
}

static int run_manager(Service *services, size_t count, char **probe, const char *probe_bundle, const char *probe_library) {
    static const Persona mobile = {.id = 1000, .uid = 501, .gid = 501};
    mach_port_t manager = new_port();
    if (!manager || mach_port_insert_right(mach_task_self(), manager, manager, MACH_MSG_TYPE_MAKE_SEND)) return 1;
    g_manager_port = manager;
    app_persona = &mobile;
    pid_t probe_pid = 0;
    int status = 0;
    bool probe_pending = probe_bundle != NULL;
    // Standalone bundle probes have no SceneHost connection to initiate registration.
    if (probe_bundle) {
        RBRecord request = {.role = RB_HOST};
        int error = start_catalog_sync(&request, MACH_PORT_NULL);
        if (error) {
            fprintf(stderr, "RuntimeManager probe catalog sync: %s\n", strerror(error));
            status = 126 << 8;
            stopping = true;
        }
    }
    for (size_t i = 0; !stopping && i < count; ++i) {
        if (!service_job(&services[i])->autostart || (probe && !strcmp(service_job(&services[i])->program ?: "", "/usr/local/bin/runtime-scene-host"))) continue;
        if (activate_service(&services[i], services, count, manager)) return 126;
    }
    if (probe) {
        if (spawn_managed(&probe_pid, probe, environ, manager, &mobile)) return 126;
        rb_started(RB_APP, probe_pid);
    }
    fprintf(stderr, "RuntimeManager pid=%d services=%zu applications=%zu\n", getpid(), count, application_count);
    NativeMessage small_message;
    NativeMessage *message = &small_message;
    mach_msg_size_t capacity = sizeof small_message;
    bool terminating = false, services_stopping = false;
    for (;;) {
        if (probe && wait_child(probe_pid, &status, WNOHANG) == probe_pid) break;
        bool alive = false;
        reap_extensions(0);
        for (size_t i = 0; i <= application_count; ++i) {
            Application *item = i == application_count ? &desktop : &applications[i];
            if (!item->pid) continue;
            int child_status = 0;
            pid_t exited = wait_child(item->pid, &child_status, WNOHANG);
            if (!exited) {
                if (stopping && !terminating) runtime_terminate(item->pid);
                alive = true;
                continue;
            }
            if (item->pid == probe_pid) {
                status = child_status;
                stopping = true;
            }
            reap_extensions(item->pid);
            rb_exited(item->pid, exited > 0 ? child_status : 1 << 8);
            for (size_t j = 0; j < count; ++j) {
                const FirmwareJob *job = service_job(&services[j]);
                if (!job->program && !strcmp(job->label, item->bundle))
                    bootstrap_reset(&services[j]);
            }
            item->pid = 0;
        }
        if (stopping && terminating && !alive) {
            bool waiting = false;
            for (size_t i = 0; i < count; ++i) {
                if (!service_job(&services[i])->supervised || !services[i].pid) continue;
                if (!services_stopping && (!i || services[i].provider != services[i - 1].provider))
                    kill(services[i].pid, SIGTERM);
                waiting = true;
            }
            services_stopping = true;
            if (!waiting) break;
        }
        terminating = stopping;
        if (catalog_sync.pid) {
            int install_status = 0;
            pid_t result = wait_child(catalog_sync.pid, &install_status, WNOHANG);
            if (result) {
                int error = result < 0 || !WIFEXITED(install_status) || WEXITSTATUS(install_status) ? EIO : 0;
                finish_catalog_sync(error);
                if (probe_pending && !stopping) {
                    probe_pending = false;
                    if (!error) error = launch_registered(probe_bundle, probe_library);
                    if (error) {
                        fprintf(stderr, "RuntimeManager probe %s: %s\n", probe_bundle, strerror(error));
                        status = 126 << 8;
                        stopping = true;
                    } else {
                        probe_pid = find_application(probe_bundle)->pid;
                    }
                }
            } else if (stopping || time(NULL) >= catalog_sync.deadline) {
                kill(catalog_sync.pid, SIGKILL);
            }
        }
        rb_tick();
        reap_services(services, count);
        if (!stopping) {
            for (size_t i = 0; i < count; ++i)
                if (service_job(&services[i])->supervised && !services[i].pid &&
                    (!i || services[i].provider != services[i - 1].provider))
                    activate_service(&services[i], services, count, manager);
            bootstrap_retry(services, count, manager, activate_service);
        }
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
            status = 1 << 8;
            break;
        }
        handle_native(message, capacity, services, count, manager);
    }
    reap_extensions(-1);
    if (catalog_sync.pid) { stop_child(catalog_sync.pid); finish_catalog_sync(ECANCELED); }
    for (size_t i = 0; i <= application_count; ++i) {
        Application *item = i == application_count ? &desktop : &applications[i];
        if (!item->pid) continue;
        rb_exited(item->pid, stop_child(item->pid));
        item->pid = 0;
    }
    g_manager_port = MACH_PORT_NULL;
    if (message != &small_message)
        free(message);
    for (size_t i = 0; i < count; ++i) {
        pid_t provider = services[i].pid;
        if (!provider || provider == getpid())
            continue;
        rb_exited(provider, stop_child(provider));
        for (size_t j = i + 1; j < count; ++j)
            if (services[j].pid == provider)
                services[j].pid = 0;
    }
    for (size_t i = 0; i < count; ++i) bootstrap_reset(&services[i]);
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
    if (getpid() == 1 && argc == 1) {
        int log = open("/private/var/tmp/runtime-manager.log", O_WRONLY | O_TRUNC | O_CREAT | O_CLOEXEC, 0600);
        if (log >= 0) {
            dup2(log, STDERR_FILENO);
            close(log);
        }
    }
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
    char **probe = NULL;
    const char *bundle = NULL;
    if (argc >= 3 && !strcmp(argv[1], "--probe-exec")) probe = argv + 2;
    else if ((argc == 3 || (argc == 4 && argv[3][0] == '/')) && !strcmp(argv[1], "--probe-app"))
        bundle = argv[2];
    else if (argc != 1) return 2;

    FirmwareCatalog firmware = {0};
    int status = firmware_load("/System/Library/xpc/launchd.plist",
                               "/usr/local/share/runtime/providers.plist", &firmware);
    if (status) {
        fprintf(stderr, "RuntimeManager firmware: %d\n", status);
        return status;
    }
    status = catalog_load("/private/var/tmp/runtime-users.json", &applications, &application_count);
    if (status) {
        fprintf(stderr, "RuntimeManager catalog: %d\n", status);
        firmware_free(&firmware);
        return status;
    }
    size_t total = 0;
    for (size_t i = 0; i < firmware.count; ++i) total += firmware.jobs[i].service_count;
    registry = calloc(total, sizeof *registry);
    if (!registry && total) return ENOMEM;
    bool user_manager = false;
    for (size_t i = 0; i < firmware.count; ++i) {
        FirmwareJob *job = &firmware.jobs[i];
        if (!strcmp(job->label, "com.apple.mobile.usermanagerd")) user_manager = true;
        for (size_t j = 0; j < job->service_count; ++j) {
            FirmwareService *name = &job->services[j];
            Service *service = &registry[registry_count++];
            bootstrap_register(service, name->name, job->program, job, name->reset_at_close);
            service->supervised = job->supervised;
            if (!strcmp(name->name, "com.apple.frontboard.systemappservices"))
                service->lookup_alias = "com.apple.UIKit.KeyboardManagement.hosted";
        }
    }
    if (user_manager) status = initialize_user();
    if (!status) status = run_manager(registry, registry_count, probe, bundle, bundle ? argv[3] : NULL);
    free(registry);
    catalog_free(applications, application_count);
    firmware_free(&firmware);
    return status;
}
