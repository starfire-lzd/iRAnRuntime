// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <unistd.h>

@interface BoardShareViewController : UIViewController
@end
@implementation BoardShareViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:@"远程扩展：回执并结束" forState:UIControlStateNormal];
    button.frame = CGRectMake(20, 120, 300, 60);
    [button addTarget:self action:@selector(completeRequest) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    NSLog(@"BoardExtension remote-loaded pid=%d inputCount=%lu", getpid(),
        (unsigned long)self.extensionContext.inputItems.count);
}
- (void)completeRequest {
    NSExtensionItem *receipt = [NSExtensionItem new];
    receipt.attributedContentText = [[NSAttributedString alloc] initWithString:
        [NSString stringWithFormat:@"BoardExtension receipt pid=%d", getpid()]];
    NSLog(@"BoardExtension remote-complete pid=%d", getpid());
    [self.extensionContext completeRequestReturningItems:@[receipt] completionHandler:^(BOOL expired) {
        NSLog(@"BoardExtension remote-ended pid=%d expired=%d", getpid(), expired);
    }];
}
@end
