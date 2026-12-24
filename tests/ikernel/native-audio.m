// SPDX-License-Identifier: GPL-3.0-or-later
#import <AVFoundation/AVFoundation.h>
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
        fprintf(stderr, "Audio active rate=%.0f channels=%ld outputs=%lu\n",
                session.sampleRate, (long)session.outputNumberOfChannels,
                (unsigned long)session.currentRoute.outputs.count);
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
        [player stop];
        BOOL inactive = [session setActive:NO error:&error];
        return started && playing && elapsed > 0 && inactive ? 0 : 1;
    }
}
