// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <ImageIO/ImageIO.h>
#include <signal.h>
#include <unistd.h>

// 普通客户端，不设置 CoreMedia 服务身份。整个进程的超时也覆盖同步创建调用。
static void timeout_handler(int signal_number) {
    (void)signal_number;
    static const char message[] = "VIDEO timeout after 15 seconds\n";
    write(STDERR_FILENO, message, sizeof(message) - 1);
    _exit(124);
}

typedef struct {
    dispatch_semaphore_t done;
    NSData *data;
    int valid;
} FrameResult;

static const uint8_t start_code[] = {0, 0, 0, 1};

static void encoded(void *context, void *source, OSStatus status,
                    VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)source;
    FrameResult *result = context;
    NSMutableData *output = [NSMutableData data];
    CMFormatDescriptionRef format = sample ? CMSampleBufferGetFormatDescription(sample) : NULL;
    int length_size = 0;
    size_t count = 0;
    if (!status && format && CMSampleBufferDataIsReady(sample) &&
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL,
                                                         &count, &length_size) == noErr) {
        for (size_t i = 0; i < count; i++) {
            const uint8_t *bytes = NULL;
            size_t size = 0;
            if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &bytes,
                    &size, NULL, NULL) != noErr) break;
            [output appendBytes:start_code length:sizeof(start_code)];
            [output appendBytes:bytes length:size];
        }
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
        size_t size = block ? CMBlockBufferGetDataLength(block) : 0;
        NSMutableData *avcc = [NSMutableData dataWithLength:size];
        if (length_size == 4 && size && CMBlockBufferCopyDataBytes(block, 0, size,
                                                                 avcc.mutableBytes) == noErr) {
            const uint8_t *bytes = avcc.bytes;
            size_t offset = 0;
            BOOL slice = NO;
            while (offset + 4 <= size) {
                uint32_t length;
                memcpy(&length, bytes + offset, 4);
                length = CFSwapInt32BigToHost(length);
                offset += 4;
                if (!length || length > size - offset) break;
                unsigned type = bytes[offset] & 31;
                slice |= type == 1 || type == 5;
                [output appendBytes:start_code length:sizeof(start_code)];
                [output appendBytes:bytes + offset length:length];
                offset += length;
            }
            result->valid = count >= 2 && slice && offset == size;
        }
    }
    result->data = output;
    fprintf(stderr, "VIDEO encode callback status=%d flags=%u bytes=%lu valid=%d\n",
            (int)status, (unsigned)flags, (unsigned long)output.length, result->valid);
    dispatch_semaphore_signal(result->done);
}

static int encode(NSString *path) {
    FrameResult result = {dispatch_semaphore_create(0), nil, 0};
    VTCompressionSessionRef session = NULL;
    CVPixelBufferRef pixel = NULL;
    OSStatus status = VTCompressionSessionCreate(NULL, 640, 480, kCMVideoCodecType_H264,
        NULL, NULL, NULL, encoded, &result, &session);
    fprintf(stderr, "VIDEO encode create=%d\n", (int)status);
    if (!status) status = CVPixelBufferCreate(NULL, 640, 480,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, NULL, &pixel);
    if (!status) status = CVPixelBufferLockBaseAddress(pixel, 0);
    if (!status) {
        for (size_t plane = 0; plane < 2; plane++) {
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, plane), plane ? 128 : 80,
                CVPixelBufferGetBytesPerRowOfPlane(pixel, plane) *
                CVPixelBufferGetHeightOfPlane(pixel, plane));
        }
        CVPixelBufferUnlockBaseAddress(pixel, 0);
        status = VTCompressionSessionEncodeFrame(session, pixel, kCMTimeZero,
            CMTimeMake(1, 30), NULL, NULL, NULL);
    }
    if (!status) status = VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
    if (!status) dispatch_semaphore_wait(result.done, DISPATCH_TIME_FOREVER);
    if (session) { VTCompressionSessionInvalidate(session); CFRelease(session); }
    if (pixel) CFRelease(pixel);
    NSError *error = nil;
    BOOL saved = !status && result.valid && [result.data writeToFile:path options:0 error:&error];
    fprintf(stderr, "VIDEO encode status=%d saved=%d error=%s\n", (int)status, saved,
            error ? error.description.UTF8String : "-");
    return saved ? 0 : 1;
}

static void decoded(void *context, void *source, OSStatus status, VTDecodeInfoFlags flags,
                    CVImageBufferRef image, CMTime pts, CMTime duration) {
    (void)source; (void)pts; (void)duration;
    FrameResult *result = context;
    if (!status && image && CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        size_t width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
        void *pixels = CVPixelBufferIsPlanar(image) ? CVPixelBufferGetBaseAddressOfPlane(image, 0)
                                                  : CVPixelBufferGetBaseAddress(image);
        result->valid = width > 0 && height > 0 && pixels != NULL;
        fprintf(stderr, "VIDEO decode pixels=%zux%zu format=%08x first=%u\n",
                width, height, (unsigned)CVPixelBufferGetPixelFormatType(image),
                pixels ? *(const uint8_t *)pixels : 0);
        CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    }
    fprintf(stderr, "VIDEO decode callback status=%d flags=%u valid=%d\n",
            (int)status, (unsigned)flags, result->valid);
    dispatch_semaphore_signal(result->done);
}

static size_t prefix(const uint8_t *bytes, size_t size, size_t offset) {
    if (offset + 3 <= size && bytes[offset] == 0 && bytes[offset + 1] == 0) {
        if (bytes[offset + 2] == 1) return 3;
        if (offset + 4 <= size && bytes[offset + 2] == 0 && bytes[offset + 3] == 1) return 4;
    }
    return 0;
}

static int decode(NSString *path) {
    NSData *input = [NSData dataWithContentsOfFile:path];
    const uint8_t *bytes = input.bytes;
    NSData *sps = nil, *pps = nil;
    NSMutableData *avcc = [NSMutableData data];
    BOOL slice = NO;
    for (size_t offset = 0; offset < input.length;) {
        size_t start = prefix(bytes, input.length, offset);
        if (!start) { offset++; continue; }
        size_t end = offset + start;
        while (end < input.length && !prefix(bytes, input.length, end)) end++;
        size_t length = end - offset - start;
        if (length) {
            const uint8_t *nal = bytes + offset + start;
            unsigned type = nal[0] & 31;
            if (type == 7) sps = [NSData dataWithBytes:nal length:length];
            else if (type == 8) pps = [NSData dataWithBytes:nal length:length];
            else {
                uint32_t size = CFSwapInt32HostToBig((uint32_t)length);
                [avcc appendBytes:&size length:4];
                [avcc appendBytes:nal length:length];
                slice |= type == 1 || type == 5;
            }
        }
        offset = end;
    }
    if (!sps.length || !pps.length || !slice) {
        fprintf(stderr, "VIDEO expected one Annex B AVC frame with SPS/PPS and slice\n");
        return 2;
    }
    const uint8_t *sets[] = {sps.bytes, pps.bytes};
    size_t sizes[] = {sps.length, pps.length};
    CMVideoFormatDescriptionRef format = NULL;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    VTDecompressionSessionRef session = NULL;
    FrameResult result = {dispatch_semaphore_create(0), nil, 0};
    VTDecompressionOutputCallbackRecord callback = {decoded, &result};
    OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &format);
    NSDictionary *attributes = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)};
    if (!status) status = VTDecompressionSessionCreate(NULL, format, NULL,
        (__bridge CFDictionaryRef)attributes, &callback, &session);
    fprintf(stderr, "VIDEO decode create=%d\n", (int)status);
    if (!status) status = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, avcc.length,
        NULL, NULL, 0, avcc.length, 0, &block);
    if (!status) status = CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, avcc.length);
    size_t sample_size = avcc.length;
    CMSampleTimingInfo timing = {CMTimeMake(1, 30), kCMTimeZero, kCMTimeInvalid};
    if (!status) status = CMSampleBufferCreateReady(NULL, block, format, 1, 1, &timing,
        1, &sample_size, &sample);
    if (!status) status = VTDecompressionSessionDecodeFrame(session, sample,
        kVTDecodeFrame_EnableAsynchronousDecompression, NULL, NULL);
    if (!status) status = VTDecompressionSessionFinishDelayedFrames(session);
    if (!status) status = VTDecompressionSessionWaitForAsynchronousFrames(session);
    if (!status) dispatch_semaphore_wait(result.done, DISPATCH_TIME_FOREVER);
    if (session) { VTDecompressionSessionInvalidate(session); CFRelease(session); }
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    if (format) CFRelease(format);
    fprintf(stderr, "VIDEO decode status=%d valid=%d\n", (int)status, result.valid);
    return !status && result.valid ? 0 : 1;
}

static int heic(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    CFStringRef type = source ? CGImageSourceGetType(source) : NULL;
    BOOL is_heic = type && (CFEqual(type, CFSTR("public.heic")) || CFEqual(type, CFSTR("public.heif")));
    CGImageRef image = is_heic ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    size_t width = image ? CGImageGetWidth(image) : 0;
    size_t height = image ? CGImageGetHeight(image) : 0;
    CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = width && height ? CGBitmapContextCreate(NULL, width, height, 8,
        width * 4, color, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
    if (context) CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    // 数据提供者取像素会强制执行 ImageIO 的延迟解码，不能只以尺寸或 CGImage 创建成功验收。
    CFDataRef pixels = image ? CGDataProviderCopyData(CGImageGetDataProvider(image)) : NULL;
    BOOL valid = context && pixels &&
        (size_t)CFDataGetLength(pixels) >= CGImageGetBytesPerRow(image) * height;
    fprintf(stderr, "VIDEO heic pixels=%zux%zu bytes=%ld valid=%d\n", width, height,
        pixels ? (long)CFDataGetLength(pixels) : 0L, valid);
    if (pixels) CFRelease(pixels);
    if (context) CGContextRelease(context);
    CGColorSpaceRelease(color);
    if (image) CGImageRelease(image);
    if (source) CFRelease(source);
    return valid ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) {
            fprintf(stderr, "usage: video-client encode output.h264 | decode single-frame.h264 | heic image.heic\n");
            return 2;
        }
        signal(SIGALRM, timeout_handler);
        alarm(15);
        NSString *mode = @(argv[1]), *path = @(argv[2]);
        fprintf(stderr, "VIDEO client pid=%d mode=%s\n", getpid(), argv[1]);
        int status = [mode isEqualToString:@"encode"] ? encode(path) :
            [mode isEqualToString:@"decode"] ? decode(path) :
            [mode isEqualToString:@"heic"] ? heic(path) : 2;
        alarm(0);
        return status;
    }
}
