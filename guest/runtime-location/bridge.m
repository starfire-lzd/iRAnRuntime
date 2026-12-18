// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <pthread.h>
#include <errno.h>
#define IOSRUNTIME_NATIVE_CORELOCATION 1
#include "../location.m"

static pthread_mutex_t connectionLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t ready = PTHREAD_COND_INITIALIZER;
static int connection = -1, auth = 1, services, precise, hasCompass;
static BOOL connected, wantsLocation, wantsCompass, wantsPermission, haveFix;
static double latest[11];
static void commandLocked(int action) {
    char command[40]; int length = snprintf(command, sizeof command, "{\"action\":%d}\n", action);
    if (connection >= 0) write(connection, command, length);
}
static void consume(NSDictionary *event) {
    int kind = [event[@"kind"] intValue];
    double fix[11] = {0};
    pthread_mutex_lock(&connectionLock);
    if (kind == 1) {
        auth = [event[@"authorization"] intValue]; services = [event[@"enabled"] boolValue];
        precise = [event[@"precise"] boolValue]; hasCompass = [event[@"compass"] boolValue];
        if (auth != 4) haveFix = NO;
        connected = YES; pthread_cond_broadcast(&ready);
    } else {
        NSArray *values = event[@"fix"];
        if (![values isKindOfClass:NSArray.class] || values.count != 11) {
            pthread_mutex_unlock(&connectionLock); return;
        }
        for (unsigned i=0;i<11;++i) fix[i] = [values[i] doubleValue];
        if (kind == 2) { memcpy(latest, fix, sizeof latest); haveFix = YES; }
    }
    pthread_mutex_unlock(&connectionLock);
    NSData *payload = [NSData dataWithBytes:fix length:sizeof fix];
    dispatch_async(dispatch_get_main_queue(), ^{
        iosruntime_location_event(kind, payload.bytes);
    });
    if (kind == 2) fprintf(stderr, "RuntimeLocation received fix accuracy=%.1f time=%.0f\n", fix[3], fix[9]);
}
static void *receive(void *unused) {
    (void)unused;
    for (;;) {
        @autoreleasepool {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            int flag = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, sizeof flag);
            struct sockaddr_in address = {.sin_len=sizeof(address), .sin_family=AF_INET,
                .sin_port=htons(37879)};
            inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
            if (fd < 0 || connect(fd, (void *)&address, sizeof address)) {
                if (fd >= 0) close(fd); sleep(1); continue;
            }
            FILE *input = fdopen(fd, "r");
            pthread_mutex_lock(&connectionLock); connection = fd;
            if (wantsPermission) commandLocked(Request);
            if (wantsLocation) commandLocked(Start);
            if (wantsCompass) commandLocked(CompassOn);
            pthread_mutex_unlock(&connectionLock);
            char line[4096];
            while (fgets(line, sizeof line, input)) {
                @autoreleasepool {
                    NSData *data = [NSData dataWithBytes:line length:strlen(line)];
                    id event = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                    if ([event isKindOfClass:NSDictionary.class]) consume(event);
                }
            }
            pthread_mutex_lock(&connectionLock);
            connection = -1; connected = NO; auth = 1; haveFix = NO;
            pthread_mutex_unlock(&connectionLock);
            fclose(input);
            dispatch_async(dispatch_get_main_queue(), ^{ iosruntime_location_event(1, NULL); });
        }
        sleep(1);
    }
    return NULL;
}
static void ensureConnection(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pthread_t thread; pthread_create(&thread, NULL, receive, NULL); pthread_detach(thread);
        struct timespec until; clock_gettime(CLOCK_REALTIME, &until); until.tv_sec += 2;
        pthread_mutex_lock(&connectionLock);
        while (!connected) if (pthread_cond_timedwait(&ready, &connectionLock, &until)) break;
        pthread_mutex_unlock(&connectionLock);
    });
}
static int request(int action) {
    ensureConnection(); pthread_mutex_lock(&connectionLock);
    int result = 0;
    switch (action) {
        case Authorization: result = auth; break;
        case Services: result = services; break;
        case Precise: result = precise; break;
        case HasCompass: result = hasCompass; break;
        default:
            if (action == Start || action == Stop) wantsLocation = action == Start;
            if (action == CompassOn || action == CompassOff) wantsCompass = action == CompassOn;
            if (action == Request) wantsPermission = YES;
            commandLocked(action); break;
    }
    pthread_mutex_unlock(&connectionLock); return result;
}
static bool cached(double *value) {
    ensureConnection(); pthread_mutex_lock(&connectionLock);
    BOOL ok = haveFix && services && auth == 4 &&
        NSDate.date.timeIntervalSince1970 - latest[9] < 120;
    if (ok) memcpy(value, latest, sizeof latest);
    pthread_mutex_unlock(&connectionLock); return ok;
}
__attribute__((constructor)) static void bindLocation(void) {
    iosruntime_location_request = request;
    iosruntime_cached_location = cached;
    fprintf(stderr, "RuntimeLocation CoreLocation bridge loaded\n");
}
