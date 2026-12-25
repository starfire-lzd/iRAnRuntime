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
        if (services[i].provider == item->provider && !services[i].pid) services[i].pid = getpid();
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
    Service extension = {.name = name, .pid = 72};
    assert(bootstrap_extension_request(&m, &extension, 70, 72));
    assert(bootstrap_extension_request(&m, &extension, 70, 70) == !check_in);
    assert(!bootstrap_extension_request(&m, &extension, 71, 70));
    extension.name = "different.bundle";
    assert(!bootstrap_extension_request(&m, &extension, 70, 72));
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

static void check_extension_attributes(void) {
    Service service = {.pid = 72, .name = "example.share", .program = "/PlugIns/Share.appex/Share"};
    mach_port_t reply, once;
    mach_msg_type_name_t type;
    assert(!mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &reply));
    assert(!mach_port_extract_right(mach_task_self(), reply, MACH_MSG_TYPE_MAKE_SEND_ONCE, &once, &type));
    NativeMessage request = {0}, response = {0};
    uint32_t fields[] = {0x40585043, 5, 0xf000, 20, 1, 0x646970, 0x3000, 72, 0};
    memcpy(&request.header + 1, fields, sizeof fields);
    request.header.msgh_size = sizeof request.header + sizeof fields;
    request.header.msgh_id = 0x400002c8;
    request.header.msgh_remote_port = once;
    assert(!bootstrap_extension_attributes(&request, &service, "1", 70, "example", 71));
    assert(bootstrap_extension_attributes(&request, &service, "1", 70, "example", 72));
    assert(!mach_msg(&response.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof response, reply, 1000, MACH_PORT_NULL));
    assert(memmem(&response, response.header.msgh_size, "example.share", sizeof "example.share"));
    assert(memmem(&response, response.header.msgh_size, "/PlugIns/Share.appex", sizeof "/PlugIns/Share.appex"));
    mach_port_mod_refs(mach_task_self(), reply, MACH_PORT_RIGHT_RECEIVE, -1);
}

int main(void) {
    check_extension_attributes();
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
    bootstrap_register(&services[0], "persistent", "/provider", services, false);
    services[0].supervised = true;
    mach_port_t cached = request(services, "persistent", false, 80);
    assert(cached && request(services, "persistent", true, getpid()) == cached);
    for (int round = 0; round < 2; ++round) {
        assert(!mach_port_mod_refs(mach_task_self(), cached, MACH_PORT_RIGHT_RECEIVE, -1));
        bootstrap_provider_exited(&services[0]);
        assert(!services[0].checked_in && !services[0].pid && services[0].port == cached);
        // libxpc queues its reconnect before the replacement listener checks in.
        mach_msg_header_t ping = {
            .msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0),
            .msgh_remote_port = cached, .msgh_id = 100 + round,
        };
        assert(!mach_msg(&ping, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof ping, 0, 0, 0, 0));
        services[0].pid = getpid();
        assert(request(services, "persistent", true, getpid()) == cached);
        NativeMessage queued = {0};
        assert(!mach_msg(&queued.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof queued, cached, 0, 0));
        assert(queued.header.msgh_id == 100 + round);
    }
    bootstrap_reset(&services[0]);
    assert(!services[0].backup && !services[0].port);
    bootstrap_register(&services[0], "shared.extension", "/extension", &services[0], true);
    bootstrap_register(&services[1], "shared.extension", "/extension", &services[1], true);
    services[0].pid = getpid();
    services[1].pid = getpid() + 1;
    mach_port_t first = request(services, "shared.extension", true, getpid());
    mach_port_t second = request(services, "shared.extension", true, getpid() + 1);
    assert(first && second && first != second);
    assert(request(services, "shared.extension", false, getpid()) == first);
    assert(request(services, "shared.extension", false, getpid() + 1) == second);
    bootstrap_reset(&services[0]);
    assert(!services[0].port && services[1].port == second && services[1].checked_in);
    assert(request(services, "shared.extension", false, getpid() + 1) == second);
    bootstrap_reset(&services[1]);
    return 0;
}
