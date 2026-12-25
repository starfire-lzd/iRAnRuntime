// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <assert.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#include "../../guest/ipc/unix.h"

static int transport, peer;
static NSUInteger originalCalls;
static id expectedInfo, expectedHandler;

static int connectPrompt(const char *path) {
    assert(!strcmp(path, "/private/var/tmp/carplay-prompt.sock"));
    return transport < 0 ? -1 : dup(transport);
}

#define runtime_connect_unix connectPrompt
#import "../../guest/runtime-carplay-session/main.m"
#undef runtime_connect_unix

@interface CRSetupLauncher : NSObject
- (void)launchCarPlaySetupWithUserInfo:(id)info errorHandler:(id)handler;
@end

@implementation CRSetupLauncher
- (void)launchCarPlaySetupWithUserInfo:(id)info errorHandler:(id)handler {
    assert(info == expectedInfo && handler == expectedHandler);
    ++originalCalls;
}
@end

int main(void) {
    @autoreleasepool {
        CRSetupLauncher *launcher = [CRSetupLauncher new];
        expectedInfo = @{ @"vehicle": @"test" };
        expectedHandler = ^(NSError *error) { abort(); };
        int sockets[2];
        assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
        transport = sockets[0];
        peer = sockets[1];
        [launcher launchCarPlaySetupWithUserInfo:expectedInfo errorHandler:expectedHandler];
        uint8_t bytes[CP_PROMPT_MESSAGE_MIN_BYTES];
        assert(runtime_read_all(peer, bytes, sizeof bytes));
        CP_PromptMessage message;
        assert(cp_read_PromptMessage(bytes, sizeof bytes, &message));
        assert(message.magic == CP_PROMPT_MAGIC && message.command == CP_PROMPT_CONNECT);
        assert(!message.requestId && !message.value && !message.length && !originalCalls);
        close(transport);
        close(peer);

        transport = -1;
        [launcher launchCarPlaySetupWithUserInfo:expectedInfo errorHandler:expectedHandler];
        assert(originalCalls == 1);

        transport = open("/dev/null", O_RDONLY);
        assert(transport >= 0);
        [launcher launchCarPlaySetupWithUserInfo:expectedInfo errorHandler:expectedHandler];
        assert(originalCalls == 2);
        close(transport);
    }
    return 0;
}
