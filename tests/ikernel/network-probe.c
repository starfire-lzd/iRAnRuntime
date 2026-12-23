// SPDX-License-Identifier: GPL-3.0-or-later
#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <net/if.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>

extern CFTypeRef SCDynamicStoreCreate(CFAllocatorRef, CFStringRef, void*, void*);
extern CFPropertyListRef SCDynamicStoreCopyValue(CFTypeRef, CFStringRef);

static int matches(CFDictionaryRef state, CFStringRef key, struct in_addr addr) {
    CFArrayRef list = CFDictionaryGetValue(state, key);
    if (!list || !CFArrayGetCount(list)) return 0;
    char text[INET_ADDRSTRLEN];
    if (!inet_ntop(AF_INET, &addr, text, sizeof text)) return 0;
    CFStringRef expected = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
    int ok = CFEqual(expected, CFArrayGetValueAtIndex(list, 0));
    CFRelease(expected);
    return ok;
}

struct agent_record {
    uint8_t id[16];
    char domain[32], type[32], description[128];
    uint32_t flags, size;
};
struct agent_query { struct agent_record record; void *data; };

extern int necp_open(int);
extern int necp_client_action(int, uint32_t, void *, size_t, void *, size_t);
extern int necp_session_open(int);
extern int necp_session_action(int, uint32_t, void *, size_t, void *, size_t);

static int path_has_agent(int fd, uint8_t *client, const uint8_t *uuid) {
    uint8_t result[2048];
    int n = necp_client_action(fd, 4, client, 16, result, sizeof result);
    if (n <= 0) return -1;
    for (int pos = 0; pos + 5 <= n;) {
        uint32_t len;
        memcpy(&len, result + pos + 1, 4);
        if (len > n - pos - 5) return -1;
        if (result[pos] == 6 && len == 20 && !memcmp(result + pos + 9, uuid, 16)) return 1;
        pos += 5 + len;
    }
    return 0;
}

static int agent_path(const uint8_t *uuid) {
    int fd = necp_open(0), session = necp_session_open(0);
    uint8_t client[16], params[] = {11, 1, 0, 0, 0, IPPROTO_TCP};
    uint8_t rule[] = {2,4,0,0,0,1,0,0,0, 4,17,0,0,0,14, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
                      3,6,0,0,0,9,0,'e','n','0',0};
    memcpy(rule + 15, uuid, 16);
    uint32_t id = 0;
    struct { struct agent_record record; uint32_t data; } agent = {0};
    int ok = fd >= 0 && session >= 0 &&
        !necp_client_action(fd, 8, (void *)uuid, 16, &agent, sizeof agent) &&
        !memcmp(agent.record.id, uuid, 16) && agent.record.size == 4 && agent.data == 10 &&
        !necp_client_action(fd, 1, client, sizeof client, params, sizeof params) &&
        !necp_session_action(session, 1, rule, sizeof rule, &id, sizeof id) && id &&
        path_has_agent(fd, client, uuid) == 0 &&
        !necp_session_action(session, 4, NULL, 0, NULL, 0) && path_has_agent(fd, client, uuid) == 1;
    memcpy(rule + sizeof rule - 4, "lo0", 4);
    ok = ok && !necp_session_action(session, 3, &id, sizeof id, NULL, 0) &&
        !necp_session_action(session, 1, rule, sizeof rule, &id, sizeof id) &&
        !necp_session_action(session, 4, NULL, 0, NULL, 0) && path_has_agent(fd, client, uuid) == 0;
    memcpy(rule + sizeof rule - 4, "en0", 4);
    ok = ok && !necp_session_action(session, 6, NULL, 0, NULL, 0) &&
        !necp_session_action(session, 1, rule, sizeof rule, &id, sizeof id) &&
        !necp_session_action(session, 4, NULL, 0, NULL, 0);
    int copy = dup(session);
    if (session >= 0) close(session);
    ok = ok && copy >= 0 && path_has_agent(fd, client, uuid) == 1;
    if (copy >= 0) close(copy);
    ok = ok && path_has_agent(fd, client, uuid) == 0;
    if (fd >= 0) close(fd);
    fprintf(stderr, "NetworkProbe agent_path=%d\n", ok);
    return ok;
}

static int combined_path(int ctl, const uint8_t *uuid) {
    int client = necp_open(0), session = necp_session_open(0);
    struct { char name[16]; uint8_t id[16]; } binding = {"en0"};
    memcpy(binding.id, uuid, 16);
    uint8_t rule[31 + 71 + 14 + 11] = {
        2,4,0,0,0,1,0,0,0, 4,17,0,0,0,14,
        [31] = 3,66,0,0,0,16,0,
        [102] = 3,9,0,0,0,3,0,'e','x','a','m','p','l','e',
        [116] = 3,6,0,0,0,7,0
    };
    memcpy(rule + 15, uuid, 16);
    memcpy(rule + 38, "test", 4);
    memcpy(rule + 70, "probe", 5);
    uint32_t uid = geteuid(), id = 0;
    memcpy(rule + 123, &uid, 4);
    uint8_t params[64] = {3}, ids[2][16];
    int ok = session >= 0 && client >= 0 &&
        !necp_session_action(session, 1, rule, sizeof rule, &id, 4) &&
        !necp_session_action(session, 4, NULL, 0, NULL, 0);
    const char *hosts[] = {"A.Example.", "notexample"};
    for (int i = 0; i < 2 && ok; ++i) {
        params[1] = strlen(hosts[i]);
        memcpy(params + 5, hosts[i], params[1]);
        ok = !necp_client_action(client, 1, ids[i], 16, params, 5 + params[1]) &&
            path_has_agent(client, ids[i], uuid) == 0;
    }
    if (ok && !ioctl(ctl, 0xc02069a5UL, &binding)) {
        ok = path_has_agent(client, ids[0], uuid) == 1 && path_has_agent(client, ids[1], uuid) == 0;
        if (ioctl(ctl, 0xc02069a6UL, &binding)) ok = 0;
        ok = ok && path_has_agent(client, ids[0], uuid) == 0;
    } else ok = 0;
    if (session >= 0) close(session);
    if (client >= 0) close(client);
    fprintf(stderr, "NetworkProbe combined_path=%d\n", ok);
    return ok;
}

static int agent_control(int fd) {
    int ctl = socket(32, SOCK_DGRAM, 2);
    if (ctl < 0) return 0;
    struct { uint32_t id; char name[96]; } info = {0, "com.apple.net.netagent"};
    struct { uint8_t len, family; uint16_t sysaddr; uint32_t id, unit, reserved[5]; }
        addr = {32, 32, 2};
    struct { struct agent_record record; uint32_t data; } msg = {
        {{42, 1}, "test", "probe", "network probe", 0, 4}, 10};
    struct agent_query query = {0};
    struct { uint32_t size, pad; void *data; } list = {0};
    uint8_t ids[64][16];
    uint64_t count = 7;
    socklen_t len = sizeof count;
    uint32_t payload = 0;
    int ok = !ioctl(ctl, 0xc0644e03UL, &info);
    addr.id = info.id;
    ok = ok && !connect(ctl, (struct sockaddr*)&addr, sizeof addr) &&
         !setsockopt(ctl, 2, 1, &msg, sizeof msg) &&
         !setsockopt(ctl, 2, 16, &count, sizeof count);
    ok = ok && agent_path(msg.record.id) && combined_path(fd, msg.record.id);
    count = 0;
    msg.data = 11;
    memcpy(query.record.id, msg.record.id, 16);
    ok = ok && !getsockopt(ctl, 2, 16, &count, &len) && count == 7 &&
         !setsockopt(ctl, 2, 3, &msg, sizeof msg) &&
         !ioctl(fd, 0xc0e069a8UL, &query) && query.record.size == 4 && (query.record.flags & 1);
    query.data = &payload;
    ok = ok && !ioctl(fd, 0xc0e069a8UL, &query) && payload == 11 &&
         !ioctl(fd, 0xc01069beUL, &list) && list.size && list.size <= sizeof ids;
    list.data = ids;
    ok = ok && !ioctl(fd, 0xc01069beUL, &list);
    unsigned i = 0;
    while (ok && i < list.size/16 && memcmp(ids[i], msg.record.id, 16)) ++i;
    struct { uint8_t op, flags; uint16_t pad; uint32_t id, error, length; } h = {2,0,0,99};
    ok = ok && i < list.size/16 && send(ctl, &h, sizeof h, 0) == sizeof h &&
         recv(ctl, &h, sizeof h, MSG_DONTWAIT) == sizeof h && h.flags == 1 && h.id == 99 && !h.error &&
         !setsockopt(ctl, 2, 1, &msg, sizeof msg);
    ok = ok && !setsockopt(ctl, 2, 2, NULL, 0) && !setsockopt(ctl, 2, 28, NULL, 0) &&
         !setsockopt(ctl, 2, 1, &msg, sizeof msg);
    msg.record.id[1] = 2;
    ok = ok && !setsockopt(ctl, 2, 1, &msg, sizeof msg) &&
         !setsockopt(ctl, 2, 2, msg.record.id, 16) &&
         !ioctl(fd, 0xc0e069a8UL, &query) && !setsockopt(ctl, 2, 29, NULL, 0) &&
         ioctl(fd, 0xc0e069a8UL, &query) == -1 && errno == ENOENT;
    msg.record.id[1] = 1;
    struct { char name[16]; uint8_t id[16]; } binding = {"lo0", {42,1}};
    struct { char name[16]; uint32_t count, reserved; void *ids; } attached = {"lo0"};
    ok = ok && !ioctl(fd, 0xc02069a7UL, &attached);
    uint32_t before = attached.count;
    ok = ok && !setsockopt(ctl, 2, 1, &msg, sizeof msg) && !ioctl(fd, 0xc02069a5UL, &binding);
    close(ctl);
    ok = ok && !ioctl(fd, 0xc02069a7UL, &attached) && attached.count == before && ioctl(fd, 0xc0e069a8UL, &query) == -1 && errno == ENOENT;
    fprintf(stderr, "NetworkProbe registry=%d count=%llu payload=%u\n", ok, count, payload);
    return ok;
}

static int interface_controls(void) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    int fd6 = socket(AF_INET6, SOCK_DGRAM, 0);
    if (fd < 0 || fd6 < 0) return 0;
    struct { uint32_t count, reserved; uint32_t *indices; } order;
    uint32_t indices[3] = {0};
    order = (typeof(order)){3, 0, indices};
    struct { char name[16]; uint64_t index; } def = {"en0", 0};
    struct { char name[16]; uint32_t enabled; uint8_t pad[12]; } qos = {"en0"};
    int ok = !ioctl(fd, 0xc01069b3UL, &order) && order.count <= 3 &&
             !ioctl(fd6, 0xc0186956UL, &def) && !ioctl(fd, 0xc02069b7UL, &qos);
    struct { char name[16]; uint8_t id[16]; } agent = {"lo0", {1, 2, 3, 4}};
    uint8_t ids[64][16];
    struct { char name[16]; uint32_t count, reserved; void *ids; } list = {"lo0"};
    ok = ok && !ioctl(fd, 0xc02069a7UL, &list);
    uint32_t before = list.count;
    ok = ok && !ioctl(fd, 0xc02069a5UL, &agent) && !ioctl(fd, 0xc02069a5UL, &agent);
    list.count = 64;
    list.ids = ids;
    ok = ok && !ioctl(fd, 0xc02069a7UL, &list) && list.count == before + 1 &&
         !memcmp(ids[before], agent.id, 16);
    if (ioctl(fd, 0xc02069a6UL, &agent)) ok = 0;
    ok = ok && !ioctl(fd, 0xc02069a7UL, &list) && list.count == before;
    strcpy(list.name, "en0");
    list.ids = NULL;
    ok = ok && !ioctl(fd, 0xc02069a7UL, &list);
    if (ok && list.count) {
        struct agent_query query = {0};
        list.ids = ids;
        list.count = 64;
        ok = !ioctl(fd, 0xc02069a7UL, &list) && list.count;
        if (ok) memcpy(query.record.id, ids[0], 16);
        ok = ok && !ioctl(fd, 0xc0e069a8UL, &query) && (query.record.flags & 1);
    }
    ok = agent_control(fd) && ok;
    fprintf(stderr, "NetworkProbe agents=%d en0_count=%u\n", ok, list.count);
    typeof(qos) policy = {"lo0"};
    ok = ok && !ioctl(fd, 0xc020699dUL, &policy) && !policy.enabled;
    const unsigned long getters[] = {0xc02069ccUL, 0xc02069daUL};
    for (int i = 0; ok && i < 2; ++i) {
        ok = !ioctl(fd, getters[i], &policy);
        uint32_t initial = policy.enabled;
        policy.enabled = !initial;
        if (!ok || ioctl(fd, getters[i] + 1, &policy)) { ok = 0; break; }
        policy.enabled = initial;
        ok = !ioctl(fd, getters[i], &policy) && policy.enabled == !initial;
        policy.enabled = initial;
        if (ioctl(fd, getters[i] + 1, &policy)) ok = 0;
    }
    fprintf(stderr, "NetworkProbe controls=%d ordered=%u default6=%llu qos=%u errno=%d\n",
            ok, order.count, def.index, qos.enabled, ok ? 0 : errno);
    close(fd);
    close(fd6);
    return ok;
}

static int echo_test(const char* host, struct in_addr expected) {
    struct sockaddr_in peer = {.sin_len = sizeof(peer), .sin_family = AF_INET, .sin_port = htons(45938)};
    if (inet_pton(AF_INET, host, &peer.sin_addr) != 1) return 0;
    unsigned index = if_nametoindex("en0");
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    const char request[] = "androidruntime-en0";
    char reply[sizeof request + 1];
    struct pollfd pollfd = {fd, POLLIN, 0};
    struct sockaddr_in source = {0};
    socklen_t length = sizeof source;
    int ok = index && !setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof index) &&
             !connect(fd, (struct sockaddr*)&peer, sizeof peer) &&
             !getsockname(fd, (struct sockaddr*)&source, &length) &&
             source.sin_addr.s_addr == expected.s_addr &&
             send(fd, request, sizeof request, 0) == sizeof request &&
             poll(&pollfd, 1, 1500) > 0 && recv(fd, reply, sizeof reply, 0) == sizeof request &&
             !memcmp(reply, request, sizeof request);
    fprintf(stderr, "NetworkProbe echo=%d ifindex=%u source_match=%d errno=%d\n",
            ok, index, source.sin_addr.s_addr == expected.s_addr, ok ? 0 : errno);
    close(fd);
    return ok;
}

static void read_routes(int fd, unsigned* events) {
    unsigned char msg[512];
    ssize_t n;
    while ((n = recv(fd, msg, sizeof msg, MSG_DONTWAIT)) >= 4) {
        uint16_t len, index;
        memcpy(&len, msg, 2);
        if (len != n || msg[2] != 5 || n < 16) continue;
        int type = msg[3];
        memcpy(&index, msg + (type == 1 || type == 2 ? 4 : 12), 2);
        if (index != 4) continue;
        if (type == 14 && n == 112) *events |= (msg[8] & IFF_RUNNING) ? 1 : 2;
        if (type == 12 && n == 68) *events |= 4;
        if (type == 13 && n == 68) *events |= 8;
        if (type == 1 && n >= 92) *events |= 16;
        if (type == 2 && n >= 92) *events |= 32;
        fprintf(stderr, "NetworkProbe route=%d index=%u events=%u\n", type, index, *events);
    }
}

extern int corewifi_status(void);
extern int corewifi_control(void);

void network_service_status(void) {
    CFTypeRef store = SCDynamicStoreCreate(NULL, CFSTR("NetworkProbe"), NULL, NULL);
    if (!store) return;
    CFDictionaryRef state = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Service/dev.idroid.en0/IPv4"));
    CFDictionaryRef service = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Service/dev.idroid.en0"));
    CFDictionaryRef global = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Global/IPv4"));
    CFTypeRef rank = service ? CFDictionaryGetValue(service, CFSTR("PrimaryRank")) : NULL;
    CFTypeRef primary = global ? CFDictionaryGetValue(global, CFSTR("PrimaryInterface")) : NULL;
    fprintf(stderr, "NetworkProbe router=%d scoped=%d primary_en0=%d\n",
            state && CFDictionaryContainsKey(state, CFSTR("Router")),
            rank && CFEqual(rank, CFSTR("Scoped")), primary && CFEqual(primary, CFSTR("en0")));
    if (state) CFRelease(state);
    if (service) CFRelease(service);
    if (global) CFRelease(global);
    CFRelease(store);
}

int network_address_ready(void) {
    CFTypeRef store = SCDynamicStoreCreate(NULL, CFSTR("NetworkProbe"), NULL, NULL);
    if (!store) return 0;
    CFDictionaryRef state = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Service/dev.idroid.en0/IPv4"));
    struct ifaddrs *list = NULL;
    int ready = 0;
    if (state && !getifaddrs(&list)) {
        for (struct ifaddrs *i = list; i; i = i->ifa_next) {
            if (!strcmp(i->ifa_name, "en0") && i->ifa_addr && i->ifa_addr->sa_family == AF_INET &&
                matches(state, CFSTR("Addresses"), ((struct sockaddr_in*)i->ifa_addr)->sin_addr)) ready = 1;
        }
        freeifaddrs(list);
    }
    if (state) CFRelease(state);
    CFRelease(store);
    return ready;
}

extern int network_child(const char *, const char *, int);
extern int network_data(const char *, struct in_addr);
int main(int argc, char **argv) {
    if (argc == 5 && !strcmp(argv[1], "child")) return network_child(argv[2], argv[3], atoi(argv[4]));
    if (getenv("NETWORK_PROBE_CONTROL")) {
        if (!freopen("/private/var/tmp/network-results", "w", stderr)) return 1;
        setvbuf(stderr, NULL, _IONBF, 0);
    }
    int route = socket(PF_ROUTE, SOCK_RAW, 0);
    if (route < 0) return 2;
    unsigned events = 0;
    const char* host = getenv("NETWORK_PROBE_ECHO");
    int echoed = !host;
    struct in_addr source = {0};
    int cycle = getenv("NETWORK_PROBE_CYCLE") != NULL;
    int stage = 0;
    for (int attempt = 0; attempt < 30; ++attempt) {
        sleep(1);
        read_routes(route, &events);
        CFTypeRef store = SCDynamicStoreCreate(NULL, CFSTR("NetworkProbe"), NULL, NULL);
        if (!store) continue;
        CFPropertyListRef setup = SCDynamicStoreCopyValue(store, CFSTR("Setup:/Network/Service/dev.idroid.en0/Interface"));
        CFDictionaryRef state = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Service/dev.idroid.en0/IPv4"));
        CFPropertyListRef dns = SCDynamicStoreCopyValue(store, CFSTR("State:/Network/Service/dev.idroid.en0/DNS"));
        struct ifaddrs* list = NULL;
        int address = 0, match = 0;
        if (!getifaddrs(&list)) {
            for (struct ifaddrs* i = list; i; i = i->ifa_next) {
                if (strcmp(i->ifa_name, "en0") || !i->ifa_addr || !i->ifa_netmask || i->ifa_addr->sa_family != AF_INET) continue;
                address = 1;
                source = ((struct sockaddr_in*)i->ifa_addr)->sin_addr;
                match = state && matches(state, CFSTR("Addresses"), ((struct sockaddr_in*)i->ifa_addr)->sin_addr)
                              && matches(state, CFSTR("SubnetMasks"), ((struct sockaddr_in*)i->ifa_netmask)->sin_addr);
            }
            freeifaddrs(list);
        }
        int ready = setup && match && dns;
        fprintf(stderr, "NetworkProbe setup=%d en0=%d ipv4=%d match=%d dns=%d\n",
                !!setup, address, !!state, match, !!dns);
        if (ready && !echoed) echoed = echo_test(host, source);
        if (stage == 0 && ready && echoed && attempt >= 1 && interface_controls() && corewifi_status()) {
            stage = 1;
            events = 0;
            fprintf(stderr, "NetworkProbe online\n");
        }
        else if (stage == 1 && setup && !address && !state && !dns) {
            fprintf(stderr, "NetworkProbe withdrawn\n");
            echoed = !host;
            stage = 2;
        } else if (stage == 2 && ready && events == 63 && echoed && corewifi_status()) {
            fprintf(stderr, "NetworkProbe restored\n");
            stage = 3;
        }
        if (setup) CFRelease(setup);
        if (state) CFRelease(state);
        if (dns) CFRelease(dns);
        CFRelease(store);
        if (stage == (cycle ? 3 : 1)) {
            close(route);
            if (host && !network_data(host, source)) return 1;
            if (getenv("NETWORK_PROBE_CONTROL")) return corewifi_control() ? 0 : 1;
            return 0;
        }
    }
    return 1;
}
