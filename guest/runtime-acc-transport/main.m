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
static pthread_mutex_t gBtLock = PTHREAD_MUTEX_INITIALIZER;

static int openBt(void) {
    int fd = open("/dev/idroid-bt", O_RDWR);
    if (fd < 0) accLog(@"open /dev/idroid-bt failed errno=%d", errno);
    else accLog(@"opened /dev/idroid-bt fd=%d", fd);
    return fd;
}

static BOOL writeAll(int fd, const uint8_t* bytes, size_t length) {
    size_t off = 0;
    while (off < length) {
        ssize_t w = write(fd, bytes + off, length - off);
        if (w > 0) { off += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

struct ReadArgs { id client; id endpoint; };

static void* readThread(void* raw) {
    struct ReadArgs* args = (struct ReadArgs*)raw;
    id client = args->client;
    NSString* endpoint = args->endpoint;
    free(args);
    for (;;) {
        int fd = openBt();
        if (fd < 0) { sleep(1); continue; }
        pthread_mutex_lock(&gBtLock);
        gBtFd = fd;
        pthread_mutex_unlock(&gBtLock);
        for (;;) {
            uint8_t buf[8192];
            ssize_t r = read(fd, buf, sizeof buf);
            if (r > 0) {
                NSData* data = [NSData dataWithBytes:buf length:(NSUInteger)r];
                BOOL ok = ((BOOL(*)(id, SEL, id, id))objc_msgSend)(
                    client, sel_registerName("processIncomingData:forEndpointWithUUID:"), data, endpoint);
                accLog(@"bt->acc bytes=%zd ok=%d hex=%@", r, ok,
                       data.length <= 64 ? data : [data subdataWithRange:NSMakeRange(0, 64)]);
            } else if (r == 0) {
                accLog(@"bt link EOF");
                break;
            } else if (errno == EINTR) {
                continue;
            } else {
                accLog(@"bt read error errno=%d", errno);
                break;
            }
        }
        pthread_mutex_lock(&gBtLock);
        if (gBtFd == fd) gBtFd = -1;
        pthread_mutex_unlock(&gBtLock);
        close(fd);
        usleep(100000);
    }
    return NULL;
}

int main(void) {
    @autoreleasepool {
        void* h = dlopen("/System/Library/PrivateFrameworks/CoreAccessories.framework/CoreAccessories", RTLD_NOW | RTLD_GLOBAL);
        accLog(@"start pid=%d dlopen=%s", getpid(), h ? "ok" : (dlerror() ?: "unknown"));
        Class clientClass = NSClassFromString(@"ACCTransportClient");
        id client = ((id(*)(id, SEL))objc_msgSend)(clientClass, sel_registerName("sharedClient"));
        if (!client) { accLog(@"sharedClient missing"); return 1; }
        NSString* connUUID = ((id(*)(id, SEL, int, id))objc_msgSend)(
            client, sel_registerName("createConnectionWithType:andIdentifier:"), 2, @"iosruntime-bluetooth");
        accLog(@"bluetooth connection uuid=%@", connUUID);
        if (!connUUID) return 1;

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
            int fd = gBtFd;
            BOOL ok = NO;
            if (fd >= 0) ok = writeAll(fd, data.bytes, data.length);
            pthread_mutex_unlock(&gBtLock);
            accLog(@"acc->bt bytes=%lu ok=%d hex=%@", (unsigned long)data.length, ok,
                   data.length <= 64 ? data : [data subdataWithRange:NSMakeRange(0, 64)]);
        };
        SEL createEndpoint = sel_registerName("createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:");
        NSString* endpoint = ((id(*)(id, SEL, int, int, id, id, id, BOOL))objc_msgSend)(
            client, createEndpoint, 2, 4, @"iosruntime-carplay-iap2", outHandler, connUUID, YES);
        accLog(@"iAP2 endpoint uuid=%@", endpoint);
        if (!endpoint) return 1;

        pthread_t thread;
        struct ReadArgs* args = (struct ReadArgs*)calloc(1, sizeof *args);
        args->client = client;
        args->endpoint = endpoint;
        if (pthread_create(&thread, NULL, readThread, args) != 0) { accLog(@"read thread failed"); return 1; }
        pthread_detach(thread);
        accLog(@"bridge running");
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
