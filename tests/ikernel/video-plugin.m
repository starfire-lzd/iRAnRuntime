// SPDX-License-Identifier: GPL-3.0-or-later
#import "../../guest/runtime-video/encoder.m"
#include <assert.h>

static int registrations;
static Factory factories[3];
static int slot(OSType type) {
    return type == 'ftvc' ? 0 : type == 'avc1' ? 1 : 2;
}

OSStatus VTRegisterVideoEncoderWithInfo(CMVideoCodecType type, CFDictionaryRef info, Factory factory) {
    assert(type == 'ftvc' || type == 'avc1' || type == 'hvc1');
    assert(CFDictionaryGetValue(info, CFSTR("VTIsHardwareAccelerated")) == kCFBooleanTrue);
    assert(factory == makeEncoder);
    factories[slot(type)] = factory;
    ++registrations;
    return noErr;
}

// Parameter sets from 64x64 black frames encoded with x264 and x265.
static const uint8_t avc[] = {
    0,0,0,22, 0,0,0,4,
    0x67,0x42,0xc0,0x0a,0xda,0x10,0x9b,0x01,0x10,0,0,3,0,0x10,0,0,3,3,0xc8,0xf1,0x22,0x6a,
    0x68,0xce,0x0f,0xc8
};
static const uint8_t hevc[] = {
    0,0,0,1, 0x40,1,0x0c,1,0xff,0xff,1,0x60,0,0,3,0,0x90,0,0,3,0,0,3,0,0x1e,0xba,2,0x40,
    0,0,1, 0x42,1,1,1,0x60,0,0,3,0,0x90,0,0,3,0,0,3,0,0x1e,0xa0,0x20,0x81,5,0x96,0xe9,
    0x29,0x30,0xbc,5,0xa0,0x20,0,0,3,0,0x20,0,0,3,3,0xc1,
    0,0,0,1, 0x44,1,0xc0,0x71,0x81,0x12
};

static void checkStream(OSType type, bool missingPPS) {
    int fd[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fd) == 0);
    Encoder e = {.fd = fd[0], .codec = type};
    if (type == 'hvc1') {
        size_t size = sizeof hevc - (missingPPS ? 10 : 0);
        uint32_t length = htonl(size);
        assert(write(fd[1], &length, 4) == 4);
        assert(write(fd[1], hevc, size) == size);
    } else {
        assert(write(fd[1], avc, sizeof avc) == sizeof avc);
    }
    shutdown(fd[1], SHUT_WR);
    OSStatus status = configureStream(&e, (CMVideoDimensions){64, 64});
    uint32_t header[3];
    assert(read(fd[1], header, sizeof header) == sizeof header);
    assert(ntohl(header[0]) == (type == 'hvc1' ? 'EHVC' : 'EAVC'));
    assert(ntohl(header[1]) == 64 && ntohl(header[2]) == 64);
    if (missingPPS) {
        assert(status == kVTVideoEncoderMalfunctionErr && !e.format);
    } else {
        assert(status == noErr);
        assert(CMFormatDescriptionGetMediaSubType(e.format) == (type == 'hvc1' ? 'hvc1' : 'avc1'));
        CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(e.format);
        assert(size.width == 64 && size.height == 64);
        CFRelease(e.format);
    }
    close(fd[0]);
    close(fd[1]);
}

int main(void) {
    @autoreleasepool {
        assert(registrations == 0);
        H264H7EncoderRegister();
        H264H7EncoderRegister();
        assert(registrations == 3 && factories[0] && factories[1] && factories[2]);
        checkStream('ftvc', false);
        checkStream('avc1', false);
        checkStream('hvc1', false);
        checkStream('hvc1', true);
        const uint8_t frame[] = {0,0,0,1,0x4e,1,0x80,0,0,1,0x28,1,0xad,0xe0};
        const uint8_t expectedFrame[] = {0,0,0,3,0x4e,1,0x80,0,0,0,4,0x28,1,0xad,0xe0};
        NSData *sample = runtimeVideoLengthPrefixedSample(frame, sizeof frame);
        assert(sample.length == sizeof expectedFrame && !memcmp(sample.bytes, expectedFrame, sample.length));
        int pipes[2];
        assert(pipe(pipes) == 0);
        Encoder e = {.fd = pipes[1], .size = {2, 2}};
        for (int full = 0; full <= 1; ++full) {
            CVPixelBufferRef pixel;
            assert(CVPixelBufferCreate(NULL, 2, 2, full ? '420f' : '420v', NULL, &pixel) == 0);
            assert(CVPixelBufferLockBaseAddress(pixel, 0) == 0);
            uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
            memcpy(y, (uint8_t[]){0, 255}, 2);
            memcpy(y + CVPixelBufferGetBytesPerRowOfPlane(pixel, 0), (uint8_t[]){128, 128}, 2);
            memcpy(CVPixelBufferGetBaseAddressOfPlane(pixel, 1), (uint8_t[]){128, 255}, 2);
            CVPixelBufferUnlockBaseAddress(pixel, 0);
            assert(runtimeVideoWritePixels(e.fd, pixel, e.size.width, e.size.height));
            uint8_t bytes[6];
            assert(read(pipes[0], bytes, 6) == 6);
            const uint8_t expected[][6] = {{0, 255, 128, 128, 128, 255}, {16, 235, 126, 126, 128, 240}};
            assert(!memcmp(bytes, expected[full], 6));
            CVPixelBufferRelease(pixel);
        }
        close(pipes[0]);
        close(pipes[1]);
    }
}
