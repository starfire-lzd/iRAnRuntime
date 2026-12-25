// SPDX-License-Identifier: GPL-3.0-or-later
#import "audio-route.h"
#import <Foundation/Foundation.h>
#include <stdio.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) {
            fprintf(stderr, "usage: native-audio /path/to/track.wav\n");
            return 2;
        }
        NSError *error = nil;
        AVAudioSession *session = AVAudioSession.sharedInstance;
        if (![session setCategory:AVAudioSessionCategoryPlayback error:&error] ||
            ![session setActive:YES error:&error]) {
            fprintf(stderr, "Audio session failed: %s\n", error.description.UTF8String);
            return 1;
        }
        fprintf(stderr, "%s\n", audioRouteSnapshot(@"active").UTF8String);
        NSURL *file = [NSURL fileURLWithPath:@(argv[1])];
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithContentsOfURL:file error:&error];
        player.numberOfLoops = -1;
        BOOL prepared = [player prepareToPlay];
        BOOL started = [player play];
        fprintf(stderr, "Audio prepared=%d started=%d duration=%.3f error=%s\n",
                prepared, started, player.duration, error ? error.description.UTF8String : "-");
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2]];
        BOOL playing = player.isPlaying;
        NSTimeInterval elapsed = player.currentTime;
        fprintf(stderr, "Audio playing=%d currentTime=%.3f\n", playing, elapsed);
        BOOL routed = session.currentRoute.outputs.count > 0;
        fprintf(stderr, "%s\n", audioRouteSnapshot(@"play").UTF8String);
        [player pause];
        BOOL paused = !player.isPlaying;
        fprintf(stderr, "Audio paused=%d %s\n", paused, audioRouteSnapshot(@"pause").UTF8String);
        BOOL resumed = [player play];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
        resumed = resumed && player.isPlaying;
        fprintf(stderr, "Audio resumed=%d currentTime=%.3f %s\n", resumed, player.currentTime,
                audioRouteSnapshot(@"resume").UTF8String);
        [player stop];
        error = nil;
        BOOL inactive = [session setActive:NO error:&error];
        fprintf(stderr, "Audio inactive=%d error=%s %s\n", inactive,
                error ? error.description.UTF8String : "-", audioRouteSnapshot(@"stop").UTF8String);
        return prepared && started && playing && elapsed > 0 && routed && paused && resumed && inactive ? 0 : 1;
    }
}
