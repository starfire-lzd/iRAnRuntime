// SPDX-License-Identifier: GPL-3.0-or-later
#import <AVFoundation/AVFoundation.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <unistd.h>

@interface BoardCallProbe : NSObject
@property(nonatomic, strong) AVAudioEngine *engine;
@property(nonatomic, strong) id assertion;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) dispatch_source_t timer;
@property(nonatomic) BOOL finished;
@property(nonatomic) BOOL active, call;
@property(nonatomic) BOOL tapped;
@property(nonatomic) BOOL configured;
@property(nonatomic, copy) NSString *previousCategory;
@property(nonatomic, copy) NSString *previousMode;
@property(nonatomic) AVAudioSessionCategoryOptions previousOptions;
- (void)start;
@end

@implementation BoardCallProbe {
    int sockets[2];
    NSUInteger controls[2], endings[2], media[2], sent[2], inputFrames, signalFrames, sendErrors;
}
- (instancetype)init {
    if ((self = [super init])) {
        sockets[0] = sockets[1] = -1;
        self.queue = dispatch_queue_create("dev.iosruntime.BoardCall", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}
- (BOOL)openLoopback {
    struct sockaddr_in addresses[2] = {0};
    for (int i = 0; i < 2; ++i) {
        sockets[i] = socket(AF_INET, SOCK_DGRAM, 0);
        addresses[i].sin_len = sizeof(addresses[i]);
        addresses[i].sin_family = AF_INET;
        addresses[i].sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (sockets[i] < 0 || bind(sockets[i], (struct sockaddr *)&addresses[i], sizeof(addresses[i])))
            return NO;
        socklen_t size = sizeof(addresses[i]);
        if (getsockname(sockets[i], (struct sockaddr *)&addresses[i], &size) ||
            fcntl(sockets[i], F_SETFL, O_NONBLOCK) < 0) return NO;
    }
    for (int i = 0; i < 2; ++i)
        if (connect(sockets[i], (struct sockaddr *)&addresses[1 - i], sizeof(addresses[i]))) return NO;
    return YES;
}
- (void)drain {
    for (int i = 0; i < 2; ++i) {
        unsigned char packet[1200];
        ssize_t size;
        while ((size = recv(sockets[i], packet, sizeof(packet), 0)) > 0) {
            if (size == 2 && packet[0] == 'C' && packet[1] == 'S') ++controls[i];
            else if (size == 2 && packet[0] == 'C' && packet[1] == 'E') ++endings[i];
            else if (size > 1 && packet[0] == 'M') ++media[i];
        }
    }
}
- (void)startInput {
    if (self.finished || !self.active) return;
    self.engine = [AVAudioEngine new];
    @try {
        AVAudioInputNode *input = self.engine.inputNode;
        AVAudioFormat *format = [input outputFormatForBus:0];
        if (!format.channelCount || format.sampleRate <= 0) {
            NSLog(@"BoardCall media unavailable=input-format");
            return;
        }
        __weak BoardCallProbe *owner = self;
        [input installTapOnBus:0 bufferSize:256 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
            (void)when;
            BoardCallProbe *probe = owner;
            if (!probe || !buffer.frameLength) return;
            const AudioBufferList *buffers = buffer.audioBufferList;
            if (!buffers->mNumberBuffers || !buffers->mBuffers[0].mDataByteSize) return;
            const AudioBuffer *first = &buffers->mBuffers[0];
            NSUInteger bytes = MIN((NSUInteger)first->mDataByteSize, (NSUInteger)1024);
            AVAudioFrameCount frames = buffer.frameLength;
            NSUInteger signal = 0;
            if (buffer.floatChannelData) {
                const float *samples = buffer.floatChannelData[0];
                for (AVAudioFrameCount i = 0; i < frames; i++) signal += samples[i] != 0;
            }
            NSMutableData *packet = [NSMutableData dataWithLength:bytes + 1];
            ((unsigned char *)packet.mutableBytes)[0] = 'M';
            memcpy((unsigned char *)packet.mutableBytes + 1, first->mData, bytes);
            dispatch_async(probe.queue, ^{
                if (probe.finished) return;
                probe->inputFrames += frames;
                probe->signalFrames += signal;
                for (int i = 0; i < 2; ++i) {
                    if (probe->sockets[i] < 0) continue;
                    if (send(probe->sockets[i], packet.bytes, packet.length, 0) == (ssize_t)packet.length)
                        ++probe->sent[i];
                    else ++probe->sendErrors;
                }
                [probe drain];
            });
        }];
        self.tapped = YES;
        NSError *error = nil;
        BOOL started = [self.engine startAndReturnError:&error];
        NSLog(@"BoardCall media input-start=%d rate=%.0f channels=%u error=%@",
            started, format.sampleRate, format.channelCount, error);
    } @catch (NSException *exception) {
        NSLog(@"BoardCall media unavailable=exception name=%@ reason=%@", exception.name, exception.reason);
    }
}
- (void)finish {
    if (self.finished) return;
    [self.engine stop];
    if (self.tapped) [self.engine.inputNode removeTapOnBus:0];
    dispatch_sync(self.queue, ^{
        self.finished = YES;
        NSLog(@"BoardCall input frames=%lu nonzero=%lu", (unsigned long)self->inputFrames, (unsigned long)self->signalFrames);
        if (!self.call) return;
        const unsigned char end[] = {'C', 'E'};
        for (int i = 0; i < 2; ++i)
            if (self->sockets[i] >= 0 && send(self->sockets[i], end, sizeof(end), 0) != sizeof(end))
                ++self->sendErrors;
        [self drain];
        if (self.timer) dispatch_source_cancel(self.timer);
        self.timer = nil;
        NSLog(@"BoardCall transport control-recv=%lu,%lu end-recv=%lu,%lu media-input=%lu media-sent=%lu,%lu media-recv=%lu,%lu send-errors=%lu control-pass=%d media-pass=%d",
            (unsigned long)self->controls[0], (unsigned long)self->controls[1],
            (unsigned long)self->endings[0], (unsigned long)self->endings[1],
            (unsigned long)self->inputFrames, (unsigned long)self->sent[0], (unsigned long)self->sent[1],
            (unsigned long)self->media[0], (unsigned long)self->media[1], (unsigned long)self->sendErrors,
            self->controls[0] > 0 && self->controls[1] > 0 && self->endings[0] > 0 && self->endings[1] > 0,
            self->signalFrames > 0 && self->media[0] > 0 && self->media[1] > 0);
        for (int i = 0; i < 2; ++i) {
            if (self->sockets[i] >= 0) close(self->sockets[i]);
            self->sockets[i] = -1;
        }
    });
    NSError *error = nil;
    BOOL ended = !self.active || [AVAudioSession.sharedInstance setActive:NO
        withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:&error];
    NSLog(@"BoardCall session end=%d was-active=%d error=%@", ended, self.active, error);
    if (self.configured) {
        error = nil;
        BOOL restored = [AVAudioSession.sharedInstance setCategory:self.previousCategory
            mode:self.previousMode options:self.previousOptions error:&error];
        NSLog(@"BoardCall session restore=%d error=%@", restored, error);
    }
    error = nil;
    BOOL released = [self.assertion invalidateSyncWithError:&error];
    NSLog(@"BoardCall assertion reason=%d release=%d error=%@", self.call ? 12 : 23, released, error);
    self.assertion = nil;
    self.engine = nil;
}
- (void)start {
    id attribute = [NSClassFromString(@"RBSLegacyAttribute") attributeWithReason:(self.call ? 12 : 23) flags:1];
    self.assertion = assertionFor(self.call ? @"BoardCall VoIP" : @"BoardCall recording", attribute ? @[attribute] : @[]);
    NSError *error = nil;
    BOOL acquired = attribute && [self.assertion acquireWithError:&error];
    NSLog(@"BoardCall assertion reason=%d acquire=%d pid=%d error=%@", self.call ? 12 : 23, acquired, getpid(), error);
    AVAudioSession *session = AVAudioSession.sharedInstance;
    self.previousCategory = session.category;
    self.previousMode = session.mode;
    self.previousOptions = session.categoryOptions;
    error = nil;
    self.configured = [session setCategory:(self.call ? AVAudioSessionCategoryPlayAndRecord : AVAudioSessionCategoryRecord)
        mode:AVAudioSessionModeDefault options:0 error:&error];
    NSLog(@"BoardCall session configure=%d category=%@ mode=%@ error=%@",
        self.configured, session.category, session.mode, error);
    dispatch_sync(self.queue, ^{
        if (!self.call) return;
        BOOL opened = [self openLoopback];
        NSLog(@"BoardCall transport loopback-open=%d errno=%d", opened, opened ? 0 : errno);
        if (!opened) return;
        const unsigned char start[] = {'C', 'S'};
        for (int i = 0; i < 2; ++i)
            if (send(self->sockets[i], start, sizeof(start), 0) != sizeof(start)) ++self->sendErrors;
        self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
        dispatch_source_set_timer(self.timer, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(self.timer, ^{ [self drain]; });
        dispatch_resume(self.timer);
    });
    if (self.configured) {
        [session requestRecordPermission:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSLog(@"BoardCall media microphone-allowed=%d finished=%d", granted, self.finished);
                if (!granted || self.finished) return;
                NSError *activationError = nil;
                self.active = [session setActive:YES error:&activationError];
                NSLog(@"BoardCall session activate=%d route=%@ error=%@", self.active,
                    session.currentRoute, activationError);
                if (self.active) [self startInput];
            });
        }];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [self finish];
    });
}
@end

static void runBoardCall(BOOL call) {
    static BoardCallProbe *probe;
    if (probe && !probe.finished) {
        NSLog(@"BoardCall already-running");
        return;
    }
    probe = [BoardCallProbe new];
    probe.call = call;
    [probe start];
}
