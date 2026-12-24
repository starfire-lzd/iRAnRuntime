// SPDX-License-Identifier: GPL-3.0-or-later
#define open test_open
#define close test_close
#define write test_write
#include "../../guest/runtime-audio/plugin.c"
#undef open
#undef close
#undef write
#include <assert.h>
#include <math.h>
static unsigned opens, closes, writes;
int test_open(const char *path, int flags, ...) {
    assert(!strcmp(path, "/dev/idroid-audio")); ++opens; return 99;
}
int test_close(int fd) { assert(fd == 99); ++closes; return 0; }
ssize_t test_write(int fd, const void *data, size_t bytes) {
    assert(fd == 99);
    if (!writes) {
        HL_AudioHeader header;
        assert(bytes == HL_AUDIO_HEADER_MIN_BYTES);
        assert(hl_read_AudioHeader(data, bytes, &header));
        assert(header.magic == HL_AUDIO_MAGIC && header.rate == 48000 && header.channels == 2 && header.bits == 32);
    } else {
        assert(bytes == 512 * 8);
        const float *samples = data;
        assert(samples[0] == .25f && samples[1] == -.25f);
    }
    ++writes; return bytes;
}
int main(void) {
    assert(RuntimeAudioFactory(NULL, kAudioServerPlugInTypeUUID) == driver);
    assert(initialize(driver, NULL) == 0);
    AudioObjectPropertyAddress address = {kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0};
    AudioObjectID object = 0; UInt32 bytes = 0;
    AudioObjectID ids[2];
    assert(size(driver, 1, 0, &address, 0, NULL, &bytes) == 0 && bytes == sizeof ids);
    assert(get(driver, 1, 0, &address, 0, NULL, sizeof ids, &bytes, ids) == 0);
    assert(ids[0] == NullDevice && ids[1] == Device);
    address.mSelector = kAudioDevicePropertyTransportType;
    UInt32 transport;
    assert(get(driver, NullDevice, 0, &address, 0, NULL, sizeof transport, &bytes, &transport) == 0 && transport == 'null');
    assert(get(driver, Device, 0, &address, 0, NULL, sizeof transport, &bytes, &transport) == 0 && transport == kAudioDeviceTransportTypeHDMI);
    CFStringRef uid = NULL;
    address.mSelector = kAudioDevicePropertyDeviceUID;
    assert(get(driver, NullDevice, 0, &address, 0, NULL, sizeof uid, &bytes, &uid) == 0);
    assert(CFEqual(uid, CFSTR("Null_Device")));
    address.mSelector = kAudioPlugInPropertyTranslateUIDToDevice;
    assert(get(driver, 1, 0, &address, sizeof uid, &uid, sizeof object, &bytes, &object) == 0 && object == NullDevice);
    CFRelease(uid);
    address.mSelector = kAudioDevicePropertyDeviceUID;
    assert(get(driver, Device, 0, &address, 0, NULL, sizeof uid, &bytes, &uid) == 0);
    assert(CFEqual(uid, CFSTR("RuntimeAudio")));
    address.mSelector = kAudioPlugInPropertyTranslateUIDToDevice;
    object = 0;
    assert(get(driver, 1, 0, &address, sizeof uid, &uid, sizeof object, &bytes, &object) == 0 && object == Device);
    CFRelease(uid);
    uid = CFSTR("VirtualAudioDevice_Default");
    assert(get(driver, 1, 0, &address, sizeof uid, &uid, sizeof object, &bytes, &object) == 0 && object == kAudioObjectUnknown);
    address.mSelector = kAudioDevicePropertyStreams; address.mScope = kAudioObjectPropertyScopeInput;
    assert(size(driver, Device, 0, &address, 0, NULL, &bytes) == 0 && bytes == 0);
    address.mScope = kAudioObjectPropertyScopeOutput;
    assert(get(driver, Device, 0, &address, 0, NULL, sizeof object, &bytes, &object) == 0 && object == Stream);
    address.mSelector = kAudioStreamPropertyPhysicalFormat;
    AudioStreamBasicDescription stream_format;
    assert(get(driver, Stream, 0, &address, 0, NULL, sizeof stream_format, &bytes, &stream_format) == 0);
    assert(stream_format.mSampleRate == Rate && stream_format.mChannelsPerFrame == 2 && stream_format.mBytesPerFrame == 8);
    assert(get(driver, Stream, 0, &address, 0, NULL, 1, &bytes, &stream_format) == kAudioHardwareBadPropertySizeError);
    assert(start(driver, NullDevice, 3) == 0 && opens == 0);
    assert(io(driver, NullDevice, NullStream, 3, kAudioServerPlugInIOOperationWriteMix, 192, NULL, NULL, NULL) == 0);
    assert(writes == 0);
    assert(start(driver, Device, 1) == 0 && start(driver, Device, 2) == 0 && opens == 1);
    assert(stop(driver, NullDevice, 3) == 0 && closes == 0);
    Boolean supported, in_place;
    assert(will(driver, Device, 1, kAudioServerPlugInIOOperationWriteMix, &supported, &in_place) == 0 && supported && in_place);
    Float64 first_sample, second_sample; UInt64 first_time, second_time, seed;
    assert(timestamp(driver, Device, 1, &first_sample, &first_time, &seed) == 0);
    usleep(30000);
    assert(timestamp(driver, Device, 1, &second_sample, &second_time, &seed) == 0);
    assert(second_sample > first_sample && second_time > first_time);
    assert(fabs((second_time - first_time) - (second_sample - first_sample) * ticks_per_frame) <= 2);
    float samples[1024] = {.25f, -.25f};
    assert(io(driver, Device, Stream, 1, kAudioServerPlugInIOOperationWriteMix, 512, NULL, samples, NULL) == 0 && writes == 2);
    assert(stop(driver, Device, 1) == 0 && closes == 0);
    assert(stop(driver, Device, 2) == 0 && closes == 1);
    assert(io(driver, Device, Stream, 1, kAudioServerPlugInIOOperationWriteMix, 512, NULL, samples, NULL) == kAudioHardwareNotRunningError);
    puts("RuntimeAudio HAL properties, clock and PCM IO passed");
    return 0;
}
