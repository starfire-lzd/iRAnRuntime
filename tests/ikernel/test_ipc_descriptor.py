# SPDX-License-Identifier: GPL-3.0-or-later
"""公共 SCM_RIGHTS 所有权与显示中继的宿主回归。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from test_hostlink_transport import build_ipc_archive

ROOT = Path(__file__).resolve().parents[2]
CPP = ROOT / 'app/src/main/cpp'


class IpcDescriptorTest(unittest.TestCase):
    def test_descriptor_transfer_and_display_relay(self):
        compiler = shutil.which('clang') or shutil.which('cc')
        self.assertIsNotNone(compiler, '需要 C 编译器')
        source = r'''
#include <assert.h>
#include <fcntl.h>
#include <stdint.h>
#ifndef MSG_CMSG_CLOEXEC
#define MSG_CMSG_CLOEXEC 0
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif
#ifndef POLLRDHUP
#define POLLRDHUP 0
#endif
#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0
#endif
#define main relay_main
#include "RELAY"
#undef main

static void receive_message(int fd, struct msghdr *message, void *control, size_t capacity) {
    static char byte;
    static struct iovec input;
    input = (struct iovec){&byte, 1};
    *message = (struct msghdr){.msg_iov = &input, .msg_iovlen = 1,
        .msg_control = control, .msg_controllen = capacity};
    assert(recvmsg(fd, message, MSG_CMSG_CLOEXEC) == 1);
}
static void send_descriptors(int socket, int *fds, size_t count) {
    char byte = 'x';
    struct iovec output = {&byte, 1};
    _Alignas(struct cmsghdr) char control[CMSG_SPACE(3 * sizeof(int))];
    struct msghdr message = {.msg_iov = &output, .msg_iovlen = 1};
    assert(!idroid_ipc_fds_attach(&message, control, sizeof control, fds, count));
    assert(sendmsg(socket, &message, 0) == 1);
}
int main(void) {
    int pair[2]; assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    int original[3];
    for (int i = 0; i < 3; ++i) { original[i] = open("/dev/null", O_RDONLY); assert(original[i] >= 0); }
    send_descriptors(pair[0], original, 3);
    _Alignas(struct cmsghdr) char control[CMSG_SPACE(3 * sizeof(int))];
    struct msghdr message;
    receive_message(pair[1], &message, control, sizeof control);
    int received[3]; memcpy(received, CMSG_DATA(CMSG_FIRSTHDR(&message)), sizeof received);
    int single;
    assert(!idroid_ipc_fds_single(&message, &single));
    int kept = -1;
    assert(idroid_ipc_fds_take(&message, &kept, 1) == 3 && kept == received[0]);
    assert(fcntl(kept, F_GETFD) >= 0);
    for (int i = 1; i < 3; ++i) assert(fcntl(received[i], F_GETFD) < 0 && errno == EBADF);
    close(kept);
    send_descriptors(pair[0], original, 1);
    receive_message(pair[1], &message, control, sizeof control);
    assert(idroid_ipc_fds_single(&message, &single));
    idroid_ipc_fds_close(&message);
    assert(fcntl(single, F_GETFD) < 0 && errno == EBADF);
    assert(idroid_ipc_fds_attach(&message, control, 0, original, 1) == -1 && errno == EMSGSIZE);
    assert(!idroid_ipc_fds_attach(&message, control, 0, original, 0));
    assert(!message.msg_control && !message.msg_controllen);
    int destination[2]; assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, destination));
    send_descriptors(pair[0], original, 1);
    assert(carry(pair[1], destination[0]));
    receive_message(destination[1], &message, control, sizeof control);
    assert(idroid_ipc_fds_take(&message, &kept, 1) == 1);
    assert(fcntl(kept, F_GETFD) >= 0);
    close(kept);
    for (int i = 0; i < 3; ++i) { assert(fcntl(original[i], F_GETFD) >= 0); close(original[i]); }
    close(pair[0]); close(pair[1]); close(destination[0]); close(destination[1]);
    return 0;
}
'''.replace('RELAY', str(CPP / 'display/display-relay.c'))
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            archive = build_ipc_archive(work)
            harness = work / 'descriptor.c'
            harness.write_text(source)
            subprocess.run([compiler, '-std=c11', '-Wall', '-Wextra', '-Werror',
                            '-I', str(CPP / 'kernel'), str(harness), str(archive), '-o', str(work / 'descriptor')],
                           check=True, capture_output=True)
            subprocess.run([str(work / 'descriptor')], check=True, timeout=10)
            cpp = shutil.which('clang++') or shutil.which('c++')
            self.assertIsNotNone(cpp, '需要 C++ 编译器')
            header = work / 'descriptor.cpp'
            header.write_text('#include "' + str(CPP / 'ipc/descriptor.h') + '"\n')
            subprocess.run([cpp, '-std=c++17', '-Wall', '-Wextra', '-Werror',
                            '-fsyntax-only', str(header)], check=True, capture_output=True)


if __name__ == '__main__':
    unittest.main()
