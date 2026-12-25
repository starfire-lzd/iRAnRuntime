// SPDX-License-Identifier: GPL-3.0-or-later
// Native ACCTransport byte-transport bridge. CoreAccessories/accessoryd owns
// iAP2 link, identification and authentication; this helper only carries the
// raw RFCOMM byte stream between /dev/idroid-bt and the Bluetooth Classic iAP2
// protocol endpoint registered with ACCTransportClient.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <poll.h>
#include <errno.h>
#include "service.h"
#include "../../../app/src/main/cpp/kernel/hostlink/protocol.h"

static const char* kLogPath = "/private/var/tmp/runtime-acc-transport.log";

static void accLog(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString* line = [NSString stringWithFormat:@"[ACCTransport] %@\n", body];
    const char* utf8 = line.UTF8String;
    fprintf(stderr, "%s", utf8);
    fflush(stderr);
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { write(fd, utf8, strlen(utf8)); close(fd); }
}

static int gBtFd = -1;
static int gWake[2] = {-1, -1};
static pthread_t gThread;
static BOOL gRunning;
static uint64_t gGeneration;
static id gClient;
static void *gFramework;
static NSString *gConnection, *gEndpoint;
static pthread_mutex_t gBtLock = PTHREAD_MUTEX_INITIALIZER;

static BOOL waitBt(int fd, short events) {
    struct pollfd fds[2] = {{gWake[0], POLLIN, 0}, {fd, events, 0}};
    int result;
    do { result = poll(fds, fd < 0 ? 1 : 2, fd < 0 ? 1000 : -1); }
    while (result < 0 && errno == EINTR);
    return result >= 0 && !fds[0].revents;
}

static BOOL writeAll(int fd, const uint8_t* bytes, size_t length) {
    size_t off = 0;
    while (off < length) {
        ssize_t w = write(fd, bytes + off, length - off);
        if (w > 0) { off += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && waitBt(fd, POLLOUT)) continue;
        return NO;
    }
    return YES;
}

static void destroyStream(void) {
    pthread_mutex_lock(&gBtLock);
    ++gGeneration;
    gBtFd = -1;
    pthread_mutex_unlock(&gBtLock);
    if (gEndpoint) ((void(*)(id, SEL, id))objc_msgSend)(gClient,
        sel_registerName("destroyEndpointWithUUID:"), gEndpoint);
    if (gConnection) ((void(*)(id, SEL, id))objc_msgSend)(gClient,
        sel_registerName("destroyConnectionWithUUID:"), gConnection);
    gEndpoint = nil;
    gConnection = nil;
}

// Private peer metadata confirms incoming RFCOMM attachment before ACC sees its bytes.
static BOOL attachStream(NSString *address) {
    pthread_mutex_lock(&gBtLock);
    uint64_t generation = gGeneration;
    pthread_mutex_unlock(&gBtLock);
    NSString* connUUID = ((id(*)(id, SEL, int, id))objc_msgSend)(
        gClient, sel_registerName("createConnectionWithType:andIdentifier:"), 2, address);
    accLog(@"bluetooth connection uuid=%@", connUUID);
    gConnection = connUUID;
    if (!connUUID) { return NO; }

    void (^outHandler)(id, id, id) = ^(id first, id second, id third) {
        id obj = [third isKindOfClass:[NSData class]] ? third
                : ([second isKindOfClass:[NSData class]] ? second
                : ([first isKindOfClass:[NSData class]] ? first : nil));
        if (!obj) {
            accLog(@"acc->bt args %@ | %@ | %@",
                   [first isKindOfClass:[NSObject class]] ? first : (id)@"?",
                   [second isKindOfClass:[NSObject class]] ? second : (id)@"?",
                   [third isKindOfClass:[NSObject class]] ? third : (id)@"?");
            return;
        }
        NSData* data = (NSData*)obj;
        if (!data.length) return;
        pthread_mutex_lock(&gBtLock);
        int fd = generation == gGeneration ? gBtFd : -1;
        BOOL ok = NO;
        if (fd >= 0) ok = writeAll(fd, data.bytes, data.length);
        pthread_mutex_unlock(&gBtLock);
        accLog(@"acc->bt bytes=%lu ok=%d hex=%@", (unsigned long)data.length, ok,
               data.length <= 64 ? data : [data subdataWithRange:NSMakeRange(0, 64)]);
    };
    SEL createEndpoint = sel_registerName("createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:");
    NSString* endpoint = ((id(*)(id, SEL, int, int, id, id, id, BOOL))objc_msgSend)(
        gClient, createEndpoint, 2, 4, address, outHandler, connUUID, YES);
    accLog(@"iAP2 endpoint uuid=%@", endpoint);
    gEndpoint = endpoint;
    if (!endpoint) { return NO; }
    return YES;
}

static void* readThread(void* raw) {
    (void)raw;
    @autoreleasepool {
        for (;;) {
            if (!waitBt(-1, 0)) break;
            int fd = open("/dev/idroid-bt", O_RDWR | O_NONBLOCK);
            if (fd < 0) continue;
            if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) < 0) { close(fd); continue; }
            pthread_mutex_lock(&gBtLock);
            ++gGeneration;
            gBtFd = fd;
            pthread_mutex_unlock(&gBtLock);
            accLog(@"opened /dev/idroid-bt fd=%d", fd);
            uint8_t metadata[HL_BLUETOOTH_PEER_MIN_BYTES];
            size_t metadataLength = 0;
            while (waitBt(fd, POLLIN)) {
                uint8_t buf[8192];
                ssize_t r = read(fd, buf, sizeof buf);
                if (r > 0) {
                    @autoreleasepool {
                        size_t offset = 0;
                        if (!gEndpoint) {
                            size_t bytes = sizeof metadata - metadataLength;
                            if (bytes > (size_t)r) bytes = (size_t)r;
                            memcpy(metadata + metadataLength, buf, bytes);
                            metadataLength += bytes;
                            offset = bytes;
                            if (metadataLength != sizeof metadata) continue;
                            HL_BluetoothPeer peer;
                            if (!hl_read_BluetoothPeer(metadata, sizeof metadata, &peer)) break;
                            NSString *address = [NSString stringWithFormat:@"%02X:%02X:%02X:%02X:%02X:%02X",
                                (unsigned)((peer.address >> 40) & 255), (unsigned)((peer.address >> 32) & 255),
                                (unsigned)((peer.address >> 24) & 255), (unsigned)((peer.address >> 16) & 255),
                                (unsigned)((peer.address >> 8) & 255), (unsigned)(peer.address & 255)];
                            if (!attachStream(address)) break;
                        }
                        if (offset == (size_t)r) continue;
                        NSData* data = [NSData dataWithBytes:buf + offset length:(NSUInteger)r - offset];
                        ((BOOL(*)(id, SEL, id, id))objc_msgSend)(gClient,
                            sel_registerName("processIncomingData:forEndpointWithUUID:"), data, gEndpoint);
                    }
                } else if (r < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
                    continue;
                } else break;
            }
            destroyStream();
            close(fd);
        }
    }
    return NULL;
}

int runtime_acc_start(void) {
    if (gRunning) return 0;
    @autoreleasepool {
        if (!gFramework) gFramework = dlopen("/System/Library/PrivateFrameworks/CoreAccessories.framework/CoreAccessories", RTLD_NOW | RTLD_GLOBAL);
        accLog(@"start pid=%d dlopen=%s", getpid(), gFramework ? "ok" : (dlerror() ?: "unknown"));
        Class clientClass = NSClassFromString(@"ACCTransportClient");
        id client = ((id(*)(id, SEL))objc_msgSend)(clientClass, sel_registerName("sharedClient"));
        if (!client) { accLog(@"sharedClient missing"); return ENODEV; }
        if (pipe(gWake) < 0) return errno;
        gClient = client;
        int error = pthread_create(&gThread, NULL, readThread, NULL);
        if (error) { runtime_acc_stop(); return error; }
        gRunning = YES;
        accLog(@"bridge running");
    }
    return 0;
}

void runtime_acc_stop(void) {
    if (gWake[1] >= 0) {
        char wake = 1;
        (void)write(gWake[1], &wake, 1);
    }
    if (gRunning) pthread_join(gThread, NULL);
    gClient = nil;
    gRunning = NO;
    for (int i = 0; i < 2; ++i) {
        if (gWake[i] >= 0) close(gWake[i]);
        gWake[i] = -1;
    }
}

#ifndef RUNTIME_BUILTIN_SERVICE
int main(void) {
    @autoreleasepool {
        int error = runtime_acc_start();
        if (error) return error;
        [[NSRunLoop currentRunLoop] run];
        runtime_acc_stop();
    }
    return 0;
}
#endif
