// SPDX-License-Identifier: GPL-3.0-or-later
#include <dlfcn.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

typedef kern_return_t (*bootstrap_method)(mach_port_t, const char *, mach_port_t *);
static const char mobile[] = "dev.iosruntime.persona.mobile";
static const char system_name[] = "dev.iosruntime.persona.system";
static const char reset_name[] = "dev.iosruntime.reset-at-close";

typedef struct {
    mach_msg_header_t header;
    int pid;
    uid_t uid;
    gid_t gid;
} Identity;

typedef struct {
    Identity identity;
    mach_msg_max_trailer_t trailer;
} Envelope;

static int send(mach_msg_header_t *message) {
    return mach_msg(message, MACH_SEND_MSG | MACH_SEND_TIMEOUT, message->msgh_size,
                    0, MACH_PORT_NULL, 5000, MACH_PORT_NULL);
}

static int receive(mach_port_t port, Envelope *envelope) {
    return mach_msg(&envelope->identity.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                    0, sizeof *envelope, port, 5000, MACH_PORT_NULL);
}

static int answer(mach_port_t endpoint, bool close_after_receive) {
    Envelope request = {0};
    if (receive(endpoint, &request))
        return 1;
    if (close_after_receive &&
        mach_port_mod_refs(mach_task_self(), endpoint, MACH_PORT_RIGHT_RECEIVE, -1))
        return 1;
    Identity reply = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MOVE_SEND_ONCE, 0),
            .msgh_size = sizeof reply,
            .msgh_remote_port = request.identity.header.msgh_remote_port,
        },
        .pid = getpid(),
        .uid = getuid(),
        .gid = getgid(),
    };
    return send(&reply.header) != KERN_SUCCESS;
}

static int provider(mach_port_t manager, const char *name) {
    bootstrap_method check_in = (bootstrap_method)dlsym(RTLD_DEFAULT, "bootstrap_check_in");
    mach_port_t endpoint = MACH_PORT_NULL;
    if (!check_in || check_in(manager, name, &endpoint) || !MACH_PORT_VALID(endpoint))
        return 1;
    if (!strcmp(name, reset_name)) {
        mach_port_t duplicate = MACH_PORT_NULL;
        if (check_in(manager, name, &duplicate) != 1101 || answer(endpoint, true))
            return 1;
        // The first reply is sent after closing the old receive right. This allows the
        // next client lookup to arrive while the provider is still waiting to check in.
        usleep(200000);
        if (check_in(manager, name, &endpoint) || !MACH_PORT_VALID(endpoint))
            return 1;
    }
    return answer(endpoint, false);
}

static int query(bootstrap_method lookup, mach_port_t manager, const char *name, uid_t uid, gid_t gid) {
    mach_port_t endpoint = MACH_PORT_NULL, reply = MACH_PORT_NULL;
    if (lookup(manager, name, &endpoint) || !MACH_PORT_VALID(endpoint) ||
        mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply))
        return 0;
    mach_msg_header_t request = {
        .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
        .msgh_size = sizeof request,
        .msgh_remote_port = endpoint,
        .msgh_local_port = reply,
    };
    Envelope response = {0};
    bool ok = !send(&request) && !receive(reply, &response) &&
        response.identity.header.msgh_size == sizeof(Identity) &&
        response.identity.uid == uid && response.identity.gid == gid;
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    mach_port_deallocate(mach_task_self(), endpoint);
    return ok ? response.identity.pid : 0;
}

static bool mobile_identity(void) {
    pid_t parent = getppid();
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, parent};
    struct kinfo_proc info = {0};
    size_t size = sizeof info;
    return getuid() == 501 && geteuid() == 501 && getgid() == 501 && getegid() == 501 &&
        sysctl(mib, sizeof mib / sizeof mib[0], &info, &size, NULL, 0) == 0 &&
        size == sizeof info && info.kp_proc.p_pid == parent && info.kp_eproc.e_ucred.cr_uid == 0;
}

static bool large_bootstrap_request(mach_port_t manager) {
    mach_port_t reply = MACH_PORT_NULL;
    if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply))
        return false;
    struct {
        mach_msg_header_t header;
        unsigned char payload[16384];
    } request = {
        .header = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND_ONCE),
            .msgh_size = sizeof request,
            .msgh_remote_port = manager,
            .msgh_local_port = reply,
            .msgh_id = 0x40000320,
        },
    };
    union {
        mach_msg_header_t header;
        unsigned char bytes[256];
    } response = {0};
    bool answered = send(&request.header) == KERN_SUCCESS &&
        mach_msg(&response.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof response,
                 reply, 5000, MACH_PORT_NULL) == KERN_SUCCESS &&
        response.header.msgh_id == 0x20000000 && response.header.msgh_size == 64;
    uint64_t error = 0;
    memcpy(&error, response.bytes + 56, sizeof error);
    answered = answered && !memcmp(response.bytes + 44, "error", sizeof "error") && error == 1102;
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    return answered;
}

int main(int argc, char **argv) {
    alarm(12);
    mach_port_t manager = MACH_PORT_NULL;
    if (argc != 2 || task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &manager))
        return 1;
    bool mobile_app = !strcmp(argv[1], "--verify-mobile");
    bool reset = !strcmp(argv[1], "--verify-reset");
    if (!mobile_app && !reset && strcmp(argv[1], "--verify"))
        return provider(manager, argv[1]);
    if (mobile_app && !mobile_identity())
        return 1;
    bootstrap_method lookup = (bootstrap_method)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    if (!lookup)
        return 1;
    if (reset) {
        if (!large_bootstrap_request(manager))
            return 1;
        dprintf(STDOUT_FILENO, "PASS large bootstrap request\n");
        int first = query(lookup, manager, reset_name, 0, 0);
        int second = query(lookup, manager, reset_name, 0, 0);
        if (!first || first != second)
            return 1;
        dprintf(STDOUT_FILENO, "PASS reset-at-close provider=%d\n", first);
        return 0;
    }
    int first = query(lookup, manager, mobile, 501, 501);
    int system = query(lookup, manager, system_name, 0, 0);
    int restarted = query(lookup, manager, mobile, 501, 501);
    if (!first || !system || !restarted || first == system || first == restarted || system == restarted)
        return 1;
    if (mobile_app)
        dprintf(STDOUT_FILENO, "PASS mobile app uid=501 gid=501 manager uid=0 provider pid=%d uid=0 gid=0\n",
                system);
    dprintf(STDOUT_FILENO, "PASS persona mobile=%d system=%d restarted=%d\n", first, system, restarted);
    return 0;
}
