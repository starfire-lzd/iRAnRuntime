// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../guest/runtime-services/video/decoder.h"
#include <assert.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        int fd = atoi(argv[1]);
        NSData *sps = [NSData dataWithBytes:"\x67\x42" length:2];
        NSData *pps = [NSData dataWithBytes:"\x68\xce" length:2];
        NSData *annex = [NSData dataWithBytes:"\0\0\0\1\x65\x11" length:6];
        VideoDecoder decoder;
        assert(!video_decoder_configure(&decoder, fd, 65, 32, @[sps, pps]));
        assert(video_decoder_configure(&decoder, fd, 66, 32, @[sps, pps]) && decoder.format == '420v');
        CVPixelBufferRef pixel;
        assert(!CVPixelBufferCreate(NULL, 66, 32, '420v', NULL, &pixel));
        __block int next = 2;
        CVPixelBufferRef (^buffer)(uint32_t) = ^CVPixelBufferRef(uint32_t tag) {
            assert(tag == next);
            return pixel;
        };
        void (^deliver)(uint32_t) = ^(uint32_t tag) {
            assert(tag == next--);
            assert(!CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly));
            unsigned index = tag - 1;
            for (int i = 0; i < 2; ++i) {
                uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, i);
                size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, i);
                for (size_t row = 0; row < (32u >> i); ++row)
                    for (size_t x = 0; x < 66; ++x)
                        assert(base[row * stride + x] == (uint8_t)index++);
            }
            CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
        };
        assert(video_decoder_submit(&decoder, annex, buffer, deliver));
        assert(video_decoder_submit(&decoder, annex, buffer, deliver));
        assert(next == 2);
        assert(video_decoder_submit(&decoder, nil, buffer, deliver));
        assert(next == 0);
        assert(!video_decoder_submit(&decoder, annex, buffer, deliver));
        CVPixelBufferRelease(pixel);
    }
}
