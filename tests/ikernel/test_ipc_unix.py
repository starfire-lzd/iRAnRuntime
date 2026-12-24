# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_hostlink_transport import build_ipc_archive

ROOT = Path(__file__).resolve().parents[2]
CPP = ROOT / 'app/src/main/cpp'


class IpcUnixTest(unittest.TestCase):
    def test_c_address_bind_listen_and_connect(self):
        source = r'''
#include "ipc/unix.h"
#include <assert.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    assert(argc == 2);
    struct sockaddr_un address;
    socklen_t size;
    assert(!idroid_ipc_unix_address(argv[1], &address, &size));
    assert(address.sun_family == AF_UNIX && !strcmp(address.sun_path, argv[1]));
    assert(size == offsetof(struct sockaddr_un, sun_path) + strlen(argv[1]) + 1);
    assert(!idroid_ipc_unix_address("@ipc-abstract", &address, &size));
    assert(!address.sun_path[0] && !memcmp(address.sun_path + 1, "ipc-abstract", 12));
    assert(size == offsetof(struct sockaddr_un, sun_path) + strlen("@ipc-abstract"));
    assert(idroid_ipc_unix_address("", &address, &size) == -1 && errno == EINVAL);
    char long_path[sizeof address.sun_path + 1];
    memset(long_path, 'x', sizeof long_path - 1); long_path[sizeof long_path - 1] = 0;
    assert(idroid_ipc_unix_address(long_path, &address, &size) == -1 && errno == ENAMETOOLONG);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(listener >= 0 && !idroid_ipc_unix_listen(listener, argv[1], 1));
    int other = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(idroid_ipc_unix_bind(other, argv[1]) == -1 && errno == EADDRINUSE);
    assert(access(argv[1], F_OK) == 0);
    close(other);
    int client = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(client >= 0 && !idroid_ipc_unix_connect(client, argv[1]));
    int accepted = accept(listener, NULL, NULL);
    assert(accepted >= 0);
    assert(write(client, "ipc", 3) == 3);
    char bytes[3]; assert(read(accepted, bytes, 3) == 3 && !memcmp(bytes, "ipc", 3));
    close(accepted); close(client); close(listener);
    unlink(argv[1]);
    assert(idroid_ipc_unix_connect(-1, argv[1]) == -1 && errno == EBADF);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'check.c').write_text(source)
            archive = build_ipc_archive(work)
            result = subprocess.run(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I', str(CPP),
                                     str(work / 'check.c'), str(archive), '-o', str(work / 'check')],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(work / 'check'), str(work / 'ipc.sock')],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
