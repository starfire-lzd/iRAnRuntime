# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest


class AccLifecycleTest(unittest.TestCase):
    def test_stop_wakes_reader_and_releases_endpoints_across_restart(self):
        source = Path(__file__).with_name('main.m')
        harness = r'''
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <stdarg.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdatomic.h>
static atomic_int peer = -1;
static atomic_int received, endpoints, connections;
static int testOpen(const char *path, int flags, ...) {
    if (!strcmp(path, "/dev/idroid-bt")) return dup(atomic_load(&peer));
    return open("/dev/null", flags, 0600);
}
@interface ACCTransportClient : NSObject
@end
@implementation ACCTransportClient
+ (id)sharedClient { static id client; if (!client) client = [self new]; return client; }
- (id)createConnectionWithType:(int)type andIdentifier:(id)identifier {
    (void)type; (void)identifier; atomic_fetch_add(&connections, 1); return @"connection";
}
- (id)createEndpointWithTransportType:(int)type andProtocol:(int)protocol
    andIdentifier:(id)identifier andDataOutHandler:(id)handler
    forConnectionWithUUID:(id)connection publishConnection:(BOOL)publish {
    (void)type; (void)protocol; (void)identifier; (void)handler; (void)connection; (void)publish;
    atomic_fetch_add(&endpoints, 1); return @"endpoint";
}
- (BOOL)processIncomingData:(NSData *)data forEndpointWithUUID:(id)endpoint {
    (void)endpoint; atomic_fetch_add(&received, (int)data.length); return YES;
}
- (void)destroyEndpointWithUUID:(id)endpoint { (void)endpoint; atomic_fetch_sub(&endpoints, 1); }
- (void)destroyConnectionWithUUID:(id)connection { (void)connection; atomic_fetch_sub(&connections, 1); }
@end
#define RUNTIME_BUILTIN_SERVICE
#define open testOpen
#include "SOURCE"
#undef open
int main(void) {
    @autoreleasepool {
        for (int round = 0; round < 3; ++round) {
            int fds[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds)) return 1;
            peer = fds[0];
            if (runtime_acc_start() || runtime_acc_start()) return 2;
            HL_BluetoothPeer metadata = {.magic=HL_BLUETOOTH_MAGIC, .address=0x123456789abc};
            uint8_t packet[HL_BLUETOOTH_PEER_MIN_BYTES + 3];
            hl_write_BluetoothPeer(packet, sizeof packet, &metadata);
            memcpy(packet + HL_BLUETOOTH_PEER_MIN_BYTES, "abc", 3);
            write(fds[1], packet, sizeof packet);
            for (int i = 0; i < 200 && atomic_load(&received) < (round + 1) * 3; ++i) usleep(10000);
            if (atomic_load(&received) != (round + 1) * 3) return 3;
            if (round == 0) {
                int reconnect[2]; if (socketpair(AF_UNIX, SOCK_STREAM, 0, reconnect)) return 5;
                atomic_store(&peer, reconnect[0]);
                close(fds[1]); close(fds[0]);
                fds[0] = reconnect[0]; fds[1] = reconnect[1];
                for (int i = 0; i < 200; ++i) {
                    pthread_mutex_lock(&gBtLock);
                    int active = gBtFd;
                    pthread_mutex_unlock(&gBtLock);
                    if (active < 0) break;
                    usleep(10000);
                }
                memcpy(packet + HL_BLUETOOTH_PEER_MIN_BYTES, "xyz", 3);
                write(fds[1], packet, sizeof packet);
                for (int i = 0; i < 200 && atomic_load(&received) < 6; ++i) usleep(10000);
                if (atomic_load(&received) != 6) return 6;
                atomic_store(&received, 3);
            }
            runtime_acc_stop(); runtime_acc_stop();
            if (atomic_load(&endpoints) || atomic_load(&connections) || gBtFd != -1 || gWake[0] != -1) return 4;
            close(fds[0]); close(fds[1]);
        }
    }
    return 0;
}
'''.replace('SOURCE', str(source))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'test.m').write_text(harness)
            protocol = root / 'protocol.o'
            subprocess.run(['clang', '-c', str(source.parents[2] / '../app/src/main/cpp/kernel/hostlink/protocol.c'),
                            '-o', str(protocol)], check=True)
            subprocess.run(['clang', '-fobjc-arc' , '-fblocks', '-Wall', '-Wextra', '-Werror',
                            str(root / 'test.m'), str(protocol), '-framework', 'Foundation', '-o', str(root / 'test')], check=True)
            subprocess.run([str(root / 'test')], check=True, timeout=15)


if __name__ == '__main__':
    unittest.main()
