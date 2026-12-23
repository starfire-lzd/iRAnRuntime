// SPDX-License-Identifier: GPL-3.0-or-later
#define main carplay_prompt_main
#import "../../guest/runtime-carplay-prompt/main.m"
#undef main

static void pump(void) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]];
}
static NSDictionary *onlyRequest(RTPromptPresenter *presenter) {
    assert(presenter.requests.count == 1);
    return presenter.requests.allValues.firstObject;
}
static void writeChoice(NSDictionary *request, NSString *choice) {
    assert([choice writeToFile:request[@"choice"] atomically:YES encoding:NSUTF8StringEncoding error:NULL]);
}
int main(void) {
    @autoreleasepool {
        RTPromptPresenter *presenter = [RTPromptPresenter new];
        __block int calls = 0;
        __block BOOL result = NO;
        void (^handler)(BOOL) = ^(BOOL accepted) { calls++; result = accepted; };
        [presenter presentBluetoothConfirmationPromptForVehicleName:@"Test" numericCode:@"987654" responseHandler:handler];
        assert(calls == 0);
        pump();
        NSDictionary *request = onlyRequest(presenter);
        NSString *text = [NSString stringWithContentsOfFile:request[@"path"] encoding:NSUTF8StringEncoding error:NULL];
        assert([text containsString:@"printf"] && ![text containsString:@"987654"]);
        assert(calls == 0);
        writeChoice(request, @"yes\n");
        [presenter pollRequests];
        assert(calls == 1 && result);
        assert(![[NSFileManager defaultManager] fileExistsAtPath:request[@"path"]]);
        // Replaying an old choice cannot approve a new request.
        writeChoice(request, @"yes");
        [presenter confirmPrompt:@"second" handler:handler];
        pump();
        assert(calls == 1);
        NSDictionary *second = onlyRequest(presenter);
        assert(![second[@"path"] isEqual:request[@"path"]]);
        writeChoice(second, @"cancel");
        [presenter pollRequests];
        assert(calls == 2 && !result);
        [presenter confirmPrompt:@"expired" handler:handler];
        pump();
        NSString *identifier = presenter.requests.allKeys.firstObject;
        NSMutableDictionary *expired = [onlyRequest(presenter) mutableCopy];
        expired[@"deadline"] = [NSDate distantPast];
        presenter.requests[identifier] = expired;
        writeChoice(expired, @"yes");
        [presenter pollRequests];
        assert(calls == 3 && !result);
        [presenter confirmPrompt:@"removed" handler:handler];
        pump();
        [[NSFileManager defaultManager] removeItemAtPath:onlyRequest(presenter)[@"path"] error:NULL];
        [presenter pollRequests];
        assert(calls == 4 && !result);
        [presenter confirmPrompt:@"one" handler:handler];
        [presenter confirmPrompt:@"two" handler:handler];
        pump();
        assert(presenter.requests.count == 2);
        NSArray *requests = presenter.requests.allValues;
        writeChoice(requests[0], @"yes");
        [presenter pollRequests];
        assert(calls == 5 && result && presenter.requests.count == 1);
        [presenter invalidateRequests];
        assert(calls == 6 && !result && presenter.requests.count == 0);
        [presenter confirmPrompt:@"invalidated" handler:handler];
        pump();
        assert(calls == 7 && !result);
    }
    return 0;
}
