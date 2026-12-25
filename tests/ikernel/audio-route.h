// SPDX-License-Identifier: GPL-3.0-or-later
#import <AVFoundation/AVFoundation.h>

static NSString *audioRouteSnapshot(NSString *phase) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSArray<AVAudioSessionPortDescription *> *outputs = session.currentRoute.outputs;
    NSMutableString *line = [NSMutableString stringWithFormat:
        @"route phase=%@ rate=%.0f channels=%ld outputs=%lu", phase, session.sampleRate,
        (long)session.outputNumberOfChannels, (unsigned long)outputs.count];
    for (AVAudioSessionPortDescription *port in outputs) {
        [line appendFormat:@" [type=%@ uid=%@ speaker=%d hdmi=%d]", port.portType, port.UID,
            [port.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker],
            [port.portType isEqualToString:AVAudioSessionPortHDMI]];
    }
    return line;
}
