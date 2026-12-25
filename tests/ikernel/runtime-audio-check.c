// SPDX-License-Identifier: GPL-3.0-or-later
#define open test_open
#define close test_close
#define write test_write
#define read test_read
#include "../../guest/runtime-audio/plugin.c"
#undef open
#undef close
#undef write
#undef read
#include <assert.h>
#include <math.h>
static unsigned opens, closes, writes, headers, requests, stops, input_closes;
static Boolean needs_header;
ssize_t test_read(int fd, void *data, size_t bytes) {
    assert(fd == 101 && bytes >= 4);
    if (requests > 1) { errno = EAGAIN; return -1; }
    int16_t *values = data;
    values[0] = -32768; values[1] = 8192;
    return 4;
}
int test_open(const char *path, int flags, ...) {
    if (!strcmp(path, "/dev/idroid-mic-pcm")) {
        assert(flags == (O_RDONLY | O_NONBLOCK | O_CLOEXEC)); return 101;
    }
    if (!strcmp(path, "/dev/idroid-mic-demand")) {
        assert(flags == (O_RDWR | O_NONBLOCK | O_CLOEXEC)); return 102;
    }
    assert(!strcmp(path, "/dev/idroid-audio"));
    assert(opens == closes);
    needs_header = true;
    ++opens; return 99;
}
int test_close(int fd) {
    if (fd == 101 || fd == 102) ++input_closes;
    else { assert(fd == 99); ++closes; }
    return 0;
}
ssize_t test_write(int fd, const void *data, size_t bytes) {
    if (fd == 102) {
        assert(bytes == 1);
        if (*(char *)data == '1') ++requests;
        else { assert(*(char *)data == '0'); ++stops; }
        return 1;
    }
    assert(fd == 99);
    if (needs_header) {
        HL_AudioHeader header;
        assert(bytes == HL_AUDIO_HEADER_MIN_BYTES);
        assert(hl_read_AudioHeader(data, bytes, &header));
        assert(header.magic == HL_AUDIO_MAGIC && header.rate == 48000 && header.channels == 2 && header.bits == 32);
        needs_header = false;
        ++headers;
    } else {
        assert(bytes == 512 * 8);
        const float *samples = data;
        assert(samples[0] == .25f && samples[1] == -.25f);
    }
    ++writes; return bytes;
}
static void check_running(AudioObjectID device, UInt32 expected) {
    AudioObjectPropertyAddress address = {kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 running = 99, bytes = 0;
    assert(get(driver, device, 0, &address, 0, NULL, sizeof running, &bytes, &running) == 0);
    assert(bytes == sizeof running && running == expected);
}
int main(void) {
    assert(RuntimeAudioFactory(NULL, kAudioServerPlugInTypeUUID) == driver);
    assert(initialize(driver, NULL) == 0);
    AudioObjectPropertyAddress address = {kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0};
    AudioObjectID object = 0; UInt32 bytes = 0;
    AudioObjectID ids[3];
    assert(size(driver, 1, 0, &address, 0, NULL, &bytes) == 0 && bytes == sizeof ids);
    assert(get(driver, 1, 0, &address, 0, NULL, sizeof ids, &bytes, ids) == 0);
    assert(ids[0] == NullDevice && ids[1] == Device && ids[2] == Microphone);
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
    uid = CFSTR("Speaker");
    object = Device;
    assert(get(driver, 1, 0, &address, sizeof uid, &uid, sizeof object, &bytes, &object) == 0 && object == kAudioObjectUnknown);
    address = (AudioObjectPropertyAddress){'hdsp', 'outp', 0};
    UInt32 dsp = 1;
    Boolean writable = true;
    assert(!has(driver, Device, 0, &address));
    assert(size(driver, Device, 0, &address, 0, NULL, &bytes) == kAudioHardwareUnknownPropertyError);
    assert(get(driver, Device, 0, &address, 0, NULL, sizeof dsp, &bytes, &dsp) == kAudioHardwareUnknownPropertyError);
    assert(settable(driver, Device, 0, &address, &writable) == kAudioHardwareUnknownPropertyError);
    assert(set(driver, Device, 0, &address, 0, NULL, sizeof dsp, &dsp) == kAudioHardwareUnknownPropertyError);
    address.mSelector = kAudioDevicePropertyStreams; address.mScope = kAudioObjectPropertyScopeInput;
    assert(size(driver, Device, 0, &address, 0, NULL, &bytes) == 0 && bytes == 0);
    address.mScope = kAudioObjectPropertyScopeOutput;
    assert(get(driver, Device, 0, &address, 0, NULL, sizeof object, &bytes, &object) == 0 && object == Stream);
    address.mSelector = kAudioStreamPropertyTerminalType;
    UInt32 terminal = 0;
    assert(get(driver, Stream, 0, &address, 0, NULL, sizeof terminal, &bytes, &terminal) == 0);
    assert(terminal == kAudioStreamTerminalTypeDigitalAudioInterface);
    address.mSelector = kAudioStreamPropertyPhysicalFormat;
    AudioStreamBasicDescription stream_format;
    assert(get(driver, Stream, 0, &address, 0, NULL, sizeof stream_format, &bytes, &stream_format) == 0);
    assert(stream_format.mSampleRate == Rate && stream_format.mChannelsPerFrame == 2 && stream_format.mBytesPerFrame == 8);
    assert(get(driver, Stream, 0, &address, 0, NULL, 1, &bytes, &stream_format) == kAudioHardwareBadPropertySizeError);
    check_running(Device, 0);
    check_running(NullDevice, 0);
    assert(start(driver, NullDevice, 3) == 0 && opens == 0);
    check_running(NullDevice, 1);
    check_running(Device, 0);
    assert(io(driver, NullDevice, NullStream, 3, kAudioServerPlugInIOOperationWriteMix, 192, NULL, NULL, NULL) == 0);
    assert(writes == 0);
    assert(start(driver, Device, 1) == 0 && start(driver, Device, 2) == 0 && opens == 1);
    assert(headers == 1);
    check_running(Device, 1);
    assert(stop(driver, NullDevice, 3) == 0 && closes == 0);
    check_running(NullDevice, 0);
    check_running(Device, 1);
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
    check_running(Device, 1);
    assert(stop(driver, Device, 2) == 0 && closes == 1);
    check_running(Device, 0);
    assert(io(driver, Device, Stream, 1, kAudioServerPlugInIOOperationWriteMix, 512, NULL, samples, NULL) == kAudioHardwareNotRunningError);
    assert(start(driver, Device, 4) == 0 && opens == 2 && headers == 2 && writes == 3);
    check_running(Device, 1);
    assert(io(driver, Device, Stream, 4, kAudioServerPlugInIOOperationWriteMix, 512, NULL, samples, NULL) == 0 && writes == 4);
    assert(stop(driver, Device, 4) == 0 && closes == 2);
    check_running(Device, 0);
    assert(!requests && !stops);
    address.mSelector = kAudioDevicePropertyStreams;
    assert(!size(driver, Microphone, 0, &address, 0, NULL, &bytes) && !bytes);
    address.mScope = kAudioObjectPropertyScopeInput;
    assert(!get(driver, Microphone, 0, &address, 0, NULL, sizeof object, &bytes, &object) && object == InputStream);
    address.mSelector = kAudioObjectPropertyControlList;
    assert(!get(driver, Microphone, 0, &address, 0, NULL, sizeof object, &bytes, &object) && object == InputSource);
    address.mSelector = kAudioControlPropertyScope;
    assert(!get(driver, InputSource, 0, &address, 0, NULL, sizeof object, &bytes, &object) &&
        object == kAudioObjectPropertyScopeInput);
    address.mSelector = kAudioSelectorControlPropertyCurrentItem;
    assert(!get(driver, InputSource, 0, &address, 0, NULL, sizeof object, &bytes, &object) && object == 'imic');
    address.mSelector = kAudioDevicePropertyDeviceUID;
    assert(!get(driver, Microphone, 0, &address, 0, NULL, sizeof uid, &bytes, &uid));
    assert(CFEqual(uid, CFSTR("DigitalMic")));
    CFRelease(uid);
    assert(!will(driver, Microphone, 1, kAudioServerPlugInIOOperationReadInput, &supported, &in_place) && supported);
    assert(!start(driver, Microphone, 1) && !start(driver, Microphone, 2) && !requests);
    assert(!io(driver, Microphone, InputStream, 1, kAudioServerPlugInIOOperationReadInput, 2, NULL, samples, NULL));
    assert(samples[0] == -1 && samples[1] == -1 && samples[3] == -1 && samples[4] == .25f && samples[7] == .25f);
    assert(!io(driver, Microphone, InputStream, 2, kAudioServerPlugInIOOperationReadInput, 2, NULL, samples, NULL));
    assert(!samples[0] && !samples[3] && requests == 2);
    assert(!stop(driver, Microphone, 1) && !stops);
    assert(!stop(driver, Microphone, 2) && stops == 1 && input_closes == 2);
    puts("RuntimeAudio HAL properties, clock and PCM IO passed");
    return 0;
}
