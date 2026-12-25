// SPDX-License-Identifier: GPL-3.0-or-later
#include <sys/socket.h>
#define main carplay_prompt_main
#import "../../guest/runtime-services/carplay-prompt/main.m"
#undef main

static void pump(void) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
}
static CP_PromptHeader readMessage(int fd) {
    uint8_t header[CP_PROMPT_HEADER_MIN_BYTES];
    assert(runtime_read_all(fd, header, sizeof header));
    CP_PromptHeader message;
    assert(cp_read_PromptHeader(header, sizeof header, &message));
    uint8_t payload[4096];
    assert(message.length <= sizeof payload);
    assert(runtime_read_all(fd, payload, message.length));
    return message;
}
int main(void) {
    @autoreleasepool {
        int sockets[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
        RTPromptPresenter *presenter = [RTPromptPresenter new];
        presenter.socket = sockets[0];
        __block int calls = 0;
        __block BOOL result = NO;
        void (^handler)(BOOL) = ^(BOOL accepted) { calls++; result = accepted; };
        [presenter presentBluetoothConfirmationPromptForVehicleName:@"Test" numericCode:@"987654" responseHandler:handler];
        assert(calls == 0);
        pump();
        CP_PromptHeader first = readMessage(sockets[1]);
        assert(first.command == CP_PROMPT_REQUEST && presenter.requests.count == 1);
        [presenter finishRequest:@(first.requestId) accepted:YES];
        assert(calls == 1 && result && presenter.requests.count == 0);
        assert(readMessage(sockets[1]).command == CP_PROMPT_CANCEL);
        [presenter confirmPrompt:@"second" handler:handler];
        pump();
        CP_PromptHeader second = readMessage(sockets[1]);
        assert(second.requestId != first.requestId);
        [presenter finishRequest:@(first.requestId) accepted:YES];
        assert(calls == 1 && presenter.requests.count == 1);
        [presenter finishRequest:@(second.requestId) accepted:NO];
        assert(calls == 2 && !result);
        readMessage(sockets[1]);
        [presenter confirmPrompt:@"one" handler:handler];
        [presenter confirmPrompt:@"two" handler:handler];
        pump();
        CP_PromptHeader one = readMessage(sockets[1]);
        CP_PromptHeader two = readMessage(sockets[1]);
        assert(presenter.requests.count == 2);
        [presenter finishRequest:@(two.requestId) accepted:YES];
        assert(calls == 3 && result && presenter.requests.count == 1);
        readMessage(sockets[1]);
        assert(presenter.requests[@(one.requestId)]);
        [presenter invalidateRequests];
        assert(calls == 4 && !result && presenter.requests.count == 0);
        readMessage(sockets[1]);
        [presenter confirmPrompt:@"invalidated" handler:handler];
        pump();
        assert(calls == 5 && !result);
        RTPromptPresenter *status = [RTPromptPresenter new];
        status.socket = sockets[0];
        __block unsigned cancellations = 0;
        [status showStatus:@"waitingOnStartSession" cancel:^{ ++cancellations; }];
        pump();
        CP_PromptHeader waiting = readMessage(sockets[1]);
        [status confirmPrompt:@"assetConnect" handler:handler];
        pump();
        assert(readMessage(sockets[1]).requestId == waiting.requestId);
        CP_PromptHeader confirmation = readMessage(sockets[1]);
        assert(!cancellations && status.requests.count == 1);
        [status finishRequest:@(confirmation.requestId) accepted:NO];
        readMessage(sockets[1]);
        [status showStatus:@"waitingOnStartSession" cancel:^{ ++cancellations; }];
        pump();
        waiting = readMessage(sockets[1]);
        [status finishRequest:@(waiting.requestId) accepted:NO];
        readMessage(sockets[1]);
        assert(cancellations == 1);
        [status showStatus:@"assetProgress" cancel:^{ ++cancellations; }];
        pump();
        readMessage(sockets[1]);
        [status invalidateRequests];
        readMessage(sockets[1]);
        assert(cancellations == 1 && !status.requests.count);
        close(sockets[0]);
        close(sockets[1]);
    }
    return 0;
}
