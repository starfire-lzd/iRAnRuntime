// SPDX-License-Identifier: GPL-3.0-or-later
// Run an embedded XPC service binary (ACCCarPlayService) as a regular Mach
// service provider: its +[NSXPCListener serviceListener] is replaced by an
// explicit listener on the runtime-manager bootstrap namespace.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>

static void rt_log(NSString *message) {
    time_t now = time(NULL);
    struct tm tm;
    localtime_r(&now, &tm);
    char ts[16];
    strftime(ts, sizeof ts, "%H:%M:%S", &tm);
    NSString *line = [NSString stringWithFormat:@"%s %@\n", ts, message];
    fprintf(stderr, "[CarPlayService] %s", line.UTF8String);
    int fd = open("/private/var/tmp/carplay-service.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    write(fd, line.UTF8String, strlen(line.UTF8String));
    close(fd);
}

static id rt_serviceListener(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    const char *name = getenv("XPC_SERVICE_NAME");
    NSString *service = name ? [NSString stringWithUTF8String:name] : @"";
    rt_log([NSString stringWithFormat:@"serviceListener service=%@", service]);
    SEL init = NSSelectorFromString(@"initWithMachServiceName:");
    id listener = [NSXPCListener alloc];
    if (![listener respondsToSelector:init]) {
        rt_log(@"initWithMachServiceName unavailable");
        return nil;
    }
    id (*call)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))objc_msgSend;
    return call(listener, init, service);
}

static IMP rt_original_resume;
static IMP rt_original_accept;
static BOOL rt_accept(id self, SEL _cmd, id listener, id connection) {
    rt_log([NSString stringWithFormat:@"shouldAccept delegate=%@ connection=%@",
            NSStringFromClass([self class]), connection]);
    BOOL accepted = ((BOOL (*)(id, SEL, id, id))rt_original_accept)(self, _cmd, listener, connection);
    rt_log([NSString stringWithFormat:@"shouldAccept result=%d", accepted]);
    return accepted;
}
static void rt_resume(id self, SEL _cmd) {
    id delegate = nil;
    @try { delegate = [self valueForKey:@"delegate"]; } @catch (NSException *e) { (void)e; }
    rt_log([NSString stringWithFormat:@"resume listener=%@ delegate=%@", self, delegate]);
    Class delegateClass = [delegate class];
    SEL acceptSelector = NSSelectorFromString(@"listener:shouldAcceptNewConnection:");
    Method accept = delegateClass ? class_getInstanceMethod(delegateClass, acceptSelector) : NULL;
    if (accept && !rt_original_accept) {
        rt_original_accept = method_setImplementation(accept, (IMP)rt_accept);
        rt_log([NSString stringWithFormat:@"hooked shouldAccept on %@", NSStringFromClass(delegateClass)]);
    }
    ((void (*)(id, SEL))rt_original_resume)(self, _cmd);
    rt_log(@"listener resumed; running dispatch main");
    dispatch_main();
}

typedef void (^RTTimeReply)(BOOL, NSError *);
typedef void (*RTTimeEvent)(id, SEL, NSUInteger, NSUInteger, NSDate *, RTTimeReply);
static RTTimeEvent rt_original_time_event;
static dispatch_queue_t rt_time_events;

static void rt_time_event(id self, SEL cmd, NSUInteger event, NSUInteger connectionType,
                          NSDate *time, RTTimeReply reply) {
    // Biome can take seconds to reply. Keep event ordering off the session XPC queue.
    dispatch_async(rt_time_events, ^{
        rt_original_time_event(self, cmd, event, connectionType, time, reply);
    });
}

__attribute__((constructor))
static void rt_carplay_service_init(void) {
    rt_log([NSString stringWithFormat:@"shim init pid=%d", getpid()]);
    Method method = class_getClassMethod([NSXPCListener class], @selector(serviceListener));
    if (!method) return;
    method_setImplementation(method, (IMP)rt_serviceListener);
    Method resume = class_getInstanceMethod([NSXPCListener class], @selector(resume));
    if (resume) {
        rt_original_resume = method_setImplementation(resume, (IMP)rt_resume);
    }
    Class service = objc_getClass("ACCCarPlayService");
    SEL event = NSSelectorFromString(@"carPlaySendConnectionTimeEvent:connectionType:eventTime:withReply:");
    Method sendEvent = class_getInstanceMethod(service, event);
    if (sendEvent) {
        rt_time_events = dispatch_queue_create("dev.iosruntime.carplay.time-events", DISPATCH_QUEUE_SERIAL);
        rt_original_time_event = (RTTimeEvent)method_setImplementation(sendEvent, (IMP)rt_time_event);
    }
    rt_log(@"loaded");
}
