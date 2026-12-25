# SPDX-License-Identifier: GPL-3.0-or-later
"""Android 定位源的真实双向流、需求聚合与连接生命周期。"""
from pathlib import Path
import platform
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SOURCE = Path(__file__).with_name('source.m')


@unittest.skipUnless(platform.system() == 'Darwin', '需要 macOS Foundation')
class LocationSourceTest(unittest.TestCase):
    def test_hardware_source(self):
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
int runtime_connect_unix(const char *path) {
    NSCAssert(!strcmp(path, "/private/var/tmp/hl-location"), @"dedicated hardware endpoint");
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
static void sendJSON(int fd, NSDictionary *value) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:value options:0 error:NULL];
    NSCAssert(runtime_write_all(fd, bytes.bytes, bytes.length) && runtime_write_all(fd, "\n", 1), @"host event");
}
static BOOL lastBackground;
static int action(int fd) {
    NSMutableData *bytes = [NSMutableData new];
    for (;;) {
        struct pollfd ready = {.fd = fd, .events = POLLIN};
        NSCAssert(poll(&ready, 1, 2000) > 0, @"subscription command arrived");
        unsigned char byte;
        NSCAssert(read(fd, &byte, 1) == 1, @"subscription byte");
        if (byte == '\n') break;
        [bytes appendBytes:&byte length:1];
    }
    NSDictionary *value = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
    lastBackground = [value[@"background"] boolValue];
    return [value[@"action"] intValue];
}
static void await(dispatch_semaphore_t semaphore) {
    NSCAssert(dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0, @"source event arrived");
}
int main(void) {
    @autoreleasepool {
        NSCAssert(runtime_location_source_state()[@"authorization"] == nil, @"unknown permission is not invented");
        int host = prepare();
        sendJSON(host, @{@"kind": @1, @"authorization": @0, @"enabled": @YES, @"precise": @NO, @"compass": @YES});
        dispatch_queue_t callbacks = dispatch_queue_create("test.location.events", DISPATCH_QUEUE_SERIAL);
        dispatch_semaphore_t events = dispatch_semaphore_create(0);
        __block NSDictionary *last;
        NSCAssert(runtime_location_source_start(callbacks, ^(NSDictionary *event) {
            last = event;
            dispatch_semaphore_signal(events);
        }) == 0, @"start");
        await(events);
        NSCAssert([runtime_location_source_state()[@"connected"] boolValue], @"synchronous initial state");
        NSCAssert([runtime_location_source_state()[@"authorization"] intValue] == 0, @"real initial permission");
        NSCAssert(runtime_location_source_start(callbacks, ^(NSDictionary *event) { (void)event; }) == 0 && connections == 1, @"one reader");
        runtime_location_source_request_authorization();
        NSCAssert(action(host) == 3, @"permission request");
        runtime_location_source_request_authorization();
        struct pollfd duplicate = {.fd = host, .events = POLLIN};
        NSCAssert(poll(&duplicate, 1, 50) == 0, @"permission request stays singular");
        sendJSON(host, @{@"kind": @1, @"authorization": @4, @"enabled": @YES, @"precise": @YES, @"compass": @YES});
        await(events);
        NSCAssert([runtime_location_source_state()[@"authorization"] intValue] == 4, @"permission update cached");
        runtime_location_source_update(true, true, true);
        NSCAssert(action(host) == 4 && lastBackground, @"background demand is explicit");
        NSCAssert(action(host) == 7, @"heading demand");
        runtime_location_source_update(true, true, true);
        NSCAssert(poll(&duplicate, 1, 50) == 0, @"unchanged aggregate does not resubscribe");
        runtime_location_source_update(true, true, false);
        NSCAssert(action(host) == 4 && !lastBackground, @"background demand can stop without losing location");
        runtime_location_source_update(true, true, true);
        NSCAssert(action(host) == 4 && lastBackground, @"background demand restores");
        NSArray *fix = @[@31.2, @121.4, @3, @5, @6, @7, @8, @9, @10, @1000, @0, @0, @3];
        NSDictionary *metadata = @{@"provider": @"gps", @"source": @1};
        sendJSON(host, @{@"kind": @2, @"fix": fix, @"meta": metadata});
        await(events);
        NSCAssert([last[@"fix"] isEqual:fix] && [last[@"meta"] isEqual:metadata], @"real position and metadata");
        NSArray *heading = @[@12, @13, @1, @2, @3, @4, @1000];
        sendJSON(host, @{@"kind": @4, @"fix": heading});
        await(events);
        NSCAssert([last[@"kind"] intValue] == 4 && [last[@"fix"] isEqual:heading], @"independent heading");
        NSArray *sample = @[@12.5, @-4, @31, @-0.5, @0, @3.25];
        sendJSON(host, @{@"kind": @4, @"fix": heading, @"magnetometer": sample, @"magnetometerTime": @999.98});
        await(events);
        NSCAssert([last[@"magnetometer"] isEqual:sample] && [last[@"magnetometerTime"] isEqual:@999.98], @"paired bias");
        sendJSON(host, @{@"kind": @4, @"fix": heading});
        await(events);
        NSCAssert(!last[@"magnetometer"], @"no bias carried into a missing sample");
        // Motion reports belong to the existing CoreMotion connection.
        sendJSON(host, @{@"kind": @5, @"motion": @[@1, @2, @3]});
        NSCAssert(dispatch_semaphore_wait(events, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC)) != 0, @"no motion ownership");
        close(host);
        await(events);
        NSDictionary *offline = runtime_location_source_state();
        NSCAssert(![offline[@"connected"] boolValue] && [offline[@"authorization"] intValue] == 4, @"disconnect preserves actual permission");
        host = prepare();
        sendJSON(host, @{@"kind": @1, @"authorization": @2, @"enabled": @YES, @"precise": @NO, @"compass": @YES});

        await(events);
        NSCAssert([runtime_location_source_state()[@"authorization"] intValue] == 2, @"reconnect permission is current");
        duplicate.fd = host;
        NSCAssert(poll(&duplicate, 1, 50) == 0, @"denied reconnect cannot replay old subscriptions");
        sendJSON(host, @{@"kind": @2, @"fix": fix});
        sendJSON(host, @{@"kind": @1, @"authorization": @4, @"enabled": @YES});
        await(events);
        NSCAssert([last[@"kind"] intValue] == 1, @"discard fix while denied");
        NSCAssert(action(host) == 4 && lastBackground && action(host) == 7, @"restore after grant");
        runtime_location_source_update(false, false, false);
        NSCAssert(action(host) == 5 && action(host) == 8, @"release hardware demands");
        runtime_location_source_stop(); runtime_location_source_stop();
        struct pollfd stopped = {.fd = host, .events = POLLIN};
        NSCAssert(poll(&stopped, 1, 500) > 0, @"stop closes peer");
        unsigned char byte;
        NSCAssert(read(host, &byte, 1) == 0, @"stop releases reader");
        close(host);
        NSCAssert(![runtime_location_source_state()[@"connected"] boolValue], @"stopped source");
        host = prepare();
        sendJSON(host, @{@"kind": @1, @"authorization": @4, @"enabled": @YES, @"precise": @YES});
        NSCAssert(runtime_location_source_start(callbacks, ^(NSDictionary *event) {
            last = event; dispatch_semaphore_signal(events);
        }) == 0, @"restart");
        await(events);
        runtime_location_source_stop();
        close(host);
        // The source can precede the Android listener during normal startup.
        NSCAssert(runtime_location_source_start(callbacks, ^(NSDictionary *event) {
            last = event; dispatch_semaphore_signal(events);
        }) == 0, @"start without host");
        NSCAssert(runtime_location_source_state()[@"authorization"] == nil, @"first state remains unknown");
        runtime_location_source_request_authorization();
        runtime_location_source_update(true, false, false);
        host = prepare();
        sendJSON(host, @{@"kind": @1, @"authorization": @0, @"enabled": @YES, @"precise": @NO});
        NSCAssert(action(host) == 3, @"authorization precedes deferred demand");
        await(events);
        runtime_location_source_stop();
        close(host);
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
