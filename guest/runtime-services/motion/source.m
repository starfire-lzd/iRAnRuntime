// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include "source.h"
#include "../../ipc/unix.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static atomic_bool authorized;

bool runtime_motion_authorized(void) {
    return atomic_load(&authorized);
}

enum { MotionOn = 10, MotionOff, AltimeterOn, AltimeterOff };

@interface RuntimeMotionSource : NSObject {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    pthread_t reader;
    BOOL running, readerStarted, wantsMotion, wantsAltimeter;
    int connection;
    void (*event)(int, const double *);
}
- (int)start:(void (*)(int, const double *))handler;
- (void)updateMotion:(BOOL)motion altimeter:(BOOL)altimeter;
- (void)stop;
- (void)read;
@end

static void *readMotion(void *context) {
    @autoreleasepool {
        RuntimeMotionSource *source = (__bridge_transfer RuntimeMotionSource *)context;
        [source read];
    }
    return NULL;
}

@implementation RuntimeMotionSource
- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&lock, NULL);
        pthread_cond_init(&changed, NULL);
        connection = -1;
    }
    return self;
}
- (int)start:(void (*)(int, const double *))handler {
    event = handler;
    running = YES;
    void *context = (__bridge_retained void *)self;
    int error = pthread_create(&reader, NULL, readMotion, context);
    if (error) {
        (void)CFBridgingRelease(context);
        running = NO;
        return error;
    }
    readerStarted = YES;
    return 0;
}
// Callers hold lock. Hardware requests affect this connection alone.
- (void)command:(int)action {
    if (connection < 0) return;
    char bytes[40];
    int length = snprintf(bytes, sizeof bytes, "{\"action\":%d}\n", action);
    if (!runtime_write_all(connection, bytes, (size_t)length)) shutdown(connection, SHUT_RDWR);
}
- (void)deliver:(int)kind values:(const double *)values {
    pthread_mutex_lock(&lock);
    void (*handler)(int, const double *) = running ? event : NULL;
    pthread_mutex_unlock(&lock);
    if (handler) handler(kind, values);
}
- (void)consume:(NSDictionary *)report {
    int kind = [report[@"kind"] intValue];
    if (kind == 1) {
        atomic_store(&authorized, [report[@"motionAuthorized"] boolValue]);
        double available[32] = {[report[@"motion"] boolValue], [report[@"altimeter"] boolValue]};
        [self deliver:1 values:available];
        return;
    }
    const char *key = kind == 5 ? "motion" : kind == 6 ? "altimeter" : kind == 7 ? "light" : NULL;
    if (!key) return;
    NSArray *values = report[@(key)];
    unsigned minimum = kind == 5 ? 24 : 2;
    if (![values isKindOfClass:NSArray.class] || values.count < minimum || values.count > 32) return;
    pthread_mutex_lock(&lock);
    BOOL wanted = running && (kind == 5 ? wantsMotion : wantsAltimeter);
    pthread_mutex_unlock(&lock);
    if (!wanted) return;
    double sample[32] = {0};
    for (unsigned i = 0; i < values.count; ++i) sample[i] = [values[i] doubleValue];
    [self deliver:kind values:sample];
}
- (void)read {
    pthread_setname_np("motion-source");
    for (;;) @autoreleasepool {
        pthread_mutex_lock(&lock);
        BOOL active = running;
        pthread_mutex_unlock(&lock);
        if (!active) return;
        int fd = runtime_connect_unix("/private/var/tmp/hl-location");
        if (fd >= 0) {
            FILE *input = fdopen(fd, "r");
            if (!input) close(fd);
            else {
                pthread_mutex_lock(&lock);
                if (!running) { pthread_mutex_unlock(&lock); fclose(input); return; }
                connection = fd;
                if (wantsMotion) [self command:MotionOn];
                if (wantsAltimeter) [self command:AltimeterOn];
                pthread_mutex_unlock(&lock);
                char *line = NULL;
                size_t capacity = 0;
                for (;;) @autoreleasepool {
                    errno = 0;
                    if (getline(&line, &capacity, input) < 0) {
                        if (errno == EINTR) { clearerr(input); continue; }
                        break;
                    }
                    NSData *data = [NSData dataWithBytes:line length:strlen(line)];
                    id report = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                    if ([report isKindOfClass:NSDictionary.class]) [self consume:report];
                }
                free(line);
                pthread_mutex_lock(&lock);
                connection = -1;
                pthread_mutex_unlock(&lock);
                fclose(input);
                atomic_store(&authorized, false);
                const double unavailable[32] = {0};
                [self deliver:1 values:unavailable];
            }
        }
        pthread_mutex_lock(&lock);
        if (running) {
            struct timespec until;
            clock_gettime(CLOCK_REALTIME, &until);
            ++until.tv_sec;
            pthread_cond_timedwait(&changed, &lock, &until);
        }
        active = running;
        pthread_mutex_unlock(&lock);
        if (!active) return;
    }
}
- (void)updateMotion:(BOOL)motion altimeter:(BOOL)altimeter {
    pthread_mutex_lock(&lock);
    if (running) {
        if (wantsMotion != motion) { wantsMotion = motion; [self command:motion ? MotionOn : MotionOff]; }
        if (wantsAltimeter != altimeter) { wantsAltimeter = altimeter; [self command:altimeter ? AltimeterOn : AltimeterOff]; }
    }
    pthread_mutex_unlock(&lock);
}
- (void)stop {
    pthread_mutex_lock(&lock);
    running = NO;
    event = NULL;
    if (connection >= 0) shutdown(connection, SHUT_RDWR);
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    if (readerStarted) {
        if (pthread_equal(reader, pthread_self())) pthread_detach(reader);
        else pthread_join(reader, NULL);
        readerStarted = NO;
    }
}
- (void)dealloc {
    pthread_cond_destroy(&changed);
    pthread_mutex_destroy(&lock);
}
@end

static RuntimeMotionSource *activeSource;
int runtime_motion_source_start(void (*event)(int, const double *)) {
    if (!event) return EINVAL;
    @synchronized(RuntimeMotionSource.class) {
        if (activeSource) return 0;
        RuntimeMotionSource *source = [RuntimeMotionSource new];
        int error = [source start:event];
        if (!error) activeSource = source;
        return error;
    }
}
void runtime_motion_source_update(bool motion, bool altimeter) {
    @synchronized(RuntimeMotionSource.class) { [activeSource updateMotion:motion altimeter:altimeter]; }
}
void runtime_motion_source_stop(void) {
    RuntimeMotionSource *source;
    @synchronized(RuntimeMotionSource.class) { source = activeSource; activeSource = nil; }
    // Joining outside the registry lock permits callbacks to stop the source too.
    [source stop];
    atomic_store(&authorized, false);
}
