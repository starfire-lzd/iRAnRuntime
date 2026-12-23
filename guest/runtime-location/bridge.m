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
static int connection = -1, auth = 1, services, precise, hasCompass, hasMotion, hasAltimeter;
static BOOL connected, wantsLocation, wantsCompass, wantsMotion, wantsAltimeter, wantsPermission, haveFix;
static double latest[13];
static void commandLocked(int action) {
    char command[40]; int length = snprintf(command, sizeof command, "{\"action\":%d}\n", action);
    if (connection >= 0) write(connection, command, length);
}
void iosruntime_motion_event(int kind, const double *values);
static void consume(NSDictionary *event) {
    int kind = [event[@"kind"] intValue];
    if (kind == 1) {
        pthread_mutex_lock(&connectionLock);
        auth = [event[@"authorization"] intValue]; services = [event[@"enabled"] boolValue];
        precise = [event[@"precise"] boolValue]; hasCompass = [event[@"compass"] boolValue];
        hasMotion = [event[@"motion"] boolValue]; hasAltimeter = [event[@"altimeter"] boolValue];
        if (auth != 4) haveFix = NO;
        connected = YES; pthread_cond_broadcast(&ready);
        pthread_mutex_unlock(&connectionLock);
        dispatch_async(dispatch_get_main_queue(), ^{ iosruntime_location_event(1, NULL); });
        return;
    }
    const char *arrayKey = (kind == 2 || kind == 4) ? "fix" : kind == 5 ? "motion" : kind == 6 ? "altimeter" : kind == 7 ? "light" : NULL;
    if (!arrayKey) return;
    NSArray *values = event[@(arrayKey)];
    if (![values isKindOfClass:NSArray.class]) return;
    if (kind == 2 || kind == 4) {
        double fix[13] = {0};
        unsigned expected = kind == 2 ? 11 : 7;
        if (values.count < expected || values.count > 13) return;
        unsigned count = (unsigned)MIN(values.count, (NSUInteger)13);
        for (unsigned i=0;i<count;++i) fix[i] = [values[i] doubleValue];
        NSDictionary *meta = [event[@"meta"] isKindOfClass:NSDictionary.class] ? event[@"meta"] : nil;
        if (kind == 2) {
            if (meta) {
                if (count < 12) fix[11] = [meta[@"accessory"] boolValue] ? 1 : 0;
                if (count < 13) fix[12] = [meta[@"source"] intValue];
            }
            pthread_mutex_lock(&connectionLock);
            memcpy(latest, fix, sizeof latest); haveFix = YES;
            pthread_mutex_unlock(&connectionLock);
            fprintf(stderr, "RuntimeLocation received fix accuracy=%.1f time=%.0f simulated=%d accessory=%d source=%.0f",
                    fix[3], fix[9], fix[10] != 0, fix[11] != 0, fix[12]);
            if (meta)
                fprintf(stderr, " provider=%s sats=%d/%d cn0=%.1f/%.1f mask=%d satInfo=%lu raw=%lu clock=%d",
                        [meta[@"provider"] UTF8String] ?: "-", [meta[@"gnssUsed"] intValue],
                        [meta[@"gnssVisible"] intValue], [meta[@"gnssMaxCn0"] doubleValue],
                        [meta[@"gnssMeanCn0"] doubleValue], [meta[@"gnssMask"] intValue],
                        (unsigned long)[meta[@"gnssSatellites"] count],
                        (unsigned long)[meta[@"gnssMeasurements"] count],
                        meta[@"gnssClock"] != nil);
            fprintf(stderr, "\n");
        }
        NSData *payload = [NSData dataWithBytes:fix length:sizeof fix];
        NSDictionary *metaCopy = meta ? [meta copy] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ iosruntime_location_event_meta(2, payload.bytes, metaCopy); });
        return;
    }
    unsigned count = (unsigned)MIN(values.count, (NSUInteger)32);
    double extra[32] = {0};
    for (unsigned i=0;i<count;++i) extra[i] = [values[i] doubleValue];
    NSData *payload = [NSData dataWithBytes:extra length:count * sizeof(double)];
    dispatch_async(dispatch_get_main_queue(), ^{ iosruntime_motion_event(kind, payload.bytes); });
}
static void *receive(void *unused) {
    (void)unused;
    for (;;) {
        @autoreleasepool {
            int fd = socket(AF_INET, SOCK_STREAM, 0);
            int flag = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, sizeof flag);
            struct sockaddr_in address = {.sin_len=sizeof(address), .sin_family=AF_INET,
                .sin_port=htons(37979)};
            inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
            if (fd < 0 || connect(fd, (void *)&address, sizeof address)) {
                if (fd >= 0) close(fd); sleep(1); continue;
            }
            FILE *input = fdopen(fd, "r");
            pthread_mutex_lock(&connectionLock); connection = fd;
            if (wantsPermission) commandLocked(Request);
            if (wantsLocation) commandLocked(Start);
            if (wantsCompass) commandLocked(CompassOn);
            if (wantsMotion) commandLocked(MotionOn);
            if (wantsAltimeter) commandLocked(AltimeterOn);
            pthread_mutex_unlock(&connectionLock);
            char line[65536];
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
            if (action == MotionOn || action == MotionOff) wantsMotion = action == MotionOn;
            if (action == AltimeterOn || action == AltimeterOff) wantsAltimeter = action == AltimeterOn;
            if (action == Request) wantsPermission = YES;
            commandLocked(action); break;
    }
    pthread_mutex_unlock(&connectionLock); return result;
}
int iosruntime_motion_available(int kind) {
    ensureConnection(); pthread_mutex_lock(&connectionLock);
    int result = kind == 5 ? hasMotion : kind == 6 ? hasAltimeter : 0;
    pthread_mutex_unlock(&connectionLock); return result;
}
int iosruntime_motion_request(int action) {
    return request(action);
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
