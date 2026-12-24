// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

// VideoToolbox encoder SPI for the arm64e guest, matching the CMBaseObject
// layout used by the kernel's VideoToolbox decoder.
extern OSStatus CMDerivedObjectCreate(CFAllocatorRef, const void *, void *, void **);
extern void *VTVideoEncoderGetClassID(void);
extern void *CMBaseObjectGetDerivedStorage(void *);
extern OSStatus VTEncoderSessionSetPixelBufferAttributes(void *, CFDictionaryRef);
extern OSStatus VTEncoderSessionEmitEncodedFrame(void *, void *, OSStatus, VTEncodeInfoFlags, CMSampleBufferRef);
typedef OSStatus (*Factory)(CMVideoCodecType, CFAllocatorRef, void **);
extern OSStatus VTRegisterVideoEncoderWithInfo(CMVideoCodecType, CFDictionaryRef, Factory);

typedef struct {
    int fd;
    CMVideoCodecType codec;
    void *session;
    CMVideoDimensions size;
    CMVideoFormatDescriptionRef format;
    unsigned frames;
} Encoder;

static bool transfer(int fd, void *buffer, size_t length, bool writing) {
    uint8_t *p = buffer;
    while (length) {
        ssize_t n = writing ? write(fd, p, length) : read(fd, p, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n;
        length -= n;
    }
    return true;
}

static OSStatus invalidate(void *obj) {
    Encoder *e = CMBaseObjectGetDerivedStorage(obj);
    if (e->fd >= 0) {
        close(e->fd);
        e->fd = -1;
    }
    return noErr;
}

static void finalize(void *obj) {
    Encoder *e = CMBaseObjectGetDerivedStorage(obj);
    invalidate(obj);
    if (e->format) CFRelease(e->format);
}

// Android uses both three- and four-byte Annex B start codes.
static void eachNAL(const uint8_t *bytes, size_t size, void (^visit)(const uint8_t *, size_t)) {
    size_t start = 0;
    for (size_t i = 0; i <= size; ++i) {
        if (i != size && (i + 3 > size || bytes[i] || bytes[i + 1] || bytes[i + 2] != 1)) continue;
        size_t end = i;
        if (i < size && i && !bytes[i - 1]) --end;
        if (start && end > start) visit(bytes + start, end - start);
        start = i + 3;
    }
}

static NSData *lengthPrefixedSample(const uint8_t *bytes, size_t size) {
    NSMutableData *sample = [NSMutableData dataWithCapacity:size];
    eachNAL(bytes, size, ^(const uint8_t *nal, size_t count) {
        uint32_t length = htonl(count);
        [sample appendBytes:&length length:4];
        [sample appendBytes:nal length:count];
    });
    return sample;
}

static OSStatus configureStream(Encoder *e, CMVideoDimensions size) {
    bool hevc = e->codec == kCMVideoCodecType_HEVC;
    uint32_t header[] = {htonl(hevc ? 'EHVC' : 'EAVC'), htonl(size.width), htonl(size.height)};
    uint32_t lengths[2] = {0};
    if (!transfer(e->fd, header, sizeof header, true) ||
        !transfer(e->fd, lengths, hevc ? sizeof lengths[0] : sizeof lengths, false))
        return kVTVideoEncoderNotAvailableNowErr;

    size_t sizes[] = {ntohl(lengths[0]), ntohl(lengths[1]), 0};
    uint8_t data[4096];
    size_t total = sizes[0] + sizes[1];
    if (!sizes[0] || (!hevc && !sizes[1]) || total > sizeof data ||
        !transfer(e->fd, data, total, false)) return kVTVideoEncoderMalfunctionErr;
    const uint8_t *params[3] = {data, data + sizes[0], NULL};
    if (!hevc)
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, params, sizes, 4, &e->format);

    // HEVC csd-0 contains VPS, SPS and PPS together, possibly alongside SEI.
    const uint8_t **sets = params;
    size_t *counts = sizes;
    __block unsigned mask = 0;
    eachNAL(data, total, ^(const uint8_t *nal, size_t count) {
        if (count < 2) return;
        unsigned type = (nal[0] >> 1) & 63;
        if (type < 32 || type > 34) return;
        sets[type - 32] = nal;
        counts[type - 32] = count;
        mask |= 1u << (type - 32);
    });
    if (mask != 7) return kVTVideoEncoderMalfunctionErr;
    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, 3, params, sizes, 4, NULL, &e->format);
}

static OSStatus startSession(void *obj, void *session, CMVideoDimensions size, CFDictionaryRef attributes) {
    Encoder *e = CMBaseObjectGetDerivedStorage(obj);
    OSStatus status = configureStream(e, size);
    if (status) return status;
    e->session = session;
    e->size = size;
    NSDictionary *layout = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @[
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        ],
        (id)kCVPixelBufferWidthKey: @(size.width), (id)kCVPixelBufferHeightKey: @(size.height),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    fprintf(stderr, "RuntimeVideo MediaCodec %s %dx%d ready\n",
            e->codec == kCMVideoCodecType_HEVC ? "HEVC" : "AVC", size.width, size.height);
    return VTEncoderSessionSetPixelBufferAttributes(session, (__bridge CFDictionaryRef)layout);
}

static bool sendPixels(Encoder *e, CVPixelBufferRef image) {
    OSType format = CVPixelBufferGetPixelFormatType(image);
    bool full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if ((!full && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ||
        CVPixelBufferGetWidth(image) != (size_t)e->size.width ||
        CVPixelBufferGetHeight(image) != (size_t)e->size.height ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) return false;
    size_t width = e->size.width;
    NSMutableData *packed = full ? [NSMutableData dataWithLength:width * e->size.height] : nil;
    bool ok = true;
    for (size_t i = 0; i < 2 && ok; ++i) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(image, i);
        size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(image, i);
        size_t rows = CVPixelBufferGetHeightOfPlane(image, i);
        if (full) {
            // EAVC expects video-range NV12 (Y 16..235, Cb/Cr 16..240).
            uint8_t *dst = packed.mutableBytes;
            unsigned range = i ? 224 : 219;
            for (size_t y = 0; y < rows; ++y)
                for (size_t x = 0; x < width; ++x)
                    dst[y * width + x] = 16 + (base[y * pitch + x] * range + 127) / 255;
            ok = transfer(e->fd, dst, width * rows, true);
        } else if (pitch == width) ok = transfer(e->fd, base, pitch * rows, true);
        else for (size_t row = 0; row < rows && ok; ++row)
            ok = transfer(e->fd, base + pitch * row, e->size.width, true);
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return ok;
}

static OSStatus encodeFrame(void *obj, void *source, CVImageBufferRef image, CMTime pts, CMTime duration,
                            CFDictionaryRef properties, VTEncodeInfoFlags *flags) {
    @autoreleasepool {
        Encoder *e = CMBaseObjectGetDerivedStorage(obj);
        if (flags) *flags = 0;
        uint8_t sync = properties && CFDictionaryGetValue(properties, kVTEncodeFrameOptionKey_ForceKeyFrame) == kCFBooleanTrue;
        uint32_t raw;
        if (!transfer(e->fd, &sync, 1, true) || !sendPixels(e, image) ||
            !transfer(e->fd, &raw, 4, false)) {
            fprintf(stderr, "RuntimeVideo transfer failed format=%08x errno=%d\n", CVPixelBufferGetPixelFormatType(image), errno);
            invalidate(obj);
            return kVTVideoEncoderMalfunctionErr;
        }
        int32_t signedSize = (int32_t)ntohl(raw);
        size_t size = (size_t)llabs((long long)signedSize);
        if (!size || size > 4 * 1024 * 1024) {
            invalidate(obj);
            return kVTVideoEncoderMalfunctionErr;
        }
        NSMutableData *bytes = [NSMutableData dataWithLength:size];
        if (!transfer(e->fd, bytes.mutableBytes, size, false)) {
            invalidate(obj);
            return kVTVideoEncoderMalfunctionErr;
        }
        NSData *data = lengthPrefixedSample(bytes.bytes, size);
        size_t length = data.length;
        if (!length) return kVTVideoEncoderMalfunctionErr;
        CMBlockBufferRef buffer = NULL;
        OSStatus status = CMBlockBufferCreateWithMemoryBlock(NULL, NULL, length, NULL, NULL, 0, length, 0, &buffer);
        if (status) return status;
        status = CMBlockBufferReplaceDataBytes(data.bytes, buffer, 0, length);
        CMSampleTimingInfo timing = {duration, pts, pts};
        CMSampleBufferRef sample = NULL;
        if (!status) status = CMSampleBufferCreateReady(NULL, buffer, e->format, 1, 1, &timing, 1, &length, &sample);
        CFRelease(buffer);
        if (status) return status;
        if (signedSize < 0) {
            CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
            CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0),
                                 kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
        }
        status = VTEncoderSessionEmitEncodedFrame(e->session, source, 0, 0, sample);
        CFRelease(sample);
        if (++e->frames == 1 || e->frames % 30 == 0 || status)
            fprintf(stderr, "RuntimeVideo MediaCodec frame=%u bytes=%zu status=%d\n", e->frames, length, status);
        return status;
    }
}

static OSStatus completeFrames(void *obj, CMTime until) {
    // Every output is delivered synchronously before encodeFrame returns.
    return noErr;
}

static OSStatus supportedProperties(void *obj, CFDictionaryRef *out) {
    *out = CFDictionaryCreate(NULL, NULL, NULL, 0, NULL, NULL);
    return noErr;
}

static OSStatus setProperty(void *obj, CFStringRef key, CFTypeRef value) {
    return kVTPropertyNotSupportedErr;
}

static OSStatus copyProperty(void *obj, CFStringRef key, CFAllocatorRef allocator, CFTypeRef *out) {
    return kVTPropertyNotSupportedErr;
}

static const void *const base[] = {
    (void *)1, (void *)sizeof(Encoder), NULL, invalidate, finalize, NULL, copyProperty, setProperty, NULL, NULL
};
static const void *const encoder[] = {
    (void *)1, startSession, encodeFrame, completeFrames, supportedProperties,
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL
};
static const void *const table[] = {NULL, base, encoder};

static OSStatus makeEncoder(CMVideoCodecType type, CFAllocatorRef alloc, void **out) {
    if (!out || (type != 'ftvc' && type != kCMVideoCodecType_H264 && type != kCMVideoCodecType_HEVC)) return kVTParameterErr;
    int fd = open("/dev/idroid-video-encoder", O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "RuntimeVideo host open failed errno=%d\n", errno);
        return kVTVideoEncoderNotAvailableNowErr;
    }
    struct timeval timeout = {4, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    uint8_t version;
    if (!transfer(fd, &version, 1, false) || !(version & 0x80)) {
        close(fd);
        return kVTVideoEncoderNotAvailableNowErr;
    }
    OSStatus status = CMDerivedObjectCreate(alloc, table, VTVideoEncoderGetClassID(), out);
    if (status) close(fd);
    else {
        Encoder *e = CMBaseObjectGetDerivedStorage(*out);
        *e = (Encoder){.fd = fd, .codec = type};
    }
    return status;
}

// VideoToolbox resolves this entry point by name in H264H7.videoencoder.
__attribute__((visibility("default"))) void H264H7EncoderRegister(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static NSDictionary *display, *video;
        display = @{@"VTRating": @1000000, @"VTIsHardwareAccelerated": @YES};
        video = @{@"VTRating": @500, @"VTIsHardwareAccelerated": @YES};
        const CMVideoCodecType types[] = {'ftvc', kCMVideoCodecType_H264, kCMVideoCodecType_HEVC};
        for (size_t i = 0; i < sizeof types / sizeof *types; ++i) {
            CMVideoCodecType type = types[i];
            NSDictionary *info = type == 'ftvc' ? display : video;
            OSStatus status = VTRegisterVideoEncoderWithInfo(type, (__bridge CFDictionaryRef)info, makeEncoder);
            uint32_t name = htonl(type);
            fprintf(stderr, "RuntimeVideo %.4s registration status=%d\n", (const char *)&name, status);
        }
    });
}
