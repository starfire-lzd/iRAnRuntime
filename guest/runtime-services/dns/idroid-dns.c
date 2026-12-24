// SPDX-License-Identifier: GPL-3.0-or-later

// iOS's name lookups through Android's resolver, which uses the active network's DNS
// settings, including Private DNS (net.idroid.resolve4). Two ways in:
// - DNS-SD getaddrinfo requests from Network.framework, on com.apple.dnssd.service;
// - DNS queries from mDNSResponder, which answers libc's getaddrinfo (CFHost, C and C++
//   HTTP clients; issue #210). It asks the servers of iOS's DNS configuration, which configd
//   makes from the network services in its store: this daemon publishes en0's (its address
//   and router as the kernel reports them, as IPConfiguration would after DHCP) with this
//   daemon's own server at 127.0.0.1:53 as its DNS server.
#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <strings.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include <xpc/xpc.h>
#include <pthread.h>
#include <stdatomic.h>
#include "service.h"
#include "../../xpc/listener.h"

typedef struct DnsPeer DnsPeer;
static void answer(DnsPeer *client, xpc_object_t request);
static int serve_queries(void);
static void publish_service(void);
static void start_dnssd(void);

enum { kRecheckSeconds = 10 };

static _Atomic int udp_ready, dns_stopping;
static RuntimeXpcListener *dns_listener;
static dispatch_group_t dns_work, dns_sources_done;
static dispatch_queue_t dns_queue;
static dispatch_source_t dns_sources[8];
static size_t dns_source_count;
static pthread_mutex_t dns_lock = PTHREAD_MUTEX_INITIALIZER;
struct ClientSocket { int fd; struct ClientSocket *next; };
static struct ClientSocket *client_sockets;
struct LookupQuery;
struct DnsPeer {
  xpc_connection_t connection;
  atomic_int references;
  int closed;
  pthread_mutex_t lock;
  struct LookupQuery *queries;
  DnsPeer *next;
};
static DnsPeer *dns_peers;

static void peer_release(DnsPeer *peer) {
  if (atomic_fetch_sub(&peer->references, 1) == 1) {
    xpc_release(peer->connection);
    pthread_mutex_destroy(&peer->lock);
    free(peer);
  }
}

static void track_source(dispatch_source_t source, int fd) {
  dns_sources[dns_source_count++] = source;
  dispatch_group_enter(dns_sources_done);
  dispatch_source_set_cancel_handler(source, ^{
    if (fd >= 0) close(fd);
    dispatch_group_leave(dns_sources_done);
  });
}

static void start_udp(void) {
  if (!atomic_load(&dns_stopping) && !atomic_load(&udp_ready) && serve_queries()) atomic_store(&udp_ready, 1);
}

static void *dns_peer_open(xpc_connection_t connection, void *context) {
  (void)context;
  if (atomic_load(&dns_stopping)) return NULL;
  DnsPeer *client = calloc(1, sizeof *client);
  if (!client) return NULL;
  client->connection = xpc_retain(connection);
  atomic_init(&client->references, 1);
  pthread_mutex_init(&client->lock, NULL);
  pthread_mutex_lock(&dns_lock);
  client->next = dns_peers;
  dns_peers = client;
  pthread_mutex_unlock(&dns_lock);
  return client;
}

static void dns_peer_message(void *context, xpc_object_t request) { answer(context, request); }

static void dns_peer_close(void *context) {
  DnsPeer *client = context;
  pthread_mutex_lock(&client->lock);
  client->closed = 1;
  pthread_mutex_unlock(&client->lock);
  pthread_mutex_lock(&dns_lock);
  DnsPeer **position = &dns_peers;
  while (*position && *position != client) position = &(*position)->next;
  if (*position) *position = client->next;
  pthread_mutex_unlock(&dns_lock);
  peer_release(client);
}

int runtime_dns_start(void) {
  if (dns_listener) return 0;
  atomic_store(&dns_stopping, 0);
  atomic_store(&udp_ready, 0);
  dns_work = dispatch_group_create();
  dns_sources_done = dispatch_group_create();
  dns_queue = dispatch_queue_create("dev.iosruntime.dns.io", DISPATCH_QUEUE_SERIAL);
  start_udp();
  dispatch_source_t retry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dns_queue);
  track_source(retry, -1);
  dispatch_source_set_event_handler(retry, ^{ start_udp(); });
  dispatch_source_set_timer(retry, dispatch_time(DISPATCH_TIME_NOW, kRecheckSeconds * NSEC_PER_SEC),
                            kRecheckSeconds * NSEC_PER_SEC, NSEC_PER_SEC);
  dispatch_resume(retry);
  publish_service();
  start_dnssd();
  const RuntimeXpcCallbacks callbacks = {dns_peer_open, dns_peer_message, dns_peer_close};
  int error = 0;
  dns_listener = runtime_xpc_listener_start("com.apple.dnssd.service", "dev.iosruntime.dns.xpc", &callbacks, NULL, &error);
  if (!dns_listener) { runtime_dns_stop(); return error; }
  return 0;
}

void runtime_dns_stop(void) {
  if (!dns_work) return;
  atomic_store(&dns_stopping, 1);
  if (dns_listener) { runtime_xpc_listener_stop(dns_listener); dns_listener = NULL; }
  pthread_mutex_lock(&dns_lock);
  for (DnsPeer *peer = dns_peers; peer; peer = peer->next) {
    pthread_mutex_lock(&peer->lock);
    peer->closed = 1;
    pthread_mutex_unlock(&peer->lock);
    xpc_connection_cancel(peer->connection);
  }
  for (struct ClientSocket *client = client_sockets; client; client = client->next) shutdown(client->fd, SHUT_RDWR);
  pthread_mutex_unlock(&dns_lock);
  if (dns_queue) dispatch_sync(dns_queue, ^{});
  for (size_t i = 0; i < dns_source_count; ++i) dispatch_source_cancel(dns_sources[i]);
  if (dns_sources_done) dispatch_group_wait(dns_sources_done, DISPATCH_TIME_FOREVER);
  if (dns_work) dispatch_group_wait(dns_work, DISPATCH_TIME_FOREVER);
  for (size_t i = 0; i < dns_source_count; ++i) dispatch_release(dns_sources[i]);
  dns_source_count = 0;
  unlink("/var/run/mDNSResponder");
  if (dns_queue) { dispatch_release(dns_queue); dns_queue = NULL; }
  if (dns_work) { dispatch_release(dns_work); dns_work = NULL; }
  if (dns_sources_done) { dispatch_release(dns_sources_done); dns_sources_done = NULL; }
  atomic_store(&udp_ready, 0);
}

#ifndef RUNTIME_BUILTIN_SERVICE
int main(void) {
  signal(SIGPIPE, SIG_IGN);
  int error = runtime_dns_start();
  if (error) return error;
  dispatch_main();
}
#endif

static void add_record(xpc_object_t results, const char* name, int type, const void* addr) {
  xpc_object_t rr = xpc_dictionary_create(NULL, NULL, 0);
  xpc_dictionary_set_uint64(rr, "flags", 2);
  xpc_dictionary_set_uint64(rr, "rclass", 1);
  xpc_dictionary_set_uint64(rr, "interface_index", 0);
  xpc_dictionary_set_int64(rr, "error", addr ? 0 : -65554);
  xpc_dictionary_set_data(rr, "rdata", addr ? addr : "", addr ? 4 : 0);
  xpc_dictionary_set_uint64(rr, "rtype", type);
  xpc_dictionary_set_string(rr, "rname", name);
  xpc_dictionary_set_uint64(rr, "rprotocol", 1);
  xpc_array_append_value(results, rr);
  xpc_release(rr);
}

struct LookupQuery {
  char host[256];
  char name[256];
  size_t host_len;
  uint64_t req_id;
  int want_svcb;
  atomic_int canceled;
  struct LookupQuery *next;
};

static void answer(DnsPeer *client, xpc_object_t request) {
  xpc_connection_t peer = client->connection;
  const char* command = xpc_dictionary_get_string(request, "command");
  xpc_object_t params = xpc_dictionary_get_value(request, "params");
  const char* host = params && xpc_get_type(params) == XPC_TYPE_DICTIONARY ?
      xpc_dictionary_get_string(params, "hostname") : NULL;
  size_t host_len = host ? strlen(host) : 0;
  int lookup = command && !strcmp(command, "getaddrinfo") && host_len && host_len <= 254;
  xpc_object_t reply = xpc_dictionary_create_reply(request);
  if (reply) {
    xpc_dictionary_set_int64(reply, "error", lookup || (command && !strcmp(command, "stop")) ? 0 : -65544);
    xpc_connection_send_message(peer, reply);
    xpc_release(reply);
  }
  if (command && !strcmp(command, "stop")) {
    uint64_t identifier = xpc_dictionary_get_uint64(request, "id");
    pthread_mutex_lock(&client->lock);
    for (struct LookupQuery *q = client->queries; q; q = q->next)
      if (q->req_id == identifier) atomic_store(&q->canceled, 1);
    pthread_mutex_unlock(&client->lock);
  }
  if (!lookup || atomic_load(&dns_stopping)) return;
  // Run the blocking Android resolver query concurrently so one slow lookup does not
  // head-of-line block other DNS requests on the same XPC connection.
  struct LookupQuery *q = calloc(1, sizeof *q);
  if (!q) return;
  atomic_init(&q->canceled, 0);
  memcpy(q->host, host, host_len + 1);
  snprintf(q->name, sizeof q->name, "%s%s", q->host, q->host[host_len - 1] == '.' ? "" : ".");
  q->host_len = host_len;
  q->req_id = xpc_dictionary_get_uint64(request, "id");
  q->want_svcb = xpc_dictionary_get_value(params, "service_scheme") != NULL;
  pthread_mutex_lock(&client->lock);
  if (client->closed) { pthread_mutex_unlock(&client->lock); free(q); return; }
  q->next = client->queries;
  client->queries = q;
  atomic_fetch_add(&client->references, 1);
  dispatch_group_async(dns_work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    uint32_t addresses[16] = {0};
    size_t len = sizeof addresses;
    if (sysctlbyname("net.idroid.resolve4", addresses, &len, (void*)q->host, q->host_len) || len < 4)
      len = 0;
    xpc_object_t results = xpc_array_create(NULL, 0);
    if (q->want_svcb) add_record(results, q->name, 65, NULL);
    add_record(results, q->name, 28, NULL);
    if (!len) add_record(results, q->name, 1, NULL);
    for (size_t i = 0; i < len / 4; ++i) add_record(results, q->name, 1, &addresses[i]);
    xpc_object_t event = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(event, "id", q->req_id);
    xpc_dictionary_set_value(event, "results", results);
    pthread_mutex_lock(&client->lock);
    if (!client->closed && !atomic_load(&dns_stopping) && !atomic_load(&q->canceled))
      xpc_connection_send_message(peer, event);
    struct LookupQuery **position = &client->queries;
    while (*position && *position != q) position = &(*position)->next;
    if (*position) *position = q->next;
    pthread_mutex_unlock(&client->lock);
    xpc_release(results);
    xpc_release(event);
    free(q);
    peer_release(client);
  });
  pthread_mutex_unlock(&client->lock);
}

// DNS queries (RFC 1035) on 127.0.0.1:53, for mDNSResponder: an A question is answered from
// Android's resolver, any other with no records (IPv4 only, as Network.framework's answers).
// The kernel keeps the port to iDroid (a local socket in the app's own directory).
enum { kDnsHeader = 12, kDnsMax = 512, kDnsTtl = 60 };

struct Query {
  int fd;
  struct sockaddr_storage from;
  socklen_t from_len;
  size_t len;
  uint8_t packet[kDnsMax + 1];  // distinguish an oversized datagram from an exact fit
};

static void reply(struct Query* q) {
  const uint8_t* p = q->packet;
  uint8_t out[kDnsMax];
  // The question: one, its name in labels (never compressed in a question).
  int rcode = 0, qend = 0, count = 0;
  char name[256];  // as Android's resolver takes it: absolute, with its last dot
  size_t at = kDnsHeader, name_len = 0;
  if (q->len < kDnsHeader || (p[2] & 0x80)) return;  // not a query
  if ((p[2] & 0x78) || p[4] || p[5] != 1) rcode = (p[2] & 0x78) ? 4 : 1;  // NOTIMP / FORMERR
  while (!rcode && at < q->len && p[at]) {
    size_t label = p[at++];
    if (label > 63 || at + label > q->len || at + label - kDnsHeader > 254) {
      rcode = 1;
      break;
    }
    // Preserve label boundaries in the dotted C string and pass only bytes
    // that Android's dnsproxyd command parser will leave alone.
    for (size_t i = 0; i < label; ++i) {
      uint8_t c = p[at + i];
      if (c <= ' ' || c == '.' || c == '"' || c == '\\') { rcode = 1; break; }
    }
    if (rcode) break;
    if (name_len) name[name_len++] = '.';
    memcpy(name + name_len, p + at, label);
    name_len += label;
    at += label;
  }
  if (!rcode && at + 5 > q->len) rcode = 1;
  if (!rcode && name_len) name[name_len++] = '.';  // the root label: no search domains
  if (!rcode) qend = (int)(at + 5);
  memcpy(out, p, rcode ? kDnsHeader : (size_t)qend);
  out[2] = 0x80 | (p[2] & 0x79);  // a response, the query's opcode and RD
  out[3] = 0x80 | rcode;          // RA
  out[4] = 0;
  out[5] = rcode ? 0 : 1;
  memset(out + 6, 0, 6);
  size_t len = rcode ? kDnsHeader : (size_t)qend;
  uint16_t type = rcode ? 0 : (uint16_t)(p[at + 1] << 8 | p[at + 2]);
  uint16_t qclass = rcode ? 0 : (uint16_t)(p[at + 3] << 8 | p[at + 4]);
  if (!rcode && type == 1 && qclass == 1 && name_len) {
    uint32_t addresses[16];
    size_t size = sizeof addresses;
    name[name_len] = 0;
    if (sysctlbyname("net.idroid.resolve4", addresses, &size, name, name_len)) size = 0;
    for (size_t i = 0; i < size / 4 && len + 16 <= sizeof out; ++i, ++count) {
      // The name is the question's (a pointer to offset 12), class IN, a minute.
      const uint8_t rr[12] = {0xc0, kDnsHeader, 0, 1, 0, 1, 0, 0, 0, kDnsTtl, 0, 4};
      memcpy(out + len, rr, sizeof rr);
      memcpy(out + len + sizeof rr, &addresses[i], 4);
      len += 16;
    }
  }
  out[7] = (uint8_t)count;
  pthread_mutex_lock(&dns_lock);
  if (!atomic_load(&dns_stopping)) sendto(q->fd, out, len, 0, (struct sockaddr*)&q->from, q->from_len);
  pthread_mutex_unlock(&dns_lock);
}

// 1 where the server is listening.
static int serve_queries(void) {
  int fd = socket(AF_INET, SOCK_DGRAM, 0);
  struct sockaddr_in addr = {.sin_len = sizeof addr, .sin_family = AF_INET, .sin_port = htons(53),
                             .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  if (fd < 0 || bind(fd, (struct sockaddr*)&addr, sizeof addr) != 0) {
    fprintf(stderr, "idroid-dns: no server at 127.0.0.1:53: %s\n", strerror(errno));
    if (fd >= 0) close(fd);
    return 0;
  }
  int flags = fcntl(fd, F_GETFL);
  if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
    fprintf(stderr, "idroid-dns: cannot make UDP socket nonblocking: %s\n", strerror(errno));
    close(fd);
    return 0;
  }
  dispatch_source_t source =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dns_queue);
  track_source(source, fd);
  dispatch_source_set_event_handler(source, ^{
    while (!atomic_load(&dns_stopping)) {
      struct Query* q = malloc(sizeof *q);
      if (!q) return;
      q->fd = fd;
      q->from_len = sizeof q->from;
      ssize_t n = recvfrom(fd, q->packet, sizeof q->packet, 0, (struct sockaddr*)&q->from, &q->from_len);
      if (n <= 0 || n > kDnsMax) {
        int error = errno;
        free(q);
        if (n >= 0 || error == EINTR) continue;
        return;
      }
      q->len = (size_t)n;
      // Android's resolver blocks: each query on its own, as the DNS-SD requests are.
      dispatch_group_async(dns_work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        reply(q);
        free(q);
      });
    }
  });
  dispatch_resume(source);
  return 1;
}

// Publish en0's address, router, service rank and DNS together on route changes.
// Periodic reconciliation restores the service after a configd restart.
//
// The iOS SDK marks configd's store unavailable (it is the system's own interface there) and
// has no <net/route.h>, so the store's functions, its key and property names, and the routing
// messages' layout are declared here: the names as SystemConfiguration exports them and its
// schema spells them, the layout as Darwin's routing sysctl writes it (struct rt_msghdr in
// XNU's bsd/net/route.h).
typedef const struct __SCDynamicStore* SCDynamicStoreRef;
extern SCDynamicStoreRef store_create(CFAllocatorRef, CFStringRef, void*, void*) __asm__("_SCDynamicStoreCreate");
extern Boolean store_set(SCDynamicStoreRef, CFDictionaryRef, CFArrayRef, CFArrayRef)
    __asm__("_SCDynamicStoreSetMultiple");
extern CFPropertyListRef store_copy(SCDynamicStoreRef, CFStringRef) __asm__("_SCDynamicStoreCopyValue");
extern int sc_error(void) __asm__("_SCError");
extern const char* sc_error_string(int) __asm__("_SCErrorString");
extern int necp_open(int flags) __asm__("_necp_open");
extern int necp_client_action(int necp_fd, uint32_t action, uint8_t* client_id,
                              size_t client_id_len, uint8_t* buffer, size_t buffer_size)
    __asm__("_necp_client_action");

#define SERVICE_STATE "State:/Network/Service/dev.idroid.en0"
#define SERVICE_KEY SERVICE_STATE "/"

enum { kNetRtFlags = 2, kRtfGateway = 0x2, kRtfIfscope = 0x1000000, kRtaxDst = 0, kRtaxGateway = 1, kRtaxMax = 8 };
struct RouteMessage {
  uint16_t msglen;
  uint8_t version, type;
  uint16_t index;
  int32_t flags, addrs, pid, seq, error, use;
  uint32_t inits;
  uint32_t metrics[14];
};
_Static_assert(sizeof(struct RouteMessage) == 92, "struct rt_msghdr");

struct Lease {
  struct in_addr addr, mask, router;
  int scoped;
};

struct DnsServers {
  size_t count;
  struct in_addr addrs[2];  // up to 2 host IPv4 resolvers + 127.0.0.1 fallback (BSD MAXNS = 3)
};

static void read_host_dns4(struct DnsServers* out) {
  memset(out, 0, sizeof *out);
  uint32_t raw[4] = {0, 0, 0, 0};
  size_t len = sizeof raw;
  if (sysctlbyname("net.idroid.dns4", raw, &len, NULL, 0) != 0) return;
  size_t total = len / sizeof(uint32_t);
  for (size_t i = 0; i < total && out->count < 2; ++i) {
    uint32_t h = ntohl(raw[i]);
    if (h == 0 || (h >> 24) == 127) continue;
    out->addrs[out->count++].s_addr = raw[i];
  }
}

// 1 for a complete lease, 0 for no service. A failed snapshot (-1) must not
// withdraw the working resolver while a link change is still being observed.
static int read_lease(struct Lease* lease) {
  memset(lease, 0, sizeof *lease);
  struct ifaddrs* list = NULL;
  if (getifaddrs(&list) != 0) return -1;
  for (struct ifaddrs* i = list; i; i = i->ifa_next) {
    if (strcmp(i->ifa_name, "en0") || !i->ifa_addr || i->ifa_addr->sa_family != AF_INET) continue;
    lease->addr = ((struct sockaddr_in*)i->ifa_addr)->sin_addr;
    if (i->ifa_netmask) lease->mask = ((struct sockaddr_in*)i->ifa_netmask)->sin_addr;
    break;
  }
  freeifaddrs(list);
  if (!lease->addr.s_addr) return 0;
  unsigned index = if_nametoindex("en0");
  int mib[6] = {CTL_NET, PF_ROUTE, 0, AF_INET, kNetRtFlags, kRtfGateway};
  size_t size = 0;
  if (!index || sysctl(mib, 6, NULL, &size, NULL, 0) != 0) return -1;
  if (!size) return 1;
  char* table = malloc(size);
  if (!table || sysctl(mib, 6, table, &size, NULL, 0) != 0) {
    free(table);
    return -1;
  }
  // Each message: its header, then its addresses in RTA_ bit order, each rounded up to 4 bytes.
  for (char* at = table; at + sizeof(struct RouteMessage) <= table + size;) {
    struct RouteMessage* rtm = (struct RouteMessage*)at;
    if (rtm->msglen < sizeof *rtm || at + rtm->msglen > table + size) break;
    char* end = at + rtm->msglen;
    struct sockaddr* found[kRtaxMax] = {0};
    char* sa = (char*)(rtm + 1);
    for (int bit = 0; bit < kRtaxMax && sa + 2 <= end; ++bit) {
      if (!(rtm->addrs & (1 << bit))) continue;
      size_t sa_len = (uint8_t)sa[0];
      if (sa + (sa_len ? sa_len : 4) > end) break;
      found[bit] = (struct sockaddr*)sa;
      sa += sa_len ? ((sa_len + 3) & ~(size_t)3) : 4;
    }
    struct sockaddr* dst = found[kRtaxDst];
    struct sockaddr* gw = found[kRtaxGateway];
    if (rtm->index == index && dst && dst->sa_family == AF_INET && dst->sa_len >= 8 && gw &&
        gw->sa_family == AF_INET && gw->sa_len >= 8 && !((struct sockaddr_in*)dst)->sin_addr.s_addr) {
      lease->scoped = !!(rtm->flags & kRtfIfscope);
      lease->router = ((struct sockaddr_in*)gw)->sin_addr;
      break;
    }
    at = end;
  }
  free(table);
  return 1;
}

static CFArrayRef one_address(struct in_addr addr) {
  char text[INET_ADDRSTRLEN];
  inet_ntop(AF_INET, &addr, text, sizeof text);
  CFStringRef s = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
  CFArrayRef array = CFArrayCreate(NULL, (const void**)&s, 1, &kCFTypeArrayCallBacks);
  CFRelease(s);
  return array;
}

static CFArrayRef server_addresses(const struct DnsServers* dns) {
  CFStringRef items[3] = {NULL, NULL, NULL};
  CFIndex count = 0;
  char text[INET_ADDRSTRLEN];
  if (dns) {
    for (size_t i = 0; i < dns->count && i < 2; ++i) {
      if (inet_ntop(AF_INET, &dns->addrs[i], text, sizeof text)) {
        CFStringRef s = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
        if (s) items[count++] = s;
      }
    }
  }
  CFStringRef lo = CFStringCreateWithCString(NULL, "127.0.0.1", kCFStringEncodingUTF8);
  if (lo) items[count++] = lo;
  CFArrayRef array = CFArrayCreate(NULL, (const void**)items, count, &kCFTypeArrayCallBacks);
  for (CFIndex i = 0; i < count; ++i) CFRelease(items[i]);
  return array;
}

static CFDictionaryRef dictionary(const void** keys, const void** values, CFIndex count) {
  return CFDictionaryCreate(NULL, keys, values, count, &kCFTypeDictionaryKeyCallBacks,
                            &kCFTypeDictionaryValueCallBacks);
}

// Sets en0's service (lease) or takes it away (NULL); 1 where the store took the change.
static int publish(SCDynamicStoreRef store, const struct Lease* lease, const struct DnsServers* dns_list) {
  CFStringRef ipv4_key = CFSTR(SERVICE_KEY "IPv4"), dns_key = CFSTR(SERVICE_KEY "DNS");
  CFStringRef service = CFSTR(SERVICE_STATE);
  Boolean done;
  if (!lease) {
    const void* keys[] = {service, ipv4_key, dns_key};
    CFArrayRef gone = CFArrayCreate(NULL, keys, 3, &kCFTypeArrayCallBacks);
    done = store_set(store, NULL, gone, NULL);
    CFRelease(gone);
  } else {
    CFArrayRef addresses = one_address(lease->addr), masks = one_address(lease->mask),
               router = one_address(lease->router), servers = server_addresses(dns_list);
    const void* ipv4_keys[] = {CFSTR("Addresses"), CFSTR("SubnetMasks"), CFSTR("InterfaceName"), CFSTR("Router")};
    const void* ipv4_values[] = {addresses, masks, CFSTR("en0"), CFArrayGetValueAtIndex(router, 0)};
    // Direct links have no router for IPMonitor to elect as primary. Ask
    // configd for a supplemental resolver matching the root domain instead.
    const void* root = CFSTR("");
    CFArrayRef domains = CFArrayCreate(NULL, &root, 1, &kCFTypeArrayCallBacks);
    const void* dns_keys[] = {CFSTR("ServerAddresses"), CFSTR("SupplementalMatchDomains")};
    const void* dns_values[] = {servers, domains};
    CFDictionaryRef ipv4 = dictionary(ipv4_keys, ipv4_values, lease->router.s_addr ? 4 : 3);
    CFDictionaryRef dns = dictionary(dns_keys, dns_values, lease->router.s_addr ? 1 : 2);
    CFRelease(domains);
    // Keep the DHCP router visible to wifid without electing a local-only Network.
    const void* rank_key = CFSTR("PrimaryRank");
    const void* rank_value = CFSTR("Scoped");
    CFDictionaryRef options = dictionary(&rank_key, &rank_value, lease->scoped);
    const void* keys[] = {service, ipv4_key, dns_key};
    const void* values[] = {options, ipv4, dns};
    int ready = udp_ready;
    CFDictionaryRef both = dictionary(keys, values, ready ? 3 : 2);
    CFArrayRef stale = ready ? NULL : CFArrayCreate(NULL, keys + 2, 1, &kCFTypeArrayCallBacks);
    done = store_set(store, both, stale, NULL);
    if (stale) CFRelease(stale);
    CFRelease(both);
    CFRelease(options);
    CFRelease(dns);
    CFRelease(ipv4);
    CFRelease(servers);
    CFRelease(router);
    CFRelease(masks);
    CFRelease(addresses);
  }
  if (!done) fprintf(stderr, "idroid-dns: cannot publish en0's service: %s\n", sc_error_string(sc_error()));
  return done;
}

// Whether the store still has en0's service with the expected DNS ServerAddresses.
static int still_published(SCDynamicStoreRef store, const struct DnsServers* dns_list) {
  CFPropertyListRef dns = store_copy(store, CFSTR(SERVICE_KEY "DNS"));
  if (!udp_ready) {
    if (dns) { CFRelease(dns); return 0; }
    CFPropertyListRef address = store_copy(store, CFSTR(SERVICE_KEY "IPv4"));
    if (!address) return 0;
    CFRelease(address);
    return 1;
  }
  if (!dns) return 0;
  int ok = 0;
  if (CFGetTypeID(dns) == CFDictionaryGetTypeID()) {
    CFArrayRef arr = (CFArrayRef)CFDictionaryGetValue((CFDictionaryRef)dns, CFSTR("ServerAddresses"));
    CFIndex want_n = (CFIndex)(dns_list ? dns_list->count : 0) + 1;
    if (arr && CFGetTypeID(arr) == CFArrayGetTypeID() && CFArrayGetCount(arr) == want_n) {
      CFTypeRef last = CFArrayGetValueAtIndex(arr, want_n - 1);
      if (last && CFEqual(last, CFSTR("127.0.0.1"))) {
        ok = 1;
        for (size_t i = 0; dns_list && i < dns_list->count; ++i) {
          char text[INET_ADDRSTRLEN];
          if (!inet_ntop(AF_INET, &dns_list->addrs[i], text, sizeof text)) { ok = 0; break; }
          CFStringRef want = CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
          if (!want) { ok = 0; break; }
          CFTypeRef got = CFArrayGetValueAtIndex(arr, (CFIndex)i);
          if (!got || !CFEqual(got, want)) ok = 0;
          CFRelease(want);
          if (!ok) break;
        }
      }
    }
  }
  CFRelease(dns);
  if (!ok) return 0;
  CFPropertyListRef ipv4 = store_copy(store, CFSTR(SERVICE_KEY "IPv4"));
  if (!ipv4) return 0;
  CFRelease(ipv4);
  return 1;
}

static void publish_service(void) {
  dispatch_queue_t queue = dispatch_queue_create("dev.idroid.dns.service", NULL);
  // The session is the queue's: one that failed (configd gone, or back without it) is let go,
  // and the next look opens another and publishes again.
  __block SCDynamicStoreRef store = NULL;
  __block struct Lease last;
  __block struct DnsServers last_dns;
  memset(&last, 0, sizeof last);
  memset(&last_dns, 0, sizeof last_dns);
  __block int have = -1;  // what the store has: -1 unknown, 0 nothing, 1 the lease in last
  void (^sync_now)(void) = ^{
    if (atomic_load(&dns_stopping)) return;
    if (!store && !(store = store_create(NULL, CFSTR("dev.idroid.dns"), NULL, NULL))) {
      fprintf(stderr, "idroid-dns: no configd store: %s\n", sc_error_string(sc_error()));
      return;
    }
    struct Lease now;
    int up = read_lease(&now);
    if (up < 0) return;
    struct DnsServers dns;
    memset(&dns, 0, sizeof dns);
    if (up) read_host_dns4(&dns);
    if (up == have &&
        (!up || (!memcmp(&now, &last, sizeof now) && !memcmp(&dns, &last_dns, sizeof dns) &&
                 still_published(store, &dns)))) {
      return;
    }
    // Remembered only once the store has it, so a refused change is made again next time.
    if (!publish(store, up ? &now : NULL, &dns)) {
      CFRelease(store);
      store = NULL;
      have = -1;
      return;
    }
    last = now;
    last_dns = dns;
    have = up;
  };

  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  dns_sources[dns_source_count++] = timer;
  dispatch_group_enter(dns_sources_done);
  dispatch_source_set_cancel_handler(timer, ^{
    if (store) { publish(store, NULL, NULL); CFRelease(store); store = NULL; }
    dispatch_group_leave(dns_sources_done);
  });
  dispatch_source_set_event_handler(timer, sync_now);
  dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), kRecheckSeconds * NSEC_PER_SEC,
                            NSEC_PER_SEC);
  dispatch_resume(timer);

  // A local-only Wi-Fi lease can change while the default NECP path remains unchanged.
  int route_fd = socket(PF_ROUTE, SOCK_RAW, 0);
  if (route_fd >= 0) {
    dispatch_source_t routes =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)route_fd, 0, queue);
    if (routes) {
      track_source(routes, route_fd);
      dispatch_source_set_event_handler(routes, ^{
        uint8_t message[512];
        while (recv(route_fd, message, sizeof message, MSG_DONTWAIT) > 0) {}
        sync_now();
      });
      dispatch_resume(routes);
    } else {
      close(route_fd);
    }
  }

  // DNS-only changes do not produce routing messages.
  int necp_fd = necp_open(0);
  if (necp_fd >= 0) {
    static uint8_t client_id[16];
    uint8_t dummy = 0;
    if (necp_client_action(necp_fd, 1 /* ADD */, client_id, sizeof client_id, &dummy, 1) == 0) {
      dispatch_source_t necp_src =
          dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)necp_fd, 0, queue);
      if (necp_src) {
        track_source(necp_src, necp_fd);
        dispatch_source_set_event_handler(necp_src, ^{
          uint8_t buf[128];
          while (necp_client_action(necp_fd, 16 /* COPY_UPDATED_RESULT */, client_id,
                                    sizeof client_id, buf, sizeof buf) > 0) {
          }
          sync_now();
        });
        dispatch_resume(necp_src);
      } else {
        close(necp_fd);
      }
    } else {
      close(necp_fd);
    }
  }
  dispatch_release(queue);
}


// DNS-SD client IPC on /var/run/mDNSResponder. libc's getaddrinfo and
// Network.framework's DNSServiceBrowse/Resolve talk to mDNSResponder over this
// socket; ikernel owns the host-discovered Bonjour table (net.idroid.mdns) and
// IPv4 resolver (net.idroid.resolve4), so answer the small request subset they use.
enum {
  kIpcHeader = 28,
  kBrowseRequest = 6,
  kResolveRequest = 7,
  kQueryRequest = 8,
  kAddrinfoRequest = 15,
  kGetPidRequest = 17,
  kCancelRequest = 63,
  kBrowseReply = 66,
  kResolveReply = 67,
  kQueryReply = 68,
  kAddrinfoReply = 72,
  kErrorNoSuchRecord = -65554,
  kAddFlag = 2,
};

typedef struct __attribute__((packed)) {
  char host[128];
  char name[64];
  char type[48];
  uint32_t ipv4;
  uint16_t port;
  uint16_t reserved;
} NsdEntry;
_Static_assert(sizeof(NsdEntry) == 248, "DiscoveryEntry layout");

static uint32_t be32(const uint8_t* p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}
static uint16_t be16(const uint8_t* p) { return (uint16_t)(p[0] << 8 | p[1]); }
static void put32(uint8_t* p, uint32_t v) {
  p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}
static void put16(uint8_t* p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }

static int write_all(int fd, const void* data, size_t len) {
  const uint8_t* p = data;
  while (len) {
    ssize_t n = send(fd, p, len, 0);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      return -1;
    }
    p += n;
    len -= (size_t)n;
  }
  return 0;
}

static void ipc_error(int fd, int32_t error) {
  uint8_t out[4];
  put32(out, (uint32_t)error);
  write_all(fd, out, sizeof out);
}

static void ipc_reply(int fd, const uint8_t* request, uint32_t op, const uint8_t* body, size_t len) {
  uint8_t out[kIpcHeader + 1024];
  if (len > sizeof out - kIpcHeader) return;
  put32(out, 1);
  put32(out + 4, (uint32_t)len);
  put32(out + 8, 0);
  put32(out + 12, op);
  memcpy(out + 16, request + 16, 8);
  put32(out + 24, 0);
  memcpy(out + kIpcHeader, body, len);
  write_all(fd, out, kIpcHeader + len);
}

static int resolve_ipv4(const char* host, uint32_t* out) {
  size_t len = 4;
  *out = 0;
  if (sysctlbyname("net.idroid.resolve4", out, &len, (void*)host, strlen(host)) || len < 4) return 0;
  return *out != 0;
}

static void browse_service(const char* type, char action) {
  size_t n = strlen(type);
  while (n && type[n - 1] == '.') --n;
  if (!n || n > 32) return;
  char request[33] = {action};
  memcpy(request + 1, type, n);
  if (sysctlbyname("net.idroid.mdns", NULL, NULL, request, n + 1))
    fprintf(stderr, "idroid-dns: browse %c failed: %d\n", action, errno);
}

static size_t load_discovery(NsdEntry* out, size_t max) {
  size_t len = max * sizeof(NsdEntry);
  memset(out, 0, len);
  if (sysctlbyname("net.idroid.mdns", out, &len, NULL, 0) || len < sizeof(NsdEntry)) return 0;
  size_t count = len / sizeof(NsdEntry);
  if (count > max) count = max;
  for (size_t i = 0; i < count; ++i) {
    out[i].host[sizeof out[i].host - 1] = 0;
    out[i].name[sizeof out[i].name - 1] = 0;
    out[i].type[sizeof out[i].type - 1] = 0;
    char* host = out[i].host;
    while (*host == '/') ++host;
    if (host != out[i].host) memmove(out[i].host, host, strlen(host) + 1);
    size_t nl = strlen(out[i].name);
    while (nl && out[i].name[nl - 1] == '.') out[i].name[--nl] = 0;
    char* type = out[i].type;
    while (*type == '.') ++type;
    if (type != out[i].type) memmove(out[i].type, type, strlen(type) + 1);
  }
  return count;
}

static int same_type(const char* a, const char* b) {
  while (*a == '.') ++a;
  while (*b == '.') ++b;
  size_t al = strlen(a), bl = strlen(b);
  while (al && a[al - 1] == '.') --al;
  while (bl && b[bl - 1] == '.') --bl;
  return al == bl && !strncasecmp(a, b, al);
}

static const uint8_t* read_string(const uint8_t* p, const uint8_t* end, char* out, size_t cap) {
  const uint8_t* nul = p ? memchr(p, 0, (size_t)(end - p)) : NULL;
  if (!nul) return NULL;
  size_t n = (size_t)(nul - p);
  if (n >= cap) n = cap - 1;
  memcpy(out, p, n);
  out[n] = 0;
  return nul + 1;
}

static void reply_cbh(int fd, const uint8_t* request, uint32_t op, uint32_t flags, uint32_t err,
                      const uint8_t* payload, size_t payload_len) {
  uint8_t body[1024];
  if (12 + payload_len > sizeof body) return;
  put32(body, flags);
  put32(body + 4, 0);
  put32(body + 8, err);
  if (payload_len) memcpy(body + 12, payload, payload_len);
  ipc_reply(fd, request, op, body, 12 + payload_len);
}

typedef struct {
  uint8_t header[24];
  char regtype[128];
  char domain[64];
  char sent[64][128];
  size_t sent_count;
} BrowseSubscription;

typedef struct {
  BrowseSubscription subs[4];
  int sub_count;
} DnssdClientState;

static int browse_entry_reply(int fd, const uint8_t* header, const NsdEntry* entry, uint32_t flags) {
  uint8_t payload[900];
  char rname[64];
  snprintf(rname, sizeof rname, "%s", entry->name);
  size_t rnl = strlen(rname);
  while (rnl && rname[rnl - 1] == '.') rname[--rnl] = 0;
  char type[64];
  snprintf(type, sizeof type, "%s", entry->type);
  size_t nl = strlen(type);
  while (nl && type[nl - 1] == '.') type[--nl] = 0;
  if (nl && type[0] != '_') {
    // keep the original single leading underscore form
  }
  char replytype[80];
  snprintf(replytype, sizeof replytype, "%s.", type);
  const char* dom = "local.";
  size_t n = strlen(rname) + 1;
  size_t t = strlen(replytype) + 1;
  size_t d = strlen(dom) + 1;
  if (n + t + d > sizeof payload) return -1;
  memcpy(payload, rname, n);
  memcpy(payload + n, replytype, t);
  memcpy(payload + n + t, dom, d);
  uint8_t req[28] = {0};
  memcpy(req, header, 24);
  reply_cbh(fd, req, kBrowseReply, flags, 0, payload, n + t + d);
  return 0;
}

static int browse_name_seen(const BrowseSubscription* sub, const char* name) {
  for (size_t i = 0; i < sub->sent_count; ++i)
    if (!strcasecmp(sub->sent[i], name)) return 1;
  return 0;
}

static void poll_browse_updates(int fd, DnssdClientState* state) {
  if (!state || state->sub_count <= 0) return;
  NsdEntry entries[64];
  size_t count = load_discovery(entries, 64);
  for (int s = 0; s < state->sub_count; ++s) {
    BrowseSubscription* sub = &state->subs[s];
    for (size_t j = 0; j < sub->sent_count;) {
      size_t i = 0;
      while (i < count && !(same_type(entries[i].type, sub->regtype) &&
                            !strcasecmp(entries[i].name, sub->sent[j]))) ++i;
      if (i < count) { ++j; continue; }
      NsdEntry lost = {0};
      snprintf(lost.name, sizeof lost.name, "%s", sub->sent[j]);
      snprintf(lost.type, sizeof lost.type, "%s", sub->regtype);
      browse_entry_reply(fd, sub->header, &lost, 0);
      --sub->sent_count;
      if (j != sub->sent_count) memcpy(sub->sent[j], sub->sent[sub->sent_count], sizeof sub->sent[j]);
    }
    for (size_t i = 0; i < count; ++i) {
      if (!entries[i].name[0] || !same_type(entries[i].type, sub->regtype)) continue;
      char rname[64];
      snprintf(rname, sizeof rname, "%s", entries[i].name);
      size_t rnl = strlen(rname);
      while (rnl && rname[rnl - 1] == '.') rname[--rnl] = 0;
      if (browse_name_seen(sub, rname)) continue;
      if (sub->sent_count >= 64) break;
      if (browse_entry_reply(fd, sub->header, &entries[i], kAddFlag) == 0) {
        snprintf(sub->sent[sub->sent_count], sizeof sub->sent[sub->sent_count], "%s", rname);
        ++sub->sent_count;
      }
    }
  }
}

static void handle_dnssd_message(int fd, int errfd, const uint8_t* msg, uint32_t datalen, DnssdClientState* state) {
  const uint8_t* body = msg + kIpcHeader;
  const uint8_t* end = body + datalen;
  uint32_t op = be32(msg + 12);
  if (op == kCancelRequest) {
    // Shared DNSService connections identify the cancelled operation by its client context.
    for (int i = 0; i < state->sub_count; ++i) {
      if (memcmp(state->subs[i].header + 16, msg + 16, 8)) continue;
      browse_service(state->subs[i].regtype, '-');
      state->subs[i] = state->subs[--state->sub_count];
      break;
    }
    return;
  }
  if (op == kGetPidRequest) return;
  if (op == 1) {  // connection_request: just acknowledge
    ipc_error(errfd, 0);
    return;
  }
  if (datalen < 8) { ipc_error(errfd, 0); return; }
  uint32_t flags = be32(body);
  uint32_t ifindex = be32(body + 4);
  (void)flags;
  (void)ifindex;
  NsdEntry entries[64];
  uint8_t payload[900];

  if (op == kAddrinfoRequest) {
    if (datalen < 12) { ipc_error(errfd, 0); return; }
    char host[256];
    if (!read_string(body + 12, end, host, sizeof host)) { ipc_error(errfd, 0); return; }
    ipc_error(errfd, 0);
    uint32_t addr = 0;
    if (!resolve_ipv4(host, &addr)) {
      reply_cbh(fd, msg, kAddrinfoReply, 0, kErrorNoSuchRecord, NULL, 0);
      return;
    }
    size_t n = strlen(host) + 1;
    if (n + 14 > sizeof payload) return;
    memcpy(payload, host, n);
    uint8_t* p = payload + n;
    put16(p, 1); p += 2;       // A
    put16(p, 1); p += 2;       // IN
    put16(p, 4); p += 2;
    memcpy(p, &addr, 4); p += 4;
    put32(p, 60);
    reply_cbh(fd, msg, kAddrinfoReply, kAddFlag, 0, payload, (size_t)(p + 4 - payload));
    return;
  }

  if (op == kBrowseRequest) {
    char regtype[256], domain[256];
    const uint8_t* p = body + 8;
    if (p < end && *p == 0) ++p;
    p = read_string(p, end, regtype, sizeof regtype);
    if (p) p = read_string(p, end, domain, sizeof domain);
    if (!p) { ipc_error(errfd, 0); return; }
    ipc_error(errfd, 0);
    size_t count = load_discovery(entries, 64);
    BrowseSubscription* sub = NULL;
    if (state) {
      for (int si = 0; si < state->sub_count; ++si) {
        if (!memcmp(state->subs[si].header + 16, msg + 16, 8) &&
            same_type(state->subs[si].regtype, regtype) &&
            !strcasecmp(state->subs[si].domain, domain)) {
          sub = &state->subs[si];
          break;
        }
      }
      if (!sub && state->sub_count < 4) {
        sub = &state->subs[state->sub_count++];
        memset(sub, 0, sizeof *sub);
        memcpy(sub->header, msg, 24);
        snprintf(sub->regtype, sizeof sub->regtype, "%s", regtype);
        snprintf(sub->domain, sizeof sub->domain, "%s", domain);
        browse_service(sub->regtype, '+');
      }
    }
    for (size_t i = 0; i < count; ++i) {
      if (!entries[i].name[0] || !entries[i].type[0] || !same_type(entries[i].type, regtype)) continue;
      char rname[64];
      snprintf(rname, sizeof rname, "%s", entries[i].name);
      size_t rnl = strlen(rname);
      while (rnl && rname[rnl - 1] == '.') rname[--rnl] = 0;
      if (sub && sub->sent_count < 64 && !browse_name_seen(sub, rname)) {
        snprintf(sub->sent[sub->sent_count], sizeof sub->sent[sub->sent_count], "%s", rname);
        ++sub->sent_count;
      }
      browse_entry_reply(fd, msg, &entries[i], kAddFlag);
    }
    return;
  }

  if (op == kResolveRequest) {
    char name[256], regtype[256], domain[256];
    const uint8_t* p = body + 8;
    if (p < end && *p == 0) ++p;
    p = read_string(p, end, name, sizeof name);
    if (p) p = read_string(p, end, regtype, sizeof regtype);
    if (p) p = read_string(p, end, domain, sizeof domain);
    if (!p) { ipc_error(errfd, 0); return; }
    ipc_error(errfd, 0);
    size_t count = load_discovery(entries, 64);
    char qname[256];
    snprintf(qname, sizeof qname, "%s", name);
    size_t qnl = strlen(qname);
    while (qnl && qname[qnl - 1] == '.') qname[--qnl] = 0;
    for (size_t i = 0; i < count; ++i) {
      char ename[64];
      snprintf(ename, sizeof ename, "%s", entries[i].name);
      size_t enl = strlen(ename);
      while (enl && ename[enl - 1] == '.') ename[--enl] = 0;
      if (strcasecmp(ename, qname) || !same_type(entries[i].type, regtype)) continue;
      char full[400], target[200];
      const char* rt = regtype;
      while (*rt == '.') ++rt;
      size_t rlen = strlen(rt);
      const char* dom = (domain[0] && strcasecmp(domain, "local")) ? domain : "local.";
      snprintf(full, sizeof full, "%s.%s%s%s", ename, rt,
               (rlen && rt[rlen - 1] == '.') ? "" : ".", dom);
      const char* h = entries[i].host;
      int numeric = *h && strspn(h, "0123456789.") == strlen(h);
      snprintf(target, sizeof target, "%s%s", h,
               (numeric || (h[0] && h[strlen(h) - 1] == '.')) ? "" : ".");
      size_t fl = strlen(full) + 1, tl = strlen(target) + 1;
      if (fl + tl + 4 > sizeof payload) continue;
      memcpy(payload, full, fl);
      memcpy(payload + fl, target, tl);
      uint8_t* q = payload + fl + tl;
      put16(q, entries[i].port); q += 2;  // host-order port field expected by the client reply parser
      put16(q, 0); q += 2;  // empty TXT
      reply_cbh(fd, msg, kResolveReply, kAddFlag, 0, payload, (size_t)(q - payload));
      return;
    }
    // Keep the socket usable for later queries; no record callback.
    return;
  }

  if (op == kQueryRequest) {
    char name[256] = {0};
    // iOS clients put a zero protocol/attribute byte before the name.
    const uint8_t* qin = body + 8;
    if (qin < end && *qin == 0) ++qin;
    const uint8_t* p = read_string(qin, end, name, sizeof name);
    if (!p || (size_t)(end - p) < 4) { ipc_error(errfd, 0); return; }
    uint16_t rrtype = be16(p);
    uint16_t rrclass = be16(p + 2);
    ipc_error(errfd, 0);
    if (rrclass != 1 || rrtype != 1) return;
    uint32_t addr = 0;
    if (!resolve_ipv4(name, &addr)) return;
    size_t n = strlen(name) + 1;
    if (n + 14 > sizeof payload) return;
    memcpy(payload, name, n);
    uint8_t* q = payload + n;
    put16(q, 1); q += 2;
    put16(q, 1); q += 2;
    put16(q, 4); q += 2;
    memcpy(q, &addr, 4); q += 4;
    put32(q, 60);
    reply_cbh(fd, msg, kQueryReply, kAddFlag, 0, payload, (size_t)(q + 4 - payload));
    return;
  }

  ipc_error(errfd, 0);
}

static void serve_dnssd_client(int fd) {
  int flags = fcntl(fd, F_GETFL);
  if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
  uint8_t buffer[32768];
  size_t used = 0;
  int errfd = -1;
  DnssdClientState state;
  memset(&state, 0, sizeof state);
  while (!atomic_load(&dns_stopping)) {
    while (used >= kIpcHeader && !atomic_load(&dns_stopping)) {
      uint32_t datalen = be32(buffer + 4);
      if (datalen > sizeof buffer - kIpcHeader) {
        fprintf(stderr, "idroid-dns: dnssd bad len %u op %u\n", datalen, be32(buffer + 12));
        goto done;
      }
      if (used < kIpcHeader + datalen) break;
      int reply_err_fd = errfd >= 0 ? errfd : fd;
      handle_dnssd_message(fd, reply_err_fd, buffer, datalen, &state);
      if (errfd >= 0) {
        close(errfd);
        errfd = -1;
      }
      size_t total = kIpcHeader + datalen;
      memmove(buffer, buffer + total, used - total);
      used -= total;
    }
    if (used == sizeof buffer) break;
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;
    int pr = poll(&pfd, 1, 250);
    if (pr == 0) {
      poll_browse_updates(fd, &state);
      continue;
    }
    if (pr < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (!(pfd.revents & (POLLIN | POLLHUP | POLLERR))) {
      poll_browse_updates(fd, &state);
      continue;
    }
    struct iovec vec = {buffer + used, sizeof buffer - used};
    struct msghdr msg;
    memset(&msg, 0, sizeof msg);
    char cbuf[CMSG_SPACE(4 * sizeof(int))];
    msg.msg_iov = &vec;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf;
    msg.msg_controllen = sizeof cbuf;
    ssize_t n = recvmsg(fd, &msg, 0);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      if (n < 0) fprintf(stderr, "idroid-dns: dnssd recv error %d used %zu\n", errno, used);
      break;
    }
    for (struct cmsghdr* cmsg = CMSG_FIRSTHDR(&msg); cmsg; cmsg = CMSG_NXTHDR(&msg, cmsg)) {
      if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS) continue;
      size_t count = (cmsg->cmsg_len - CMSG_LEN(0)) / sizeof(int);
      int fds[4];
      if (count > 4) count = 4;
      memcpy(fds, CMSG_DATA(cmsg), count * sizeof(int));
      if (errfd < 0 && count) errfd = fds[0];
      for (size_t i = (errfd == fds[0] ? 1u : 0u); i < count; ++i) close(fds[i]);
    }
    used += (size_t)n;
  }
done:
  for (int i = 0; i < state.sub_count; ++i) browse_service(state.subs[i].regtype, '-');
  if (errfd >= 0) close(errfd);
  pthread_mutex_lock(&dns_lock);
  struct ClientSocket **position = &client_sockets;
  while (*position && (*position)->fd != fd) position = &(*position)->next;
  if (*position) { struct ClientSocket *client = *position; *position = client->next; free(client); }
  close(fd);
  pthread_mutex_unlock(&dns_lock);
}

static void start_dnssd(void) {
  const char* path = "/var/run/mDNSResponder";
  mkdir("/var/run", 0755);
  unlink(path);
  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) {
    fprintf(stderr, "idroid-dns: DNS-SD socket: %s\n", strerror(errno));
    return;
  }
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof addr);
  addr.sun_family = AF_UNIX;
  strncpy(addr.sun_path, path, sizeof addr.sun_path - 1);
  if (bind(fd, (struct sockaddr*)&addr, sizeof addr) != 0) {
    fprintf(stderr, "idroid-dns: bind %s: %s\n", path, strerror(errno));
    close(fd);
    return;
  }
  chmod(path, 0666);
  fprintf(stderr, "idroid-dns: DNS-SD ready at %s\n", path);
  if (listen(fd, 32) != 0) {
    fprintf(stderr, "idroid-dns: listen %s: %s\n", path, strerror(errno));
    close(fd);
    return;
  }
  int flags = fcntl(fd, F_GETFL);
  if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  dispatch_source_t source =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dns_queue);
  track_source(source, fd);
  dispatch_source_set_event_handler(source, ^{
    while (!atomic_load(&dns_stopping)) {
      int client = accept(fd, NULL, NULL);
      if (client < 0) break;
      int no_signal = 1;
      setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &no_signal, sizeof no_signal);
      struct ClientSocket *socket = calloc(1, sizeof *socket);
      if (!socket) { close(client); continue; }
      socket->fd = client;
      pthread_mutex_lock(&dns_lock);
      socket->next = client_sockets;
      client_sockets = socket;
      pthread_mutex_unlock(&dns_lock);
      dispatch_group_async(dns_work, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        serve_dnssd_client(client);
      });
    }
  });
  dispatch_resume(source);
}
