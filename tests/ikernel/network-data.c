// SPDX-License-Identifier: GPL-3.0-or-later
#include <arpa/inet.h>
#include <errno.h>
#include <dns_sd.h>
#include <net/if.h>
#include <poll.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static const char message[] = "androidruntime-en0";
static struct sockaddr_in endpoint(const char *ip, unsigned port) {
    return (struct sockaddr_in){.sin_len = sizeof(struct sockaddr_in), .sin_family = AF_INET,
                                .sin_port = htons(port), .sin_addr.s_addr = inet_addr(ip)};
}

static int readable(int fd, int ms) {
    struct pollfd p = {fd, POLLIN, 0};
    return poll(&p, 1, ms) == 1 && (p.revents & POLLIN);
}

static int tcp_echo(const char *host, struct in_addr local) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in dst = endpoint(host, 45938), source = {0};
    socklen_t len = sizeof source;
    unsigned idx = if_nametoindex("en0");
    struct timeval timeout = {3, 0};
    char reply[sizeof message];
    int ok = fd >= 0 && idx && !setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &idx, sizeof idx) &&
        !setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout) &&
        !connect(fd, (struct sockaddr *)&dst, sizeof dst) &&
        !getsockname(fd, (struct sockaddr *)&source, &len) && source.sin_addr.s_addr == local.s_addr &&
        send(fd, message, sizeof message, 0) == sizeof message && readable(fd, 3000) &&
        recv(fd, reply, sizeof reply, MSG_WAITALL) == sizeof reply && !memcmp(message, reply, sizeof reply);
    fprintf(stderr, "NetworkProbe child=%d tcp=%d errno=%d\n", getpid(), ok, ok ? 0 : errno);
    if (fd >= 0) close(fd);
    return ok;
}

int network_child(const char *host, const char *ip, int ready) {
    struct in_addr local = {inet_addr(ip)};
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in addr = endpoint("0.0.0.0", 45939), source = {0};
    struct ip_mreq group = {{inet_addr("239.255.42.19")}, local};
    socklen_t len = sizeof source;
    char packet[64];
    int ok = fd >= 0 && !bind(fd, (struct sockaddr *)&addr, sizeof addr) &&
        !setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &group, sizeof group) &&
        write(ready, "!", 1) == 1 && readable(fd, 3000) &&
        recvfrom(fd, packet, sizeof packet, 0, (struct sockaddr *)&source, &len) == sizeof message &&
        source.sin_addr.s_addr == local.s_addr && !memcmp(message, packet, sizeof message);
    fprintf(stderr, "NetworkProbe child=%d multicast=%d errno=%d\n", getpid(), ok, ok ? 0 : errno);
    if (fd >= 0) close(fd);
    return tcp_echo(host, local) && ok ? 0 : 1;
}

// Legacy unicast reply to a DNS-SD PTR query from an ephemeral source port.
static int mdns(int fd, const char *host) {
    const unsigned char query[] = {0x45,0x12,0,0,0,1,0,0,0,0,0,0,
        8,'_','r','t','p','r','o','b','e',4,'_','t','c','p',5,'l','o','c','a','l',0,0,12,0,1};
    struct sockaddr_in addr = endpoint("224.0.0.251", 5353), from;
    unsigned char buf[1500], ttl = 255;
    socklen_t len = sizeof from;
    if (setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof ttl)) return 0;
    for (unsigned i = 0; i < 3; i++) {
        if (sendto(fd, query, sizeof query, 0, (struct sockaddr *)&addr, sizeof addr) != sizeof query) return 0;
        if (!readable(fd, 700)) continue;
        ssize_t n = recvfrom(fd, buf, sizeof buf, 0, (struct sockaddr *)&from, &len);
        fprintf(stderr, "NetworkProbe mdns_bytes=%zd peer_match=%d port=%d\n", n, from.sin_addr.s_addr == inet_addr(host), ntohs(from.sin_port));
        if (n > 12 && from.sin_addr.s_addr == inet_addr(host) && from.sin_port == htons(5353) &&
            !memcmp(query, buf, 2) && (buf[2] & 128) && (buf[6] || buf[7]) &&
            memmem(buf, n, "\014RuntimeProbe", 13)) return 1;
    }
    return 0;
}

struct Service { const char *name; int port, seen, resolved; };

static void found(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType err,
                  const char *name, const char *type, const char *domain, void *context) {
    struct Service *services = context;
    for (int i = 0; i < 2; ++i)
        if (!err && (flags & kDNSServiceFlagsAdd) && !strcmp(name, services[i].name)) services[i].seen = 1;
}

static void resolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType err,
                     const char *name, const char *host, uint16_t port, uint16_t len,
                     const unsigned char *txt, void *context) {
    struct Service *s = context;
    s->resolved = !err && host && *host && ntohs(port) == s->port;
}

static int multicast_reply(const char *host, struct in_addr local, int sender) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in addr = endpoint("0.0.0.0", 45940), from = {0};
    struct sockaddr_in dst = endpoint("239.255.42.19", 45939);
    struct ip_mreq group = {{inet_addr("239.255.42.20")}, local};
    socklen_t length = sizeof from;
    char packet[64];
    int joined = fd >= 0 && !bind(fd, (struct sockaddr *)&addr, sizeof addr) &&
        !setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &group, sizeof group);
    int ok = 0;
    for (int i = 0; joined && !ok && i < 12; i++) {
        if (sendto(sender, message, sizeof message, 0, (struct sockaddr *)&dst, sizeof dst) != sizeof message) break;
        ok = readable(fd, 500) &&
             recvfrom(fd, packet, sizeof packet, 0, (struct sockaddr *)&from, &length) == sizeof message &&
             from.sin_addr.s_addr == inet_addr(host) && !memcmp(packet, message, sizeof message);
    }
    if (fd >= 0) close(fd);
    fprintf(stderr, "NetworkProbe reverse_multicast=%d joined=%d\n", ok, joined);
    return ok;
}

static int browse_services(const char *host, struct in_addr local, int sender) {
    DNSServiceRef browse = NULL;
    struct Service services[] = {{"RuntimeHost", 45939}, {"RuntimeProbe", 45938}};
    int err = DNSServiceBrowse(&browse, 0, 0, "_rtprobe._tcp", "local.", found, services);
    if (!err) multicast_reply(host, local, sender);
    for (int i = 0; !err && !(services[0].seen && services[1].seen) && i < 10; i++)
        if (readable(DNSServiceRefSockFD(browse), 1000)) err = DNSServiceProcessResult(browse);
    for (int i = 0; i < 2; ++i) {
        struct Service *s = &services[i];
        DNSServiceRef resolve = NULL;
        if (s->seen) {
            err = DNSServiceResolve(&resolve, 0, 0, s->name, "_rtprobe._tcp", "local.", resolved, s);
            if (!err && readable(DNSServiceRefSockFD(resolve), 2000)) err = DNSServiceProcessResult(resolve);
        }
        if (resolve) DNSServiceRefDeallocate(resolve);
        fprintf(stderr, "NetworkProbe browse=%d resolve=%d error=%d service=%s\n", s->seen, s->resolved, err, s->name);
    }
    if (browse) DNSServiceRefDeallocate(browse);
    return services[0].resolved;
}

extern char **environ;
int network_data(const char *host, struct in_addr local) {
    int sync[2];
    if (pipe(sync)) return 0;
    char ip[INET_ADDRSTRLEN], ready[16], mark;
    inet_ntop(AF_INET, &local, ip, sizeof ip);
    snprintf(ready, sizeof ready, "%d", sync[1]);
    char *args[] = {"/usr/local/bin/network-probe", "child", (char *)host, ip, ready, NULL};
    pid_t child;
    int rc = posix_spawn(&child, args[0], NULL, NULL, args, environ);
    close(sync[1]);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in addr = endpoint("239.255.42.19", 45939);
    int ok = !rc && readable(sync[0], 4000) && read(sync[0], &mark, 1) == 1 &&
        !setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &local, sizeof local) &&
        sendto(fd, message, sizeof message, 0, (struct sockaddr *)&addr, sizeof addr) == sizeof message;
    close(sync[0]);
    int status = -1;
    if (!rc) waitpid(child, &status, 0);
    int host_service = browse_services(host, local, fd);
    int discovered = fd >= 0 && mdns(fd, host);
    if (fd >= 0) close(fd);
    fprintf(stderr, "NetworkProbe parent=%d spawn=%d sent=%d status=%d mdns=%d\n", getpid(), rc, ok, status, discovered);
    return ok && !status && host_service;
}
