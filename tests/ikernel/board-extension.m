// SPDX-License-Identifier: GPL-3.0-or-later
// 包含在 BoardProbe 的 @implementation 之前。
@interface NSObject (BoardExtensionInterfaces)
+ (NSArray *)extensionsWithMatchingAttributes:(NSDictionary *)attributes error:(NSError **)error;
- (void)instantiateViewControllerWithInputItems:(NSArray *)items
    connectionHandler:(void (^)(NSUUID *, UIViewController *, NSError *))handler;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *, NSArray *))handler;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *, NSError *))handler;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
@end

static id boardExtension;
static NSArray *boardExtensionAssertions;
static UIViewController *boardExtensionRemote;
static NSUUID *boardExtensionRequest;

static void finishBoardExtension(NSString *phase) {
    NSLog(@"BoardExtension finish phase=%@ request=%@ remote=%@", phase,
        boardExtensionRequest, NSStringFromClass([boardExtensionRemote class]));
    [boardExtensionRemote dismissViewControllerAnimated:YES completion:nil];
    for (id assertion in boardExtensionAssertions) {
        NSError *error = nil;
        BOOL released = [assertion invalidateSyncWithError:&error];
        NSLog(@"BoardExtension release assertion=%@ result=%d error=%@", assertion, released, error);
    }
    boardExtensionAssertions = nil;
    boardExtensionRemote = nil;
    boardExtensionRequest = nil;
    boardExtension = nil;
}

static void runBoardExtension(UIViewController *presenter) {
    NSCAssert([NSThread isMainThread], @"BoardExtension requires main thread");
    if (boardExtension) {
        NSLog(@"BoardExtension busy request=%@", boardExtensionRequest);
        return;
    }
    NSError *error = nil;
    NSString *identifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".share"];
    NSArray *matches = [NSClassFromString(@"NSExtension") extensionsWithMatchingAttributes:
        @{@"NSExtensionPointName": @"com.apple.share-services"} error:&error];
    for (id match in matches) {
        if ([[match valueForKey:@"identifier"] isEqual:identifier]) {
            boardExtension = match;
            break;
        }
    }
    NSLog(@"BoardExtension matching count=%lu", (unsigned long)matches.count);
    NSLog(@"BoardExtension discover identifier=%@ extension=%@ error=%@", identifier, boardExtension, error);
    if (!boardExtension) return;
    NSMutableArray *assertions = [NSMutableArray array];
    for (NSNumber *reason in @[@9, @13]) {
        id attribute = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:reason.unsignedIntValue flags:1];
        id assertion = assertionFor([NSString stringWithFormat:@"BoardExtension reason=%@", reason], @[attribute]);
        NSError *acquireError = nil;
        BOOL acquired = [assertion acquireWithError:&acquireError];
        NSLog(@"BoardExtension acquire reason=%@ result=%d error=%@", reason, acquired, acquireError);
        if (acquired) [assertions addObject:assertion];
    }
    boardExtensionAssertions = assertions;
    [boardExtension setRequestCompletionBlock:^(NSUUID *request, NSArray *items) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSLog(@"BoardExtension completion request=%@ items=%@", request, items);
            finishBoardExtension(@"completion");
        });
    }];
    [boardExtension setRequestCancellationBlock:^(NSUUID *request, NSError *cancelError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSLog(@"BoardExtension cancellation request=%@ error=%@", request, cancelError);
            finishBoardExtension(@"cancellation");
        });
    }];
    NSExtensionItem *item = [NSExtensionItem new];
    item.attributedContentText = [[NSAttributedString alloc] initWithString:@"BoardExtension remote receipt"];
    NSLog(@"BoardExtension start pid=%d", getpid());
    [boardExtension instantiateViewControllerWithInputItems:@[item]
        connectionHandler:^(NSUUID *request, UIViewController *remote, NSError *connectError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            boardExtensionRequest = request;
            NSLog(@"BoardExtension connection request=%@ remote=%@ error=%@", request,
                NSStringFromClass([remote class]), connectError);
            if (!remote || connectError) {
                if (request) [boardExtension cancelExtensionRequestWithIdentifier:request];
                finishBoardExtension(@"connection-failed");
                return;
            }
            boardExtensionRemote = remote;
            remote.modalInPresentation = YES;
            [presenter presentViewController:remote animated:YES completion:^{
                NSLog(@"BoardExtension presented request=%@ remote=%@", request, NSStringFromClass([remote class]));
            }];
        });
    }];
}
