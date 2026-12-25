// SPDX-License-Identifier: GPL-3.0-or-later
#import "source.h"
#include "../../ipc/unix.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

@interface RuntimeLocationSource : NSObject {
    pthread_mutex_t lock;
    pthread_cond_t changed;
    pthread_t reader;
    BOOL readerStarted, running, receivedState;
    BOOL wantsLocation, wantsHeading, wantsBackground, wantsPermission, permissionSent;
    BOOL sentLocation, sentHeading, sentBackground;
    int connection;
    NSDictionary *state;
    dispatch_queue_t callbacks;
    void (^event)(NSDictionary *);
}
- (int)start:(dispatch_queue_t)queue event:(void (^)(NSDictionary *))handler;
- (void)stop;
- (void)updateLocation:(BOOL)location heading:(BOOL)heading background:(BOOL)background;
- (void)requestAuthorization;
- (NSDictionary *)snapshot;
- (void)read;
@end

static void *readLocation(void *context) {
    @autoreleasepool {
        RuntimeLocationSource *source = (__bridge_transfer RuntimeLocationSource *)context;
        [source read];
    }
    return NULL;
}
static struct timespec deadline(unsigned seconds) {
    struct timespec result;
    clock_gettime(CLOCK_REALTIME, &result);
    result.tv_sec += seconds;
    return result;
}

@implementation RuntimeLocationSource
- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&lock, NULL);
        pthread_cond_init(&changed, NULL);
        connection = -1;
        state = @{@"kind": @1, @"connected": @NO};
    }
    return self;
}
- (int)start:(dispatch_queue_t)queue event:(void (^)(NSDictionary *))handler {
    callbacks = queue;
    event = [handler copy];
    running = YES;
    void *context = (__bridge_retained void *)self;
    int error = pthread_create(&reader, NULL, readLocation, context);
    if (error) {
        (void)CFBridgingRelease(context);
        running = NO;
        return error;
    }
    readerStarted = YES;
    struct timespec until = deadline(2);
    pthread_mutex_lock(&lock);
    while (running && !receivedState)
        if (pthread_cond_timedwait(&changed, &lock, &until) == ETIMEDOUT) break;
    pthread_mutex_unlock(&lock);
    return 0;
}
- (void)deliver:(NSDictionary *)value {
    dispatch_async(callbacks, ^{
        pthread_mutex_lock(&self->lock);
        void (^handler)(NSDictionary *) = self->running ? self->event : nil;
        pthread_mutex_unlock(&self->lock);
        if (handler) handler(value);
    });
}
// Callers hold lock; only this connection's hardware subscriptions are changed.
- (BOOL)command:(int)action {
    if (connection < 0) return NO;
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"action": @(action), @"background": @(wantsBackground)} options:0 error:NULL];
    if (!runtime_write_all(connection, json.bytes, json.length) || !runtime_write_all(connection, "\n", 1)) {
        shutdown(connection, SHUT_RDWR);
        return NO;
    }
    return YES;
}
- (void)syncDemand {
    if (!receivedState || connection < 0) return;
    BOOL allowed = [state[@"enabled"] boolValue] && [state[@"authorization"] intValue] == 4;
    BOOL location = allowed && wantsLocation;
    BOOL heading = allowed && wantsHeading;
    if (location != sentLocation || (location && sentBackground != wantsBackground)) {
        if ([self command:location ? 4 : 5]) {
            sentLocation = location;
            sentBackground = location && wantsBackground;
        }
    }
    if (heading != sentHeading && [self command:heading ? 7 : 8]) sentHeading = heading;
}
- (void)permission {
    if (!wantsPermission || !receivedState || connection < 0) return;
    NSNumber *authorization = state[@"authorization"];
    if (authorization && authorization.intValue != 0) wantsPermission = NO;
    else if (!permissionSent) permissionSent = [self command:3];
}
- (void)consume:(NSDictionary *)value {
    int kind = [value[@"kind"] intValue];
    if (kind == 1) {
        pthread_mutex_lock(&lock);
        if (!running) { pthread_mutex_unlock(&lock); return; }
        NSMutableDictionary *current = [value mutableCopy];
        current[@"connected"] = @YES;
        state = [current copy];
        receivedState = YES;
        [self syncDemand];
        [self permission];
        pthread_cond_broadcast(&changed);
        NSDictionary *update = state;
        pthread_mutex_unlock(&lock);
        [self deliver:update];
    } else if (kind == 2 || kind == 4) {
        NSArray *values = value[@"fix"];
        unsigned minimum = kind == 2 ? 11 : 7;
        pthread_mutex_lock(&lock);
        BOOL subscribed = running && receivedState && (kind == 2 ? sentLocation : sentHeading);
        pthread_mutex_unlock(&lock);
        if (subscribed && [values isKindOfClass:NSArray.class] && values.count >= minimum && values.count <= 13)
            [self deliver:value];
    }
}
- (void)read {
    for (;;) @autoreleasepool {
        pthread_mutex_lock(&lock);
        BOOL active = running;
        pthread_mutex_unlock(&lock);
        if (!active) return;
        int fd = runtime_connect_unix("/private/var/tmp/hl-location");
        if (fd >= 0) {
            FILE *input = fdopen(fd, "r");
            if (!input) { close(fd); fd = -1; }
            else {
                pthread_mutex_lock(&lock);
                if (!running) { pthread_mutex_unlock(&lock); fclose(input); return; }
                connection = fd;
                receivedState = NO;
                permissionSent = NO;
                sentLocation = sentHeading = sentBackground = NO;
                pthread_mutex_unlock(&lock);
                char *line = NULL;
                size_t capacity = 0;
                while (getline(&line, &capacity, input) >= 0) @autoreleasepool {
                    NSData *data = [NSData dataWithBytes:line length:strlen(line)];
                    id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                    if ([value isKindOfClass:NSDictionary.class]) [self consume:value];
                }
                free(line);
                pthread_mutex_lock(&lock);
                connection = -1;
                receivedState = NO;
                permissionSent = NO;
                NSMutableDictionary *offline = [state mutableCopy];
                offline[@"connected"] = @NO;
                state = [offline copy];
                NSDictionary *update = state;
                pthread_mutex_unlock(&lock);
                fclose(input);
                [self deliver:update];
            }
        }
        pthread_mutex_lock(&lock);
        if (running) {
            struct timespec until = deadline(1);
            pthread_cond_timedwait(&changed, &lock, &until);
        }
        active = running;
        pthread_mutex_unlock(&lock);
        if (!active) return;
    }
}
- (void)updateLocation:(BOOL)location heading:(BOOL)heading background:(BOOL)background {
    pthread_mutex_lock(&lock);
    if (running) {
        wantsLocation = location;
        wantsHeading = heading;
        wantsBackground = background;
        [self syncDemand];
    }
    pthread_mutex_unlock(&lock);
}
- (void)requestAuthorization {
    pthread_mutex_lock(&lock);
    if (running) { wantsPermission = YES; [self permission]; }
    pthread_mutex_unlock(&lock);
}
- (NSDictionary *)snapshot {
    pthread_mutex_lock(&lock);
    NSDictionary *value = state;
    pthread_mutex_unlock(&lock);
    return value;
}
- (void)stop {
    pthread_mutex_lock(&lock);
    running = NO;
    event = nil;
    if (connection >= 0) shutdown(connection, SHUT_RDWR);
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    if (readerStarted) { pthread_join(reader, NULL); readerStarted = NO; }
}
- (void)dealloc {
    pthread_cond_destroy(&changed);
    pthread_mutex_destroy(&lock);
}
@end

static RuntimeLocationSource *activeSource;
int runtime_location_source_start(dispatch_queue_t callbacks, void (^event)(NSDictionary *)) {
    if (!callbacks || !event) return EINVAL;
    @synchronized(RuntimeLocationSource.class) {
        if (activeSource) return 0;
        RuntimeLocationSource *source = [RuntimeLocationSource new];
        int error = [source start:callbacks event:event];
        if (!error) activeSource = source;
        return error;
    }
}
void runtime_location_source_stop(void) {
    @synchronized(RuntimeLocationSource.class) { [activeSource stop]; activeSource = nil; }
}
void runtime_location_source_update(bool location, bool heading, bool background) {
    @synchronized(RuntimeLocationSource.class) { [activeSource updateLocation:location heading:heading background:background]; }
}
void runtime_location_source_request_authorization(void) {
    @synchronized(RuntimeLocationSource.class) { [activeSource requestAuthorization]; }
}
NSDictionary *runtime_location_source_state(void) {
    @synchronized(RuntimeLocationSource.class) {
        return activeSource ? [activeSource snapshot] : @{@"kind": @1, @"connected": @NO};
    }
}
