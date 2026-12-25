// SPDX-License-Identifier: GPL-3.0-or-later
#include "../../guest/runtime-video/transport.h"
#include <assert.h>

static void configuration(bool hevc) {
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    uint32_t lengths[] = {htonl(3), htonl(2)};
    assert(runtimeVideoTransfer(pair[1], lengths, hevc ? 4 : 8, true));
    uint8_t params[] = {1, 2, 3, 4, 5};
    assert(runtimeVideoTransfer(pair[1], params, hevc ? 3 : 5, true));
    size_t sizes[2];
    NSData *data = runtimeVideoConfigureEncoder(pair[0], hevc, 64, 32, sizes);
    assert(data.length == (hevc ? 3 : 5));
    assert(sizes[0] == 3 && sizes[1] == (hevc ? 0 : 2));
    assert(!memcmp(data.bytes, params, data.length));
    uint32_t header[3];
    assert(runtimeVideoTransfer(pair[1], header, sizeof header, false));
    assert(ntohl(header[0]) == (hevc ? 0x45485643 : 0x45415643));
    assert(ntohl(header[1]) == 64 && ntohl(header[2]) == 32);
    close(pair[0]);
    close(pair[1]);
}

static void frames(void) {
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    uint8_t annex[] = {0, 0, 0, 1, 0x65, 0x11, 0, 0, 1, 0x06, 0x22};
    uint8_t expected[] = {0, 0, 0, 2, 0x65, 0x11, 0, 0, 0, 2, 0x06, 0x22};
    for (int sign = -1; sign <= 1; sign += 2) {
        uint32_t count = htonl((uint32_t)(sign * (int)sizeof annex));
        assert(runtimeVideoTransfer(pair[1], &count, sizeof count, true));
        assert(runtimeVideoTransfer(pair[1], annex, sizeof annex, true));
        bool sync;
        NSData *data = runtimeVideoReadFrame(pair[0], &sync);
        assert(data.length == sizeof annex && sync == (sign > 0));
        NSData *sample = runtimeVideoLengthPrefixedSample(data.bytes, data.length);
        assert(sample.length == sizeof expected);
        assert(!memcmp(sample.bytes, expected, sizeof expected));
    }
    uint32_t zero = 0;
    assert(runtimeVideoTransfer(pair[1], &zero, sizeof zero, true));
    bool sync;
    assert(!runtimeVideoReadFrame(pair[0], &sync));
    close(pair[1]);
    assert(!runtimeVideoReadFrame(pair[0], &sync));
    close(pair[0]);
}

static void pixels(bool full) {
    CVPixelBufferRef image = NULL;
    OSType format = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange :
                          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    assert(!CVPixelBufferCreate(NULL, 4, 4, format, NULL, &image));
    assert(!CVPixelBufferLockBaseAddress(image, 0));
    for (size_t plane = 0; plane < 2; ++plane) {
        uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(image, plane);
        size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(image, plane);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(image, plane); ++y) {
            memset(base + y * pitch, 0xee, pitch);
            for (size_t x = 0; x < 4; ++x) base[y * pitch + x] = x % 2 ? 255 : 0;
        }
    }
    CVPixelBufferUnlockBaseAddress(image, 0);
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, pair));
    assert(runtimeVideoWritePixels(pair[0], image, 4, 4));
    uint8_t result[24];
    assert(runtimeVideoTransfer(pair[1], result, sizeof result, false));
    for (size_t i = 0; i < sizeof result; ++i) {
        uint8_t expected = full ? (i % 2 ? (i < 16 ? 235 : 240) : 16) : (i % 2 ? 255 : 0);
        assert(result[i] == expected);
    }
    close(pair[0]);
    close(pair[1]);
    CVPixelBufferRelease(image);
}

int main(void) {
    @autoreleasepool {
        configuration(false);
        configuration(true);
        frames();
        pixels(false);
        pixels(true);
    }
    return 0;
}
