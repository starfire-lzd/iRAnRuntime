// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include "transport.h"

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

static OSStatus configureStream(Encoder *e, CMVideoDimensions size) {
    bool hevc = e->codec == kCMVideoCodecType_HEVC;
    size_t sizes[3] = {0};
    NSData *data = runtimeVideoConfigureEncoder(e->fd, hevc, size.width, size.height, sizes);
    if (!data) return kVTVideoEncoderMalfunctionErr;
    const uint8_t *bytes = data.bytes;
    const uint8_t *params[3] = {bytes, bytes + sizes[0], NULL};
    if (!hevc)
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, params, sizes, 4, &e->format);

    // HEVC csd-0 contains VPS, SPS and PPS together, possibly alongside SEI.
    const uint8_t **sets = params;
    size_t *counts = sizes;
    __block unsigned mask = 0;
    runtimeVideoEachNAL(bytes, data.length, ^(const uint8_t *nal, size_t count) {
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

static OSStatus encodeFrame(void *obj, void *source, CVImageBufferRef image, CMTime pts, CMTime duration,
                            CFDictionaryRef properties, VTEncodeInfoFlags *flags) {
    @autoreleasepool {
        Encoder *e = CMBaseObjectGetDerivedStorage(obj);
        if (flags) *flags = 0;
        uint8_t sync = properties && CFDictionaryGetValue(properties, kVTEncodeFrameOptionKey_ForceKeyFrame) == kCFBooleanTrue;
        bool keyFrame = false;
        NSData *bytes = nil;
        if (runtimeVideoTransfer(e->fd, &sync, 1, true) &&
            runtimeVideoWritePixels(e->fd, image, e->size.width, e->size.height))
            bytes = runtimeVideoReadFrame(e->fd, &keyFrame);
        if (!bytes) {
            fprintf(stderr, "RuntimeVideo transfer failed format=%08x errno=%d\n", CVPixelBufferGetPixelFormatType(image), errno);
            invalidate(obj);
            return kVTVideoEncoderMalfunctionErr;
        }
        NSData *data = runtimeVideoLengthPrefixedSample(bytes.bytes, bytes.length);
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
        if (!keyFrame) {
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
    int fd = runtimeVideoOpenEncoder();
    if (fd < 0) {
        fprintf(stderr, "RuntimeVideo host open failed errno=%d\n", errno);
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
