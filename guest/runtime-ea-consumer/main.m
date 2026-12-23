// SPDX-License-Identifier: GPL-3.0-or-later
// Concrete ExternalAccessory session consumer: observes native EAAccessoryManager
// connections and opens a real EASession for the declared iAP2 protocol.
#import <Foundation/Foundation.h>
#import <ExternalAccessory/ExternalAccessory.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static const char* kLogPath = "/private/var/tmp/runtime-ea-consumer.log";

static void eaLog(NSString* format, ...) {
    va_list args;
    va_start(args, format);
    NSString* body = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString* line = [NSString stringWithFormat:@"[EA] %@\n", body];
    const char* utf8 = line.UTF8String;
    fprintf(stderr, "%s", utf8);
    fflush(stderr);
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { write(fd, utf8, strlen(utf8)); close(fd); }
}

@interface EAConsumer : NSObject <NSStreamDelegate>
@property(nonatomic, strong) NSMutableDictionary<NSString*, EASession*>* sessions;
@property(nonatomic, strong) NSArray<NSString*>* protocols;
@end

@implementation EAConsumer

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessions = [NSMutableDictionary dictionary];
        NSString* configured = NSProcessInfo.processInfo.environment[@"RUNTIME_EA_PROTOCOLS"];
        NSMutableArray<NSString*>* protocols = [NSMutableArray array];
        for (NSString* item in [configured componentsSeparatedByString:@","]) {
            NSString* trimmed = [item stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (trimmed.length && ![protocols containsObject:trimmed]) [protocols addObject:trimmed];
        }
        if (!protocols.count) [protocols addObject:@"com.apple.test.iap2"];
        _protocols = protocols;
    }
    return self;
}

- (void)start {
    eaLog(@"start protocols=%@", self.protocols);
    NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(connected:) name:EAAccessoryDidConnectNotification object:nil];
    [nc addObserver:self selector:@selector(disconnected:) name:EAAccessoryDidDisconnectNotification object:nil];
    [EAAccessoryManager.sharedAccessoryManager registerForLocalNotifications];
    [self scan];
}

- (void)scan {
    NSArray<EAAccessory*>* accessories = EAAccessoryManager.sharedAccessoryManager.connectedAccessories;
    eaLog(@"connectedAccessories count=%lu", (unsigned long)accessories.count);
    for (EAAccessory* accessory in accessories) [self attachAccessory:accessory];
}

- (void)attachAccessory:(EAAccessory*)accessory {
    eaLog(@"accessory connectionID=%lu name=%@ manufacturer=%@ model=%@ serial=%@ protocols=%@",
          (unsigned long)accessory.connectionID, accessory.name, accessory.manufacturer,
          accessory.modelNumber, accessory.serialNumber, accessory.protocolStrings);
    for (NSString* protocol in self.protocols) {
        if (![accessory.protocolStrings containsObject:protocol]) continue;
        NSString* key = [NSString stringWithFormat:@"%lu:%@", (unsigned long)accessory.connectionID, protocol];
        if (self.sessions[key]) continue;
        EASession* session = [[EASession alloc] initWithAccessory:accessory forProtocol:protocol];
        if (!session) {
            eaLog(@"session.open.failed protocol=%@ connectionID=%lu", protocol,
                  (unsigned long)accessory.connectionID);
            continue;
        }
        self.sessions[key] = session;
        session.inputStream.delegate = self;
        session.outputStream.delegate = self;
        [session.inputStream scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode];
        [session.outputStream scheduleInRunLoop:NSRunLoop.mainRunLoop forMode:NSDefaultRunLoopMode];
        [session.inputStream open];
        [session.outputStream open];
        eaLog(@"session.open.requested protocol=%@ connectionID=%lu input=%d output=%d",
              protocol, (unsigned long)accessory.connectionID,
              session.inputStream != nil, session.outputStream != nil);
    }
}

- (void)disconnected:(NSNotification*)notification {
    EAAccessory* accessory = notification.userInfo[EAAccessoryKey];
    eaLog(@"accessory.disconnected connectionID=%lu", (unsigned long)accessory.connectionID);
    NSString* prefix = [NSString stringWithFormat:@"%lu:", (unsigned long)accessory.connectionID];
    for (NSString* key in [self.sessions.allKeys copy]) {
        if (![key hasPrefix:prefix]) continue;
        EASession* session = self.sessions[key];
        [session.inputStream close];
        [session.outputStream close];
        [self.sessions removeObjectForKey:key];
        eaLog(@"session.closed key=%@", key);
    }
}

- (void)connected:(NSNotification*)notification {
    EAAccessory* accessory = notification.userInfo[EAAccessoryKey];
    if (accessory) [self attachAccessory:accessory];
}

- (void)stream:(NSStream*)stream handleEvent:(NSStreamEvent)event {
    if (event == NSStreamEventOpenCompleted) {
        eaLog(@"stream.open.completed kind=%@", stream == nil ? @"nil" : (stream == ((EASession*)self.sessions.allValues.firstObject).inputStream ? @"input" : @"output"));
    } else if (event == NSStreamEventHasBytesAvailable && [stream isKindOfClass:NSInputStream.class]) {
        uint8_t buf[1024];
        NSInteger n = [(NSInputStream*)stream read:buf maxLength:sizeof buf];
        eaLog(@"stream.input.read bytes=%ld", (long)n);
    } else if (event == NSStreamEventHasSpaceAvailable) {
        eaLog(@"stream.output.space");
    } else if (event == NSStreamEventErrorOccurred) {
        eaLog(@"stream.error error=%@", stream.streamError);
    } else if (event == NSStreamEventEndEncountered) {
        eaLog(@"stream.end");
        [stream close];
    }
}
@end

int main(void) {
    @autoreleasepool {
        EAConsumer* consumer = [[EAConsumer alloc] init];
        [consumer start];
        [NSRunLoop.mainRunLoop run];
    }
    return 0;
}
