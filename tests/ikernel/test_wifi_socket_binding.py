# SPDX-License-Identifier: GPL-3.0-or-later
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class WifiSocketBindingTest(unittest.TestCase):
    def test_socket_selection_and_listener_policy(self):
        source = (KERNEL / 'bsd_net.cpp').read_text()
        setter = source[source.index('static uint32_t g_listener_interface'):source.index('bool net_route_fd')]
        selection = source[source.index('uint32_t source_interface('):source.index('// Datagram sockets may send')]
        harness = r'''
#include <arpa/inet.h>
#include <net/if.h>
#include <ifaddrs.h>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <cassert>
#ifndef IP_UNICAST_IF
#define IP_UNICAST_IF 50
#endif
#ifndef IPV6_UNICAST_IF
#define IPV6_UNICAST_IF 76
#endif
uint32_t selected=0, bound=0, chosen=0;
int broker_error=0, native_calls=0, family_seen=0;
bool linked=true;
sockaddr_in source4{};
sockaddr_in6 source6{};
ifaddrs iface4{},iface6{};
int fake_getifaddrs(ifaddrs** value) {*value=&iface4;return 0;}
void fake_freeifaddrs(ifaddrs*) {}
unsigned fake_if_nametoindex(const char*) {return 19;}
#define getifaddrs fake_getifaddrs
#define freeifaddrs fake_freeifaddrs
#define if_nametoindex fake_if_nametoindex
int fake_getsockopt(int,int,int,void* value,socklen_t*) {memcpy(value,&bound,4);return 0;}
int fake_setsockopt(int,int level,int,const void* value,socklen_t) {
  assert(level==IPPROTO_IP || level==IPPROTO_IPV6);
  family_seen=level;memcpy(&chosen,value,4);++native_calls;return 0;
}
uint32_t guest_ifindex_to_host(uint32_t index) {return index==4 ? 19 : 0;}
namespace wifi {
struct Report {bool linked() const{return ::linked;}};
void current(Report*) {}
int bind_socket_network(int,uint32_t index) {selected=index;return broker_error;}
}
#define getsockopt fake_getsockopt
#define setsockopt fake_setsockopt
'''
        checks = r'''
int main() {
 source4.sin_family=AF_INET;source4.sin_addr.s_addr=inet_addr("192.168.10.3");
 source6.sin6_family=AF_INET6;inet_pton(AF_INET6,"fe80::1234",&source6.sin6_addr);
 iface4.ifa_name=const_cast<char*>("wlan0");iface4.ifa_addr=reinterpret_cast<sockaddr*>(&source4);
 iface4.ifa_next=&iface6;
 iface6.ifa_name=iface4.ifa_name;iface6.ifa_addr=reinterpret_cast<sockaddr*>(&source6);
 sockaddr_in v4{};v4.sin_family=AF_INET;v4.sin_port=htons(49000);
 sockaddr_in6 v6{};v6.sin6_family=AF_INET6;v6.sin6_port=htons(49000);
 auto* address=reinterpret_cast<sockaddr*>(&v4);
 assert(scope_bound_socket(7,address)==0 && selected==0 && native_calls==0);
 set_listener_interface("en0");
 assert(scope_bound_socket(7,address)==0 && selected==19 && ntohl(chosen)==19);
 assert(v4.sin_family==AF_INET && v4.sin_port==htons(49000));
 selected=0;
 assert(scope_bound_socket(7,reinterpret_cast<sockaddr*>(&v6))==0 && selected==19);
 assert(v6.sin6_family==AF_INET6 && v6.sin6_port==htons(49000) && family_seen==IPPROTO_IPV6);
 // Explicit IPv4/IPv6 source addresses select their network without rewriting family or port.
 set_listener_interface(nullptr);selected=0;native_calls=0;
 assert(scope_bound_socket(7,reinterpret_cast<sockaddr*>(&source4))==0 && selected==19 && native_calls==0);
 selected=0;
 assert(scope_bound_socket(7,reinterpret_cast<sockaddr*>(&source6))==0 && selected==19 && native_calls==0);
 set_listener_interface("en0");
 // Explicit socket interface wins over the service default.
 bound=htonl(27);selected=0;native_calls=0;
 assert(scope_bound_socket(7,address)==0 && selected==27 && native_calls==0);
 bound=0;broker_error=EACCES;
 assert(scope_bound_socket(7,address)==EACCES && native_calls==0);
 broker_error=0;linked=false;selected=0;
 assert(scope_bound_socket(7,address)==ENETDOWN && selected==0);
 linked=true;set_listener_interface("missing");
 assert(scope_bound_socket(7,address)==ENXIO);
 // Every exec resets inherited policy; ordinary wildcard sockets stay unscoped.
 set_listener_interface("en0");set_listener_interface(nullptr);selected=0;
 assert(scope_bound_socket(7,address)==0 && selected==0);
 set_listener_interface("en0");v4.sin_addr.s_addr=htonl(INADDR_LOOPBACK);selected=0;
 assert(scope_bound_socket(7,address)==0 && selected==0);
}
'''
        with tempfile.TemporaryDirectory() as folder:
            cpp = Path(folder) / 'binding.cpp'
            binary = Path(folder) / 'binding'
            cpp.write_text(harness + setter + selection + checks)
            subprocess.run(['c++', '-std=c++20', str(cpp), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)



    def test_broker_descriptor_request_and_errors(self):
        source = (KERNEL / 'wifi.cpp').read_text()
        binding = source[source.index('int bind_socket_network('):source.index('\nvoid current(Report* out)')]
        harness = r'''
#include <sys/socket.h>
#include <unistd.h>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <cassert>
#include "descriptor.h"
#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
struct State {std::mutex lock;char socket_binding_path[108]{};} state;
State* g_shared=&state;
namespace shm {using Hold=std::lock_guard<std::mutex>;}
namespace threads {struct BlockingGuard {}; }
uint32_t requested=99;
int supplied=-1,reply=0,connect_error=0,closed=0;
namespace ipc::transport {
bool peer_is_self(int){return true;}
bool read_all(int,void* out,size_t size) {assert(size==4);memcpy(out,&reply,4);return true;}
}
int idroid_ipc_unix_connect(int,const char* path) {
 assert(!strcmp(path,"/runtime/hl-wifi.bind"));errno=connect_error;return connect_error ? -1 : 0;
}
int fake_socket(int domain,int type,int protocol){assert(domain==AF_UNIX);return 70;}
int fake_setsockopt(int,int,int,const void*,socklen_t){return 0;}
int fake_close(int fd){assert(fd==70);++closed;return 0;}
ssize_t fake_sendmsg(int,const msghdr* message,int) {
 assert(message->msg_iovlen==1 && message->msg_iov[0].iov_len==4);
 memcpy(&requested,message->msg_iov[0].iov_base,4);
 auto* control=CMSG_FIRSTHDR(const_cast<msghdr*>(message));
 assert(control && control->cmsg_level==SOL_SOCKET && control->cmsg_type==SCM_RIGHTS);
 assert(control->cmsg_len==CMSG_LEN(sizeof(int)));
 memcpy(&supplied,CMSG_DATA(control),sizeof supplied);
 return 4;
}
#define socket fake_socket
#define setsockopt fake_setsockopt
#define sendmsg fake_sendmsg
#define close fake_close
'''
        checks = r'''
int main() {
 // Standalone TCP diagnostics do not advertise a descriptor broker.
 assert(bind_socket_network(23,19)==0 && supplied==-1);
 strcpy(state.socket_binding_path,"/runtime/hl-wifi.bind");
 assert(bind_socket_network(23,19)==0 && supplied==23 && requested==19 && closed==1);
 assert(bind_socket_network(23,0)==0 && requested==0 && closed==2);
 assert(bind_socket_network(23,1)==0 && requested==0 && closed==3);
 reply=EACCES;
 assert(bind_socket_network(23,19)==EACCES && closed==4);
 connect_error=ENETDOWN;requested=99;
 assert(bind_socket_network(23,19)==ENETDOWN && requested==99 && closed==5);
}
'''
        with tempfile.TemporaryDirectory() as folder:
            cpp = Path(folder) / 'broker.cpp'
            binary = Path(folder) / 'broker'
            cpp.write_text(harness + binding + checks)
            ipc = ROOT / 'app/src/main/cpp/ipc'
            subprocess.run(['c++', '-std=c++20', '-I', str(ipc), str(cpp),
                            '-x', 'c++', str(ipc / 'descriptor.c'), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)


if __name__ == '__main__':
    unittest.main()
