// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef RUNTIME_VIDEO_TRANSPORT_H
#define RUNTIME_VIDEO_TRANSPORT_H
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

static inline bool runtimeVideoTransfer(int fd, void *buffer, size_t length, bool writing) {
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

// Android uses both three- and four-byte Annex B start codes.
static inline void runtimeVideoEachNAL(const uint8_t *bytes, size_t size, void (^visit)(const uint8_t *, size_t)) {
    size_t start = 0;
    for (size_t i = 0; i <= size; ++i) {
        if (i != size && (i + 3 > size || bytes[i] || bytes[i + 1] || bytes[i + 2] != 1)) continue;
        size_t end = i;
        if (i < size && i && !bytes[i - 1]) --end;
        if (start && end > start) visit(bytes + start, end - start);
        start = i + 3;
    }
}

static inline NSData *runtimeVideoLengthPrefixedSample(const uint8_t *bytes, size_t size) {
    NSMutableData *sample = [NSMutableData dataWithCapacity:size];
    runtimeVideoEachNAL(bytes, size, ^(const uint8_t *nal, size_t count) {
        uint32_t length = htonl(count);
        [sample appendBytes:&length length:4];
        [sample appendBytes:nal length:count];
    });
    return sample;
}

static inline int runtimeVideoOpenEncoder(void) {
    int fd = open("/dev/idroid-video-encoder", O_RDWR);
    if (fd < 0) return -1;
    struct timeval timeout = {4, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    uint8_t version;
    if (!runtimeVideoTransfer(fd, &version, 1, false) || !(version & 0x80)) {
        close(fd);
        return -1;
    }
    return fd;
}

// AVC returns separate SPS/PPS lengths; HEVC returns one Annex B blob.
static inline NSData *runtimeVideoConfigureEncoder(int fd, bool hevc, uint32_t width,
                                                   uint32_t height, size_t sizes[2]) {
    uint32_t header[] = {htonl(hevc ? 0x45485643 : 0x45415643), htonl(width), htonl(height)};
    uint32_t lengths[2] = {0};
    if (!runtimeVideoTransfer(fd, header, sizeof header, true) ||
        !runtimeVideoTransfer(fd, lengths, hevc ? sizeof lengths[0] : sizeof lengths, false)) return nil;
    sizes[0] = ntohl(lengths[0]);
    sizes[1] = ntohl(lengths[1]);
    size_t total = sizes[0] + sizes[1];
    if (!sizes[0] || (!hevc && !sizes[1]) || total > 4096) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:total];
    return runtimeVideoTransfer(fd, data.mutableBytes, total, false) ? data : nil;
}

static inline bool runtimeVideoWritePixels(int fd, CVPixelBufferRef image, size_t width, size_t height) {
    OSType format = CVPixelBufferGetPixelFormatType(image);
    bool full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    if ((!full && format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ||
        CVPixelBufferGetWidth(image) != width ||
        CVPixelBufferGetHeight(image) != height ||
        CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly)) return false;
    NSMutableData *packed = full ? [NSMutableData dataWithLength:width * height] : nil;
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
            ok = runtimeVideoTransfer(fd, dst, width * rows, true);
        } else if (pitch == width) ok = runtimeVideoTransfer(fd, base, pitch * rows, true);
        else for (size_t row = 0; row < rows && ok; ++row)
            ok = runtimeVideoTransfer(fd, base + pitch * row, width, true);
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    return ok;
}

// Call after sending the force-key-frame byte and the NV12 planes.
static inline NSData *runtimeVideoReadFrame(int fd, bool *keyFrame) {
    uint32_t raw;
    if (!runtimeVideoTransfer(fd, &raw, sizeof raw, false)) return nil;
    int32_t signedSize = (int32_t)ntohl(raw);
    size_t size = (size_t)llabs((long long)signedSize);
    if (!size || size > 4 * 1024 * 1024) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:size];
    if (!runtimeVideoTransfer(fd, data.mutableBytes, size, false)) return nil;
    *keyFrame = signedSize > 0;
    return data;
}
#endif
