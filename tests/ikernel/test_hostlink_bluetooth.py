# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest
from test_hostlink_transport import build_ipc_archive

from test_hostlink_transport import MACOS_ADAPTER

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class HostLinkBluetoothTest(unittest.TestCase):
    def test_bluetooth_device_owners_and_access_mode(self):
        source = (KERNEL / 'bsd.cpp').read_text()
        start = source.index('  if (!strcmp(host_path, hostlink::kBtDevice)) {')
        guard = source[start:source.index('  if (!strcmp(host_path, hostlink::kVolumeDevice))', start)]
        harness = r'''
#include <cassert>
#include <cstring>
#include <fcntl.h>
namespace d { enum { EACCES_=13, EPERM_=1 }; }
namespace Sys { static int fail(int error) { return -error; } }
static const char *g_exe_path;
static int opens, open_flags;
namespace hostlink {
static const char *kBtDevice = "/dev/idroid-bt";
static int bt_open(int flags) { ++opens; open_flags = flags; return 42; }
}
static int host(int result) { return result; }
static int device_open(const char *host_path, int lflags) {
'''
        runner = r'''
return -2;
}
int main() {
    for (const char *owner : {"/usr/local/bin/runtime-services",
            "/usr/local/bin/runtime-acc-transport", "/usr/sbin/bluetoothd"}) {
        g_exe_path = owner;
        int before = opens;
        assert(device_open("/dev/idroid-bt", O_RDWR) == 42);
        assert(opens == before + 1 && open_flags == 0);
        assert(device_open("/dev/idroid-bt", O_RDWR | O_CLOEXEC) == 42);
        assert(opens == before + 2 && open_flags == O_CLOEXEC);
        assert(device_open("/dev/idroid-bt", O_RDONLY) == -d::EACCES_);
        assert(device_open("/dev/idroid-bt", O_WRONLY) == -d::EACCES_);
        assert(opens == before + 2);
    }
    g_exe_path = "/Applications/Plain.app/Plain";
    int before = opens;
    assert(device_open("/dev/idroid-bt", O_RDWR) == -d::EPERM_);
    assert(device_open("/dev/idroid-bt", O_RDONLY) == -d::EACCES_);
    assert(opens == before);
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            code, program = work / 'owner.cpp', work / 'owner'
            code.write_text('#include <initializer_list>\n' + harness + guard + runner)
            subprocess.run(['c++', '-std=c++17', str(code), '-o', str(program)], check=True)
            subprocess.run([str(program)], check=True, timeout=5)

    def test_private_socket_and_explicit_tcp_streams(self):
        source = (KERNEL / 'hostlink/bluetooth.cpp').read_text()
        relay = source[source.index('void* bt_main('):source.index('\n}  // namespace')]
        harness = r'''
#include "ipc/transport.h"
#include "hostlink/tcp.h"
#include "hostlink/protocol.h"
#include "hostlink/clock.h"
#include <arpa/inet.h>
#include <cassert>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>
namespace idroid { void logf(const char *, ...) {} }
using idroid::logf;
using idroid::hostlink::now_ms;
using idroid::ipc::transport::listen_unix;
using idroid::ipc::transport::accept_link;
using idroid::ipc::transport::read_all;
using idroid::ipc::transport::write_all;
int g_port=0, tcp_calls=0;
const char* g_bluetooth_socket;
int listen_tcp(int port, int backlog, const char* name, bool retry) {
    ++tcp_calls; return idroid::hostlink::listen_tcp(port,backlog,name,retry);
}
#ifdef __APPLE__
#define pthread_setname_np(thread,name) pthread_setname_np(name)
#endif
'''
        checks = r'''
int main(int argc,char** argv) {
    assert(argc==2 || argc==3);
    const bool tcp=argc==3;
    g_bluetooth_socket=tcp ? nullptr : argv[1];
    sockaddr_un address{}; address.sun_family=AF_UNIX;
    sockaddr_in tcp_address{};
    if(tcp) {
        int reserve=idroid::hostlink::listen_tcp(0,1,"reserve");
        socklen_t size=sizeof tcp_address;
        assert(!getsockname(reserve,reinterpret_cast<sockaddr*>(&tcp_address),&size));
        g_port=ntohs(tcp_address.sin_port)-HL_IAP2_PORT_OFFSET;
        assert(g_port>0); close(reserve);
    } else strcpy(address.sun_path,g_bluetooth_socket);
    int pair[2]; assert(!socketpair(AF_UNIX,SOCK_STREAM,0,pair));
    std::thread thread([&] { bt_main(reinterpret_cast<void*>(static_cast<intptr_t>(pair[0]))); });
    int client=-1;
    bool connected=false;
    for(int attempt=0;attempt<100;++attempt) {
        client=socket(tcp ? AF_INET : AF_UNIX,SOCK_STREAM,0); assert(client>=0);
        sockaddr* endpoint=tcp ? reinterpret_cast<sockaddr*>(&tcp_address) : reinterpret_cast<sockaddr*>(&address);
        socklen_t size=tcp ? sizeof tcp_address : sizeof address;
        if(!connect(client,endpoint,size)) { connected=true; break; }
        close(client);
        usleep(10000);
    }
    assert(connected);
    assert(write_all(client,"host-to-guest",13));
    char bytes[13]; assert(read_all(pair[1],bytes,13) && !memcmp(bytes,"host-to-guest",13));
    assert(write_all(pair[1],"guest-to-host",13));
    assert(read_all(client,bytes,13) && !memcmp(bytes,"guest-to-host",13));
    close(client);
    assert(!read_all(pair[1],bytes,1));
    close(pair[1]); thread.join();
    assert(tcp_calls==(tcp ? 1 : 0));
    if(g_bluetooth_socket) unlink(g_bluetooth_socket);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'relay.cpp').write_text(harness + relay + checks)
            command = ['c++', '-std=c++17', '-Wall', '-Wextra', '-Werror', '-pthread', '-I', str(KERNEL),
                       '-I', str(KERNEL.parent)]
            if platform.system() == 'Darwin':
                adapter = work / 'macos-adapter.h'
                adapter.write_text(MACOS_ADAPTER)
                command += ['-include', str(adapter)]
            archive = build_ipc_archive(work)
            executable = work / 'relay'
            result = subprocess.run(command + [str(work / 'relay.cpp'), str(KERNEL / 'hostlink/tcp.cpp'), str(archive),
                                               '-o', str(executable)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            for mode in ([], ['tcp']):
                result = subprocess.run([str(executable), str(work / 'bluetooth.sock')] + mode,
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
        header = (KERNEL / 'hostlink.h').read_text()
        main = (KERNEL / 'main.cpp').read_text()
        self.assertIn('kDefaultPort = 0;', header)
        self.assertIn('"--bluetooth-socket"', main)
        self.assertIn('hostlink::g_bluetooth_socket = *path ? path : nullptr;', main)


if __name__ == '__main__':
    unittest.main()
