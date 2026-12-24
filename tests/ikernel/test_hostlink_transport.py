# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
CPP = ROOT / 'app/src/main/cpp'
TRANSPORT = CPP / 'ipc'

# macOS adapters are confined to the test process. Production uses Linux socket APIs.
MACOS_ADAPTER = r'''
#include <sys/socket.h>
#include <sys/types.h>
#include <fcntl.h>
#include <unistd.h>
#include <cerrno>
#define SOCK_CLOEXEC 0x10000000
#define SOCK_NONBLOCK 0x20000000
#define SO_PEERCRED 0x7ff4
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
struct ucred { pid_t pid; uid_t uid; gid_t gid; };
inline int transport_test_socket(int domain, int type, int protocol) {
    int fd = socket(domain, type & ~(SOCK_CLOEXEC | SOCK_NONBLOCK), protocol);
    if (fd >= 0 && (type & SOCK_CLOEXEC)) fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (fd >= 0 && (type & SOCK_NONBLOCK)) fcntl(fd, F_SETFL, O_NONBLOCK);
    return fd;
}
inline int transport_test_accept4(int listener, sockaddr *address, socklen_t *size, int flags) {
    int fd = accept(listener, address, size);
    if (fd >= 0 && (flags & SOCK_CLOEXEC)) fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}
inline int transport_test_getsockopt(int fd, int level, int option, void *value, socklen_t *size) {
    if (level == SOL_SOCKET && option == SO_PEERCRED) {
        ucred peer{};
        if (getpeereid(fd, &peer.uid, &peer.gid)) return -1;
        *static_cast<ucred *>(value) = peer;
        *size = sizeof peer;
        return 0;
    }
    return getsockopt(fd, level, option, value, size);
}
#define socket transport_test_socket
#define accept4 transport_test_accept4
#define getsockopt transport_test_getsockopt
'''

HARNESS = r'''
#include "HEADER"
#include "kernel/hostlink/tcp.h"
#include <arpa/inet.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>
#include <cassert>
#include <cerrno>
#include <csignal>
#include <cstring>
#include <poll.h>
#include <string>
#include <thread>
namespace idroid { void logf(const char *, ...) {} }
using namespace idroid::ipc::transport;
using idroid::hostlink::listen_tcp;
int main(int argc, char **argv) {
    assert(argc == 2);
    signal(SIGPIPE, SIG_IGN);
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    assert(peer_is_self(pair[0]));
    assert(!peer_is_user(pair[0], getuid() + 1));
    std::thread writer([&] {
        assert(write_all(pair[1], "abc", 3));
        assert(write_all(pair[1], "defgh", 5));
        shutdown(pair[1], SHUT_WR);
    });
    char bytes[8];
    assert(read_all(pair[0], bytes, sizeof bytes) && !memcmp(bytes, "abcdefgh", 8));
    assert(!read_all(pair[0], bytes, 1));
    writer.join();
    assert(read_all(pair[0], bytes, 0) && write_all(pair[1], bytes, 0));
    close_fd(pair[0]);
    assert(pair[0] == -1);
    close_fd(pair[0]);
    assert(!write_all(pair[1], bytes, sizeof bytes));
    close_fd(pair[1]);

    unsetenv("IDROID_PANEL_BIND");
    int tcp = listen_tcp(0, 4, "test");
    assert(tcp > STDERR_FILENO);
    assert(fcntl(tcp, F_GETFD) & FD_CLOEXEC);
    assert(fcntl(tcp, F_GETFL) & O_NONBLOCK);
    sockaddr_in address{}; socklen_t length = sizeof address;
    assert(!getsockname(tcp, reinterpret_cast<sockaddr *>(&address), &length));
    assert(address.sin_addr.s_addr == htonl(INADDR_LOOPBACK));
    errno = 0;
    assert(listen_tcp(ntohs(address.sin_port), 1, "duplicate", true) == -1 && errno == EADDRINUSE);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    assert(!connect(client, reinterpret_cast<sockaddr *>(&address), sizeof address));
    pollfd ready{tcp, POLLIN, 0};
    assert(poll(&ready, 1, 2000) == 1);
    int accepted = accept_link(tcp, false);
    assert(accepted >= 0 && (fcntl(accepted, F_GETFD) & FD_CLOEXEC));
    int enabled = 0; length = sizeof enabled;
    assert(!getsockopt(accepted, IPPROTO_TCP, TCP_NODELAY, &enabled, &length) && enabled);
    close_fd(accepted); close_fd(client); close_fd(tcp);
    setenv("IDROID_PANEL_BIND", "not-an-address", 1);
    tcp = listen_tcp(0, 1, "invalid-bind");
    length = sizeof address;
    assert(!getsockname(tcp, reinterpret_cast<sockaddr *>(&address), &length));
    assert(address.sin_addr.s_addr == htonl(INADDR_LOOPBACK));
    close_fd(tcp);

    std::string path = std::string(argv[1]) + "/transport.sock";
    sockaddr_un unix_address{}; unix_address.sun_family = AF_UNIX;
    strcpy(unix_address.sun_path, path.c_str());
    int stale = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(!bind(stale, reinterpret_cast<sockaddr *>(&unix_address), sizeof unix_address));
    close_fd(stale);
    int listener = listen_unix(path.c_str(), 4);
    assert(listener > STDERR_FILENO);
    client = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(!connect(client, reinterpret_cast<sockaddr *>(&unix_address), sizeof unix_address));
    accepted = accept_link(listener, true);
    assert(accepted >= 0);
    assert(write_all(client, "hello", 5));
    assert(read_all(accepted, bytes, 5) && !memcmp(bytes, "hello", 5));
    close_fd(accepted); close_fd(client);
#ifdef __linux__
    assert(listen_unix(path.c_str(), 4) == -1);
#endif
    pid_t child = fork();
    assert(child >= 0);
    if (!child) { close_fd(listener); _exit(listener == -1 ? 0 : 1); }
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
    assert(fcntl(listener, F_GETFD) >= 0);
    close_fd(listener);
    unlink(path.c_str());
    int regular = open(path.c_str(), O_WRONLY | O_CREAT, 0600);
    assert(regular >= 0); close_fd(regular);
    assert(listen_unix(path.c_str(), 1) == -1);
    assert(access(path.c_str(), F_OK) == 0);
    unlink(path.c_str());
    std::string too_long(256, 'x');
    errno = E2BIG;
    assert(listen_unix(too_long.c_str(), 1) == -1 && errno == ENAMETOOLONG);

    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    child = fork();
    assert(child >= 0);
    if (!child) {
        assert(dup2(pair[0], STDERR_FILENO) == STDERR_FILENO);
        int moved = socket_fd(STDERR_FILENO);
        assert(moved > STDERR_FILENO && (fcntl(moved, F_GETFD) & FD_CLOEXEC));
        assert(fcntl(STDERR_FILENO, F_GETFD) < 0 && errno == EBADF);
        close_fd(moved); _exit(0);
    }
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
    close_fd(pair[0]); close_fd(pair[1]);
    return 0;
}
'''


def build_ipc_archive(work, compiler=None):
    compiler = compiler or shutil.which('clang++') or shutil.which('c++')
    c_compiler = shutil.which('clang') or shutil.which('cc')
    archiver = shutil.which('ar')
    if not compiler or not c_compiler or not archiver:
        raise RuntimeError('需要 C/C++ 编译器和 ar')
    objects = []
    for name in ('unix', 'descriptor'):
        output = work / (name + '.o')
        subprocess.run([c_compiler, '-std=c11', '-Wall', '-Wextra', '-Werror', '-fPIC',
                        '-c', str(TRANSPORT / (name + '.c')), '-o', str(output)], check=True)
        objects.append(output)
    output = work / 'transport.o'
    command = [compiler, '-std=c++20', '-Wall', '-Wextra', '-Werror', '-fPIC']
    if platform.system() == 'Darwin':
        adapter = work / 'macos-adapter.h'
        adapter.write_text(MACOS_ADAPTER)
        command += ['-include', str(adapter)]
    subprocess.run(command + ['-c', str(TRANSPORT / 'transport.cpp'), '-o', str(output)], check=True)
    objects.append(output)
    archive = work / 'libruntime_ipc.a'
    subprocess.run([archiver, 'rcs', str(archive)] + [str(item) for item in objects], check=True)
    return archive


class HostLinkTransportTest(unittest.TestCase):
    def test_socket_transport_and_fork_descriptor_ownership(self):
        compiler = shutil.which('clang++') or shutil.which('g++')
        if not compiler:
            self.skipTest('需要 C++ 编译器')
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            archive = build_ipc_archive(work, compiler)
            source = work / 'transport-test.cpp'
            source.write_text(HARNESS.replace('HEADER', str(TRANSPORT / 'transport.h')))
            command = [compiler, '-std=c++17', '-Wall', '-Wextra', '-Werror', '-pthread',
                       '-I', str(CPP), '-I', str(CPP / 'kernel')]
            if platform.system() == 'Darwin':
                adapter = work / 'macos-adapter.h'
                adapter.write_text(MACOS_ADAPTER)
                command += ['-include', str(adapter)]
            executable = work / 'transport-test'
            result = subprocess.run(command + [str(source), str(CPP / 'kernel/hostlink/tcp.cpp'), str(archive),
                                               '-o', str(executable)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(executable), directory], capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
