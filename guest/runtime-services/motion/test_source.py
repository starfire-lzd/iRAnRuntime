# SPDX-License-Identifier: GPL-3.0-or-later
"""运动数据源的独立订阅、断线重放与可停止读取线程。"""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SOURCE = Path(__file__).with_name('source.m')


@unittest.skipUnless(platform.system() == 'Darwin', '需要 macOS Foundation')
class MotionSourceTest(unittest.TestCase):
    def test_subscriptions_reconnect_and_stop(self):
        harness = r'''
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>
#include <errno.h>
#include <poll.h>
#include <string.h>
#import "SOURCE_HEADER"
#include "IPC_HEADER"
static pthread_mutex_t networkLock = PTHREAD_MUTEX_INITIALIZER;
static int nextConnection = -1;
static unsigned connections;
static dispatch_semaphore_t events, callbackStopped;
static NSMutableArray *reports;
static BOOL stopInsideCallback;
int runtime_connect_unix(const char *path) {
    NSCAssert(!strcmp(path, "/private/var/tmp/hl-location"), @"shared hardware endpoint");
    pthread_mutex_lock(&networkLock);
    int fd = nextConnection;
    nextConnection = -1;
    if (fd >= 0) ++connections;
    pthread_mutex_unlock(&networkLock);
    if (fd < 0) errno = ENOENT;
    return fd;
}
static int prepare(void) {
    int pair[2];
    NSCAssert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, @"socketpair");
    int value = 1;
    setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &value, sizeof value);
    setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &value, sizeof value);
    pthread_mutex_lock(&networkLock);
    nextConnection = pair[0];
    pthread_mutex_unlock(&networkLock);
    return pair[1];
}
static void await(dispatch_semaphore_t semaphore) {
    NSCAssert(dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, @"source event arrived");
}
static void receiveEvent(int kind, const double *values) {
    NSCAssert(!pthread_main_np(), @"hardware callbacks stay off main");
    NSMutableArray *sample = [NSMutableArray new];
    for (int i = 0; i < 32; ++i) [sample addObject:@(values[i])];
    @synchronized(reports) { [reports addObject:@{@"kind": @(kind), @"values": sample}]; }
    dispatch_semaphore_signal(events);
    if (stopInsideCallback) {
        runtime_motion_source_stop();
        dispatch_semaphore_signal(callbackStopped);
    }
}
static NSDictionary *take(int kind) {
    await(events);
    NSDictionary *report;
    @synchronized(reports) { report = reports.firstObject; [reports removeObjectAtIndex:0]; }
    NSCAssert([report[@"kind"] intValue] == kind, @"event kind");
    return report;
}
static void sendJSON(int fd, NSDictionary *value) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];
    NSCAssert(runtime_write_all(fd, bytes.bytes, bytes.length) && runtime_write_all(fd, "\n", 1), @"hardware event");
}
static int action(int fd) {
    NSMutableData *bytes = [NSMutableData new];
    for (;;) {
        struct pollfd ready = {.fd = fd, .events = POLLIN};
        NSCAssert(poll(&ready, 1, 2000) > 0, @"hardware request arrived");
        unsigned char byte;
        NSCAssert(read(fd, &byte, 1) == 1, @"request byte");
        if (byte == '\n') break;
        [bytes appendBytes:&byte length:1];
    }
    NSDictionary *value = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
    return [value[@"action"] intValue];
}
static void closed(int fd) {
    struct pollfd ready = {.fd = fd, .events = POLLIN};
    NSCAssert(poll(&ready, 1, 250) > 0, @"blocked reader woke immediately");
    unsigned char byte;
    NSCAssert(read(fd, &byte, 1) == 0, @"source connection closed");
    close(fd);
}
int main(void) {
    @autoreleasepool {
        events = dispatch_semaphore_create(0);
        callbackStopped = dispatch_semaphore_create(0);
        reports = [NSMutableArray new];
        NSCAssert(runtime_motion_source_start(NULL) == EINVAL, @"callback required");
        int host = prepare();
        sendJSON(host, @{@"kind": @1, @"motion": @YES, @"altimeter": @NO});
        NSCAssert(runtime_motion_source_start(receiveEvent) == 0, @"start");
        NSArray *available = take(1)[@"values"];
        NSCAssert([available[0] boolValue] && ![available[1] boolValue], @"real hardware capabilities");
        NSCAssert(runtime_motion_source_start(receiveEvent) == 0 && connections == 1, @"idempotent start");
        runtime_motion_source_update(true, true);
        NSCAssert(action(host) == 10 && action(host) == 12, @"aggregate enable");
        runtime_motion_source_update(true, true);
        struct pollfd duplicate = {.fd = host, .events = POLLIN};
        NSCAssert(poll(&duplicate, 1, 50) == 0, @"unchanged aggregate stays subscribed");
        NSMutableArray *motion = [NSMutableArray new];
        for (int value = 1; value <= 24; ++value) [motion addObject:@(value)];
        sendJSON(host, @{@"kind": @5, @"motion": motion});
        NSArray *sample = take(5)[@"values"];
        NSCAssert([[sample subarrayWithRange:NSMakeRange(0,24)] isEqual:motion] && [sample[24] doubleValue] == 0, @"motion order preserved");
        sendJSON(host, @{@"kind": @6, @"altimeter": @[@1013.25, @45.25]});
        sample = take(6)[@"values"];
        NSCAssert([sample[0] doubleValue] == 1013.25 && [sample[1] doubleValue] == 45.25, @"pressure in hPa and sensor timestamp");
        sendJSON(host, @{@"kind": @7, @"light": @[@7, @8]});
        sample = take(7)[@"values"];
        NSCAssert([sample[0] doubleValue] == 7 && [sample[1] doubleValue] == 8, @"light order");
        sendJSON(host, @{@"kind": @2, @"fix": @[@1,@2,@3,@4,@5,@6,@7,@8,@9,@10,@11]});
        NSCAssert(dispatch_semaphore_wait(events, dispatch_time(DISPATCH_TIME_NOW, 50*NSEC_PER_MSEC)) != 0, @"no position ownership");
        close(host);
        sample = take(1)[@"values"];
        NSCAssert([sample[0] doubleValue] == 0 && [sample[1] doubleValue] == 0, @"disconnect clears capabilities");
        host = prepare();
        sendJSON(host, @{@"kind": @1, @"motion": @YES, @"altimeter": @YES});
        NSCAssert(action(host) == 10 && action(host) == 12, @"reconnect restores demand");
        available = take(1)[@"values"];
        NSCAssert([available[0] boolValue] && [available[1] boolValue], @"new hardware state");
        runtime_motion_source_update(false, false);
        NSCAssert(action(host) == 11 && action(host) == 13, @"aggregate release");
        sendJSON(host, @{@"kind": @5, @"motion": motion});
        NSCAssert(dispatch_semaphore_wait(events, dispatch_time(DISPATCH_TIME_NOW, 50*NSEC_PER_MSEC)) != 0, @"released subscription ignores late data");
        NSDate *start = NSDate.date;
        runtime_motion_source_stop(); runtime_motion_source_stop();
        NSCAssert(-start.timeIntervalSinceNow < 0.25, @"stop wakes blocked read");
        closed(host);
        NSCAssert(dispatch_semaphore_wait(events, dispatch_time(DISPATCH_TIME_NOW, 50*NSEC_PER_MSEC)) != 0, @"no callback after stop");
        // Stop from a reader callback must not join itself or block a later start.
        host = prepare();
        stopInsideCallback = YES;
        sendJSON(host, @{@"kind": @1, @"motion": @YES, @"altimeter": @NO});
        NSCAssert(runtime_motion_source_start(receiveEvent) == 0, @"restart");
        take(1); await(callbackStopped); closed(host);
        stopInsideCallback = NO;
        NSCAssert(runtime_motion_source_start(receiveEvent) == 0, @"start without host");
        start = NSDate.date;
        runtime_motion_source_stop();
        NSCAssert(-start.timeIntervalSinceNow < 0.25, @"stop wakes reconnect wait");
    }
    return 0;
}
'''.replace('SOURCE_HEADER', str(SOURCE.with_name('source.h'))).replace('IPC_HEADER', str(ROOT / 'guest/ipc/unix.h'))
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'check.m').write_text(harness)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Wextra', '-Werror',
                            '-Druntime_connect_unix=runtime_test_original_connect', '-c',
                            str(ROOT / 'guest/ipc/unix.c'), '-o', str(work / 'unix.o')], check=True, capture_output=True)
            subprocess.run(['ar', 'rcs', str(work / 'libruntime-ipc.a'), str(work / 'unix.o')], check=True, capture_output=True)
            subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror',
                            '-framework', 'Foundation', str(SOURCE), str(work / 'check.m'),
                            str(work / 'libruntime-ipc.a'), '-o', str(work / 'check')], check=True, capture_output=True)
            subprocess.run([str(work / 'check')], check=True, capture_output=True, timeout=15)
