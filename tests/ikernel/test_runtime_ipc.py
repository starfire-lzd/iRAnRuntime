"""共享 Unix IPC 的完整收发、短传输及中断恢复。"""
import pathlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


@unittest.skipUnless(shutil.which('clang'), '需要 Clang')
class RuntimeIpcTest(unittest.TestCase):
    def test_complete_transfers(self):
        source = r'''
#include <sys/socket.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <assert.h>
#include <sys/wait.h>
static unsigned reads, writes;
ssize_t chunk_read(int fd, void *bytes, size_t length) {
    if (++reads == 1) { errno = EINTR; return -1; }
    return read(fd, bytes, length > 13 ? 13 : length);
}
ssize_t chunk_write(int fd, const void *bytes, size_t length) {
    if (++writes == 1) { errno = EINTR; return -1; }
    return write(fd, bytes, length > 17 ? 17 : length);
}
#include "guest/ipc/unix.h"
int main(void) {
    int fds[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    unsigned char payload[8192], received[8192];
    for (size_t i = 0; i < sizeof payload; ++i) payload[i] = (unsigned char)i;
    pid_t child = fork();
    assert(child >= 0);
    if (!child) {
        close(fds[0]);
        assert(runtime_write_all(fds[1], payload, sizeof payload));
        assert(writes > sizeof payload / 17);
        close(fds[1]);
        _exit(0);
    }
    close(fds[1]);
    assert(runtime_read_all(fds[0], received, sizeof received));
    assert(reads > sizeof received / 13);
    assert(memcmp(payload, received, sizeof payload) == 0);
    assert(!runtime_read_all(fds[0], received, 1));
    close(fds[0]);
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(runtime_read_all(-1, received, 0));
    assert(runtime_write_all(-1, payload, 0));
    assert(!runtime_read_all(-1, received, 1));
    assert(!runtime_write_all(-1, payload, 1));
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory)
            (path / 'check.c').write_text(source)
            (path / 'hooks.h').write_text('#include <sys/types.h>\n'
                                          'ssize_t chunk_read(int, void *, size_t);\n'
                                          'ssize_t chunk_write(int, const void *, size_t);\n')
            subprocess.run(['clang', '-Wall', '-Wextra', '-Werror', '-include', str(path / 'hooks.h'),
                            '-Dread=chunk_read', '-Dwrite=chunk_write', '-c',
                            str(ROOT / 'guest/ipc/unix.c'), '-o', str(path / 'unix.o')], check=True)
            subprocess.run(['ar', 'rcs', str(path / 'libruntime-ipc.a'), str(path / 'unix.o')], check=True)
            subprocess.run(['clang', '-Wall', '-Wextra', '-Werror', '-I', str(ROOT),
                            str(path / 'check.c'), str(path / 'libruntime-ipc.a'),
                            '-o', str(path / 'check')], check=True)
            subprocess.run([str(path / 'check')], check=True, timeout=10)
