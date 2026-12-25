// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <assert.h>
#include <errno.h>
static int streams[2], opened;
static int acc_test_open(const char *path, int flags, ...) {
    if (strcmp(path, "/dev/idroid-bt")) return -1;
    if (opened == 2) { errno = ENODEV; return -1; }
    return streams[opened++];
}
#define open acc_test_open
#define RUNTIME_BUILTIN_SERVICE 1
#import "../../guest/runtime-services/acc-transport/main.m"
#undef open

@interface StreamClient : NSObject
@property(nonatomic, strong) NSMutableArray *callbacks;
@property(nonatomic, strong) NSMutableArray *received;
@property(nonatomic, strong) NSMutableArray *endpoints;
@property(nonatomic, strong) NSMutableArray *addresses;
@property(nonatomic) int connections, destroyedEndpoints, destroyedConnections;
@end
@implementation StreamClient
- (id)createConnectionWithType:(int)type andIdentifier:(id)identifier {
    @synchronized(self) { [_addresses addObject:identifier]; return [NSString stringWithFormat:@"connection-%d", ++_connections]; }
}
- (id)createEndpointWithTransportType:(int)type andProtocol:(int)protocol andIdentifier:(id)identifier
        andDataOutHandler:(id)handler forConnectionWithUUID:(id)connection publishConnection:(BOOL)publish {
    @synchronized(self) {
        NSString *endpoint = [@"endpoint-" stringByAppendingString:connection];
        [_endpoints addObject:endpoint];
        [_callbacks addObject:[handler copy]];
        ((void(^)(id,id,id))handler)(nil, nil, [NSData dataWithBytes:"X" length:1]);
        return endpoint;
    }
}
- (BOOL)processIncomingData:(NSData *)data forEndpointWithUUID:(id)endpoint {
    @synchronized(self) {
        assert([_endpoints containsObject:endpoint]);
        [_received addObject:data];
        return YES;
    }
}
- (void)destroyEndpointWithUUID:(id)uuid { @synchronized(self) { ++_destroyedEndpoints; } }
- (void)destroyConnectionWithUUID:(id)uuid { @synchronized(self) { ++_destroyedConnections; } }
@end

static void await(BOOL (^condition)(void)) {
    for (int i = 0; i < 500; ++i) {
        if (condition()) return;
        usleep(10000);
    }
    assert(!"transport lifecycle timed out");
}

int main(void) {
    @autoreleasepool {
        int pairs[2][2];
        for (int i = 0; i < 2; ++i) {
            assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pairs[i]));
            streams[i] = pairs[i][0];
            assert(fcntl(pairs[i][1], F_SETFL, O_NONBLOCK) == 0);
        }
        StreamClient *client = [StreamClient new];
        client.callbacks = [NSMutableArray new]; client.received = [NSMutableArray new];
        client.endpoints = [NSMutableArray new]; client.addresses = [NSMutableArray new];
        gClient = client;
        assert(!pipe(gWake));
        assert(!pthread_create(&gThread, NULL, readThread, NULL));
        gRunning = YES;
        usleep(1200000);
        @synchronized(client) { assert(client.connections == 0); }
        HL_BluetoothPeer peer = {.magic=HL_BLUETOOTH_MAGIC, .address=0x123456789abc};
        uint8_t packet[HL_BLUETOOTH_PEER_MIN_BYTES + 5];
        assert(hl_write_BluetoothPeer(packet, sizeof packet, &peer) == HL_BLUETOOTH_PEER_MIN_BYTES);
        memcpy(packet + HL_BLUETOOTH_PEER_MIN_BYTES, "first", 5);
        assert(write(pairs[0][1], packet, 3) == 3);
        usleep(50000);
        @synchronized(client) { assert(client.connections == 0); }
        assert(write(pairs[0][1], packet + 3, sizeof packet - 3) == sizeof packet - 3);
        await(^BOOL { @synchronized(client) { return client.received.count == 1; } });
        void (^old)(id,id,id);
        @synchronized(client) {
            assert([client.received[0] isEqual:[NSData dataWithBytes:"first" length:5]]);
            old = client.callbacks[0];
        }
        char byte;
        assert(read(pairs[0][1], &byte, 1) == 1 && byte == 'X');
        close(pairs[0][1]);
        await(^BOOL { @synchronized(client) { return client.destroyedConnections == 1; } });
        peer.address = 0xaabbccddeeff;
        uint8_t next[HL_BLUETOOTH_PEER_MIN_BYTES + 6];
        hl_write_BluetoothPeer(next, sizeof next, &peer);
        memcpy(next + HL_BLUETOOTH_PEER_MIN_BYTES, "second", 6);
        assert(write(pairs[1][1], next, sizeof next) == sizeof next);
        await(^BOOL { @synchronized(client) { return client.received.count == 2; } });
        @synchronized(client) {
            assert(client.connections == 2 && client.endpoints.count == 2);
            assert([client.addresses[0] isEqual:@"12:34:56:78:9A:BC"]);
            assert([client.addresses[1] isEqual:@"AA:BB:CC:DD:EE:FF"]);
            assert(![client.endpoints[0] isEqual:client.endpoints[1]]);
            assert([client.received[1] isEqual:[NSData dataWithBytes:"second" length:6]]);
        }
        assert(read(pairs[1][1], &byte, 1) == 1 && byte == 'X');
        old(nil, nil, [NSData dataWithBytes:"stale" length:5]);
        assert(read(pairs[1][1], &byte, 1) == -1 && errno == EAGAIN);
        runtime_acc_stop();
        assert(!gRunning && gBtFd == -1 && !gEndpoint && !gConnection && !gClient);
        assert(client.destroyedConnections == 2 && client.destroyedEndpoints == 2);
        assert(read(pairs[1][1], &byte, 1) == 0);
        close(pairs[1][1]);
    }
    return 0;
}
