// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "../../runtime-video/transport.h"

typedef struct {
    int fd;
    uint32_t width, height;
    OSType format;
    uint32_t submitted;
    bool drained;
} VideoDecoder;

// ikernel consumes the admission byte when opening the decoder device.
// The caller owns the descriptor and closes it after drain or any failure.
static inline bool video_decoder_configure(VideoDecoder *decoder, int fd, uint32_t width, uint32_t height,
                                           NSArray<NSData *> *sets) {
    bool hevc = sets.count == 3;
    if ((!hevc && sets.count != 2) || !width || !height || ((width | height) & 1) ||
        width > 4096 || height > 4096 || width * height > 4096 * 2304) return false;
    uint32_t header[] = {htonl(hevc ? 0x49485631 : 0x49415631), htonl(width), htonl(height)};
    if (!runtimeVideoTransfer(fd, header, sizeof header, true)) return false;
    for (NSData *set in sets) {
        if (!set.length || set.length > UINT16_MAX) return false;
        uint32_t length = htonl((uint32_t)set.length);
        if (!runtimeVideoTransfer(fd, &length, sizeof length, true) ||
            !runtimeVideoTransfer(fd, (void *)set.bytes, set.length, true)) return false;
    }
    uint32_t depth;
    if (!runtimeVideoTransfer(fd, &depth, sizeof depth, false)) return false;
    if (depth && (!hevc || ntohl(depth) != 10)) return false;
    *decoder = (VideoDecoder){
        .fd = fd, .width = width, .height = height,
        .format = depth ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                        : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    };
    return true;
}

// A nil access unit drains the session. Output may belong to an older submission.
static inline bool video_decoder_submit(VideoDecoder *decoder, NSData *annex,
                                        CVPixelBufferRef (^buffer)(uint32_t),
                                        void (^deliver)(uint32_t)) {
    if (decoder->drained || (annex && (annex.length < 4 || annex.length > 4 * 1024 * 1024))) return false;
    int fd = decoder->fd;
    uint32_t tag = annex ? ++decoder->submitted : 0;
    decoder->drained = !annex;
    uint32_t request[] = {htonl((uint32_t)annex.length), htonl(tag)};
    if (!runtimeVideoTransfer(fd, request, annex ? sizeof request : sizeof request[0], true)) return false;
    if (annex && !runtimeVideoTransfer(fd, (void *)annex.bytes, annex.length, true)) return false;
    for (;;) {
        uint32_t output;
        if (!runtimeVideoTransfer(fd, &output, sizeof output, false)) return false;
        if (!output) return true;
        output = ntohl(output);
        CVPixelBufferRef pixel = buffer(output);
        if (!pixel || CVPixelBufferGetPlaneCount(pixel) != 2 ||
            CVPixelBufferGetWidth(pixel) != decoder->width || CVPixelBufferGetHeight(pixel) != decoder->height ||
            CVPixelBufferGetPixelFormatType(pixel) != decoder->format) return false;
        OSType format = CVPixelBufferGetPixelFormatType(pixel);
        bool wide = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
        if (CVPixelBufferLockBaseAddress(pixel, 0)) return false;
        size_t row = CVPixelBufferGetWidth(pixel) * (wide ? 2 : 1);
        bool ok = true;
        for (size_t i = 0; i < 2 && ok; ++i) {
            uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, i);
            size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, i);
            size_t rows = CVPixelBufferGetHeightOfPlane(pixel, i);
            if (stride == row) ok = runtimeVideoTransfer(fd, base, rows * row, false);
            else for (size_t y = 0; y < rows && ok; ++y)
                ok = runtimeVideoTransfer(fd, base + stride * y, row, false);
        }
        CVPixelBufferUnlockBaseAddress(pixel, 0);
        if (!ok) return false;
        deliver(output);
    }
}
