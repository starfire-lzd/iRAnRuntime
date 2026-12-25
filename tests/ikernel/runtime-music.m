// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import "audio-route.h"
#include <fcntl.h>
#include <unistd.h>

static void musicLog(NSString *event) {
    NSString *line = [NSString stringWithFormat:@"RuntimeMusic bundle=%@ pid=%d time=%.3f %@\n",
                      NSBundle.mainBundle.bundleIdentifier, getpid(), NSDate.timeIntervalSinceReferenceDate, event];
    fprintf(stderr, "%s", line.UTF8String);
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/RuntimeMusic.log"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                            withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open(path.fileSystemRepresentation, O_WRONLY|O_CREAT|O_APPEND, 0644);
    if (fd >= 0) { NSData *data=[line dataUsingEncoding:NSUTF8StringEncoding]; (void)write(fd,data.bytes,data.length); close(fd); }
}

@interface MusicSession : NSObject <AVAudioPlayerDelegate>
@property(nonatomic,strong) AVAudioPlayer *player;
@property(nonatomic,weak) UILabel *state;
@property(nonatomic,weak) UISlider *progress;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic) NSUInteger track, heartbeat;
@property(nonatomic) BOOL wantsPlayback;
@property(nonatomic,strong) id interruption, routeChange;
- (void)start;
- (void)refresh;
@end

@implementation MusicSession
- (void)start {
    __weak MusicSession *weak=self;
    self.interruption=[NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionInterruptionNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            MusicSession *owner=weak; if(!owner) return;
            NSUInteger type=[note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
            NSUInteger options=[note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
            musicLog([NSString stringWithFormat:@"interruption type=%lu options=%lu playing=%d",(unsigned long)type,(unsigned long)options,owner.player.isPlaying]);
            if(type==AVAudioSessionInterruptionTypeBegan) { [owner.player pause]; }
            else if(owner.wantsPlayback && (options&AVAudioSessionInterruptionOptionShouldResume)) [owner play];
            [owner refresh];
        }];
    self.routeChange=[NSNotificationCenter.defaultCenter addObserverForName:AVAudioSessionRouteChangeNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            musicLog([NSString stringWithFormat:@"route-change reason=%@",note.userInfo[AVAudioSessionRouteChangeReasonKey]]);
            musicLog(audioRouteSnapshot(@"change"));
        }];
    [self loadTrack];
    self.timer=[NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
        (void)timer; MusicSession *owner=weak; if(!owner) return;
        ++owner.heartbeat; [owner refresh];
        musicLog([NSString stringWithFormat:@"heartbeat=%lu track=%lu currentTime=%.3f duration=%.3f isPlaying=%d appState=%ld",
                  (unsigned long)owner.heartbeat,(unsigned long)owner.track+1,owner.player.currentTime,owner.player.duration,
                  owner.player.isPlaying,(long)UIApplication.sharedApplication.applicationState]);
    }];
}
- (void)loadTrack {
    [self.player stop];
    NSString *name=self.track==0?@"original-a":@"original-b";
    NSError *error=nil;
    self.player=[[AVAudioPlayer alloc] initWithContentsOfURL:[NSBundle.mainBundle URLForResource:name withExtension:@"wav"] error:&error];
    self.player.delegate=self; self.player.numberOfLoops=-1;
    BOOL ready=[self.player prepareToPlay];
    musicLog([NSString stringWithFormat:@"track-load track=%lu prepared=%d error=%@",(unsigned long)self.track+1,ready,error]);
    [self refresh];
}
- (void)play {
    NSError *error=nil;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    BOOL category=[session setCategory:AVAudioSessionCategoryPlayback error:&error];
    musicLog([NSString stringWithFormat:@"session-category playback=%d error=%@",category,error]);
    error=nil; BOOL active=[session setActive:YES error:&error];
    BOOL playing=category && active && [self.player play];
    self.wantsPlayback=playing;
    musicLog(audioRouteSnapshot(@"play"));
    musicLog([NSString stringWithFormat:@"play active=%d isPlaying=%d error=%@",active,playing,error]); [self refresh];
}
- (void)pause { self.wantsPlayback=NO; [self.player pause]; musicLog(@"pause"); musicLog(audioRouteSnapshot(@"pause")); [self refresh]; }
- (void)stop {
    self.wantsPlayback=NO;
    [self.player stop]; self.player.currentTime=0;
    NSError *error=nil;
    BOOL inactive=[AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
    musicLog(audioRouteSnapshot(@"stop"));
    musicLog([NSString stringWithFormat:@"stop session_inactive=%d error=%@",inactive,error]); [self refresh];
}
- (void)previous { self.track=(self.track+1)%2; [self loadTrack]; [self play]; }
- (void)next { self.track=(self.track+1)%2; [self loadTrack]; [self play]; }
- (void)seek:(UISlider *)slider {
    self.player.currentTime=self.player.duration*slider.value;
    musicLog([NSString stringWithFormat:@"seek currentTime=%.3f",self.player.currentTime]); [self refresh];
}
- (void)refresh {
    self.state.text=[NSString stringWithFormat:@"原创循环 %lu / 2\n%@  %.1f / %.1f 秒\n进程 %d · 心跳 %lu",
        (unsigned long)self.track+1,self.player.isPlaying?@"正在播放":@"已暂停/停止",self.player.currentTime,self.player.duration,getpid(),(unsigned long)self.heartbeat];
    self.progress.value=self.player.duration>0?self.player.currentTime/self.player.duration:0;
}
- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    (void)player; musicLog([NSString stringWithFormat:@"decode-error %@",error]); [self refresh];
}
- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    (void)player; musicLog([NSString stringWithFormat:@"finished success=%d",flag]); [self refresh];
}
- (void)dealloc {
    [self.timer invalidate]; [self.player stop];
    if(self.interruption) [NSNotificationCenter.defaultCenter removeObserver:self.interruption];
    if(self.routeChange) [NSNotificationCenter.defaultCenter removeObserver:self.routeChange];
}
@end

@interface MusicApp : UIResponder <UIApplicationDelegate>
@property(nonatomic,strong) MusicSession *music;
@end

@interface MusicController : UIViewController
@property(nonatomic,strong) UILabel *state;
@property(nonatomic,strong) UISlider *progress;
@end

@implementation MusicController
- (void)viewDidLoad {
    [super viewDidLoad];
    MusicApp *app = (MusicApp *)UIApplication.sharedApplication.delegate;
    MusicSession *music = app.music;
    self.view.backgroundColor=[UIColor colorWithRed:.06 green:.12 blue:.20 alpha:1];
    UIStackView *stack=[UIStackView new];
    stack.axis=UILayoutConstraintAxisVertical; stack.spacing=18; stack.translatesAutoresizingMaskIntoConstraints=NO;
    [self.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-24],
        [stack.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:32]]];
    UILabel *title=[UILabel new]; title.text=[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    title.textColor=UIColor.whiteColor; title.font=[UIFont boldSystemFontOfSize:30]; [stack addArrangedSubview:title];
    self.state=[UILabel new]; self.state.textColor=UIColor.whiteColor; self.state.numberOfLines=0;
    self.state.font=[UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightRegular]; [stack addArrangedSubview:self.state];
    self.progress=[UISlider new]; [self.progress addTarget:music action:@selector(seek:) forControlEvents:UIControlEventValueChanged];
    [stack addArrangedSubview:self.progress];
    NSArray *titles=@[@"播放",@"暂停",@"停止",@"上一首",@"下一首"];
    SEL actions[]={@selector(play),@selector(pause),@selector(stop),@selector(previous),@selector(next)};
    for(NSUInteger i=0;i<titles.count;++i) {
        UIButton *button=[UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:titles[i] forState:UIControlStateNormal]; [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        button.titleLabel.font=[UIFont boldSystemFontOfSize:22];
        button.layer.borderWidth=1; button.layer.borderColor=UIColor.whiteColor.CGColor; button.layer.cornerRadius=8;
        [button.heightAnchor constraintEqualToConstant:48].active=YES;
        [button addTarget:music action:actions[i] forControlEvents:UIControlEventTouchUpInside]; [stack addArrangedSubview:button];
    }
    music.state = self.state;
    music.progress = self.progress;
    if (!music.timer) [music start];
    [music refresh];
}
@end

@interface MusicScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation MusicScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session;(void)options; self.window=[[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController=[MusicController new]; [self.window makeKeyAndVisible]; musicLog(@"scene-connected");
}
- (void)sceneDidEnterBackground:(UIScene *)scene { (void)scene; musicLog(@"scene-background"); }
- (void)sceneWillEnterForeground:(UIScene *)scene { (void)scene; musicLog(@"scene-foreground"); }
- (void)sceneDidDisconnect:(UIScene *)scene { (void)scene; musicLog(@"scene-disconnected"); }
@end
@implementation MusicApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application;(void)options; self.music = [MusicSession new]; musicLog(@"process-start"); return YES;
}
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)application;(void)options; return [UISceneConfiguration configurationWithName:@"Music" sessionRole:session.role];
}
- (void)applicationWillTerminate:(UIApplication *)application { (void)application; musicLog(@"process-terminate"); }
@end
int main(int argc,char **argv) { @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(MusicApp.class)); } }
