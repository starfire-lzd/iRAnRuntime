// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../guest/xpc/bootstrap.h"
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

static int launches;

static int activate(Service *item, Service *services, size_t count, mach_port_t manager) {
    (void)manager;
    if (!item->pid) ++launches;
    for (size_t i = 0; i < count; ++i)
        if (services[i].provider == item->provider) services[i].pid = getpid();
    return 0;
}

static mach_port_t begin_request(Service *services, const char *name, bool check_in, pid_t caller) {
    mach_port_t reply, once;
    mach_msg_type_name_t type;
    assert(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply));
    assert(!mach_port_extract_right(mach_task_self(), reply, MACH_MSG_TYPE_MAKE_SEND_ONCE, &once, &type));
    NativeMessage m = {0};
    size_t length = strlen(name) + 1;
    size_t width = (length + 3) & ~(size_t)3;
    uint32_t fields[] = {0x40585043, 5, 0xf000, (uint32_t)width + 20, 1, 0x656d616e, 0, 0x9000, (uint32_t)length};
    memcpy(&m.header + 1, fields, sizeof fields);
    memcpy((char *)(&m.header + 1) + sizeof fields, name, length);
    m.header.msgh_size = sizeof m.header + sizeof fields + width;
    m.header.msgh_id = check_in ? 0x40000325 : 0x40000324;
    m.header.msgh_remote_port = once;
    m.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_PORT_SEND_ONCE, 0);
    mach_msg_audit_trailer_t audit = {0};
    audit.msgh_audit.val[5] = caller;
    bootstrap_dispatch(&m, &audit, services, 2, MACH_PORT_NULL, activate);
    return reply;
}

static mach_port_t receive_reply(mach_port_t reply) {
    NativeMessage m = {0};
    assert(!mach_msg(&m.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, reply, 1000, MACH_PORT_NULL));
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
    return m.header.msgh_bits & MACH_MSGH_BITS_COMPLEX ? m.port.name : MACH_PORT_NULL;
}

static mach_port_t request(Service *services, const char *name, bool check_in, pid_t caller) {
    return receive_reply(begin_request(services, name, check_in, caller));
}

int main(void) {
    Service services[2];
    bootstrap_register(&services[0], "first", "/provider", services, true);
    bootstrap_register(&services[1], "second", "/provider", services, true);
    services[0].lookup_alias = "alias";
    mach_port_t a = request(services, "first", false, 80);
    mach_port_t b = request(services, "second", false, 90);
    assert(request(services, "alias", false, 80) == a);
    assert(!request(services, "alias", true, getpid()));
    assert(a && b && a != b && launches == 1);
    assert(!request(services, "first", true, getpid() + 1));
    assert(request(services, "first", true, getpid()) == a);
    assert(request(services, "second", true, getpid()) == b);
    assert(!request(services, "first", true, getpid()));
    assert(!mach_port_mod_refs(mach_task_self(), a, MACH_PORT_RIGHT_RECEIVE, -1));
    mach_port_t replacement = request(services, "first", true, getpid());
    assert(request(services, "alias", false, 80) == replacement);
    assert(replacement && replacement != a && launches == 1);
    assert(request(services, "second", false, 80) == b);
    bootstrap_reset(&services[0]);
    bootstrap_reset(&services[1]);
    assert(!services[0].port && !services[1].port);
    assert(request(services, "first", false, 90) && launches == 2);
    assert(request(services, "second", false, 90) && launches == 2);
    a = request(services, "first", true, getpid());
    assert(a && !mach_port_mod_refs(mach_task_self(), a, MACH_PORT_RIGHT_RECEIVE, -1));
    mach_port_t pending = begin_request(services, "first", false, 80);
    assert(services[0].pending);
    bootstrap_provider_exited(&services[0]);
    bootstrap_provider_exited(&services[1]);
    bootstrap_retry(services, 2, MACH_PORT_NULL, activate);
    mach_port_t recovered = receive_reply(pending);
    assert(recovered && recovered != a && launches == 3 && !services[0].pending);
    assert(request(services, "first", true, getpid()) == recovered);
    bootstrap_reset(&services[0]);
    bootstrap_reset(&services[1]);
    return 0;
}
