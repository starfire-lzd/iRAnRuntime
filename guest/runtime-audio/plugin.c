// SPDX-License-Identifier: GPL-3.0-or-later
#include <CoreAudio/AudioServerPlugIn.h>
#include "../../app/src/main/cpp/kernel/hostlink/protocol.h"
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>

// The native HAL owns mixing. This device consumes its interleaved Float32 stereo output.
enum { Device = 2, NullDevice = 3, Stream = 4, NullStream = 5, Microphone = 6, InputStream = 7, InputSource = 8, Rate = 48000, Period = 512 };
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *interface_pointer = &interface;
static AudioServerPlugInDriverRef driver = &interface_pointer;
static _Atomic unsigned references = 1;
static AudioServerPlugInHostRef host;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
// VirtualAudio accepts Null_Device before it enables ordinary hardware discovery.
static const AudioObjectID devices[] = {NullDevice, Device, Microphone};
static bool is_device(AudioObjectID id) { return id == Device || id == NullDevice || id == Microphone; }
static bool is_stream(AudioObjectID id) { return id == Stream || id == NullStream || id == InputStream; }
typedef struct {
    unsigned users;
    uint64_t anchor;
    uint64_t seed;
    _Atomic bool active;
} AudioState;
static AudioState output = {.active = true}, silent = {.active = true}, input = {.active = true};
static int pcm_fd = -1, demand_fd = -1;
static AudioState *state_for(AudioObjectID id) {
    if (id == Microphone || id == InputStream || id == InputSource) return &input;
    return id == NullDevice || id == NullStream ? &silent : &output;
}
static _Atomic int output_fd = -1;

static double ticks_per_frame;
static _Atomic bool first_frame;
static AudioStreamBasicDescription format(AudioObjectID object) {
    UInt32 channels = object == InputStream ? 4 : 2;
    return (AudioStreamBasicDescription){48000, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
        4 * channels, 1, 4 * channels, channels, 32, 0};
}
static bool valid(AudioObjectID object) { return object >= kAudioObjectPlugInObject && object <= InputSource; }
static HRESULT query(void *self, REFIID uuid, LPVOID *result) {
    if (!result) return E_POINTER;
    *result = NULL;
    CFUUIDRef id = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool matches = CFEqual(id, IUnknownUUID) || CFEqual(id, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(id);
    if (!matches) return E_NOINTERFACE;
    atomic_fetch_add(&references, 1); *result = driver; return S_OK;
}
static ULONG retain(void *self) { return atomic_fetch_add(&references, 1) + 1; }
static ULONG release(void *self) {
    unsigned value = atomic_load(&references);
    while (value > 1 && !atomic_compare_exchange_weak(&references, &value, value - 1)) { }
    return value > 1 ? value - 1 : 1;
}
static OSStatus initialize(AudioServerPlugInDriverRef self, AudioServerPlugInHostRef value) {
    host = value;
    mach_timebase_info_data_t timebase; mach_timebase_info(&timebase);
    ticks_per_frame = (1e9 / Rate) * timebase.denom / timebase.numer;
    input.anchor = silent.anchor = output.anchor = mach_absolute_time();
    fprintf(stderr, "RuntimeAudio: initialize 48000 Hz stereo Float32\n");
    return 0;
}
static OSStatus create(AudioServerPlugInDriverRef self, CFDictionaryRef description,
    const AudioServerPlugInClientInfo *client, AudioObjectID *object) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus destroy(AudioServerPlugInDriverRef self, AudioObjectID object) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus client(AudioServerPlugInDriverRef self, AudioObjectID object,
    const AudioServerPlugInClientInfo *info) { return is_device(object) ? 0 : kAudioHardwareBadObjectError; }
static OSStatus configuration(AudioServerPlugInDriverRef self, AudioObjectID object,
    UInt64 action, void *info) { return is_device(object) ? 0 : kAudioHardwareBadObjectError; }

static UInt32 property_size(AudioObjectID object, const AudioObjectPropertyAddress *a) {
    if (!valid(object)) return 0;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner: return sizeof(UInt32);
        case kAudioObjectPropertyName: case kAudioObjectPropertyManufacturer: return sizeof(CFStringRef);
        case kAudioObjectPropertyOwnedObjects: return object == kAudioObjectPlugInObject ? sizeof(devices) : object == Microphone ? 2 * sizeof(AudioObjectID) : is_device(object) ? sizeof(AudioObjectID) : 0;
    }
    if (object == InputSource) {
        switch (a->mSelector) {
            case kAudioControlPropertyScope: case kAudioControlPropertyElement:
            case kAudioSelectorControlPropertyCurrentItem: case kAudioSelectorControlPropertyAvailableItems:
            case kAudioSelectorControlPropertyItemKind: return sizeof(UInt32);
            case kAudioSelectorControlPropertyItemName: return sizeof(CFStringRef);
        }
    } else if (object == kAudioObjectPlugInObject) {
        switch (a->mSelector) {
            case kAudioPlugInPropertyBundleID: return sizeof(CFStringRef);
            case kAudioPlugInPropertyDeviceList: return sizeof(devices);
            case kAudioPlugInPropertyTranslateUIDToDevice: return sizeof(AudioObjectID);
            case kAudioPlugInPropertyResourceBundle: return sizeof(CFStringRef);
        }
    } else if (is_device(object)) {
        switch (a->mSelector) {
            case kAudioDevicePropertyDeviceUID: case kAudioDevicePropertyModelUID: return sizeof(CFStringRef);
            case kAudioDevicePropertyNominalSampleRate: return sizeof(Float64);
            case kAudioDevicePropertyAvailableNominalSampleRates: return sizeof(AudioValueRange);
            case kAudioDevicePropertyStreams:
                if (a->mScope == kAudioObjectPropertyScopeGlobal) return sizeof(AudioObjectID);
                return (a->mScope == kAudioObjectPropertyScopeInput) == (object == Microphone) ? sizeof(AudioObjectID) : 0;
            case kAudioObjectPropertyControlList: return object == Microphone ? sizeof(AudioObjectID) : 0;
            case kAudioDevicePropertyPreferredChannelsForStereo: return sizeof(UInt32) * 2;
            case kAudioDevicePropertyPreferredChannelLayout: return offsetof(AudioChannelLayout, mChannelDescriptions);
            case kAudioDevicePropertyTransportType: case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyDeviceIsAlive: case kAudioDevicePropertyDeviceIsRunning:
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency: case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyZeroTimeStampPeriod: case kAudioDevicePropertyIsHidden: return sizeof(UInt32);
        }
    } else {
        switch (a->mSelector) {
            case kAudioStreamPropertyIsActive: case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType: case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency: return sizeof(UInt32);
            case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: return sizeof(AudioStreamBasicDescription);
            case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats:
                return sizeof(AudioStreamRangedDescription);
        }
    }
    return 0;
}
static Boolean has(AudioServerPlugInDriverRef self, AudioObjectID object, pid_t pid,
    const AudioObjectPropertyAddress *a) {
    if (!a || !valid(object)) return false;
    return property_size(object, a) != 0 || a->mSelector == kAudioObjectPropertyOwnedObjects ||
        (is_device(object) && (a->mSelector == kAudioObjectPropertyControlList || a->mSelector == kAudioDevicePropertyStreams));
}
static OSStatus settable(AudioServerPlugInDriverRef self, AudioObjectID object, pid_t pid,
    const AudioObjectPropertyAddress *a, Boolean *value) {
    if (!has(self, object, pid, a)) return kAudioHardwareUnknownPropertyError;
    *value = (is_stream(object) && (a->mSelector == kAudioStreamPropertyIsActive ||
        a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat)) ||
        (is_device(object) && a->mSelector == kAudioDevicePropertyNominalSampleRate);
    return 0;
}
static OSStatus size(AudioServerPlugInDriverRef self, AudioObjectID object, pid_t pid,
    const AudioObjectPropertyAddress *a, UInt32 qualifier_size, const void *qualifier, UInt32 *result) {
    if (!has(self, object, pid, a)) return kAudioHardwareUnknownPropertyError;
    *result = property_size(object, a); return 0;
}
static OSStatus get(AudioServerPlugInDriverRef self, AudioObjectID object, pid_t pid,
    const AudioObjectPropertyAddress *a, UInt32 qualifier_size, const void *qualifier,
    UInt32 capacity, UInt32 *written, void *data) {
    if (!has(self, object, pid, a)) return kAudioHardwareUnknownPropertyError;
    UInt32 bytes = property_size(object, a);
    if (capacity < bytes) return kAudioHardwareBadPropertySizeError;
    *written = bytes;
    if (!bytes) return 0;
    UInt32 number = 0;
    CFStringRef text = NULL;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass: number = object == InputSource ? kAudioSelectorControlClassID : kAudioObjectClassID; break;
        case kAudioObjectPropertyClass: number = object == InputSource ? kAudioDataSourceControlClassID : is_device(object) ? kAudioDeviceClassID : is_stream(object) ? kAudioStreamClassID : kAudioPlugInClassID; break;
        case kAudioObjectPropertyOwner: number = object == InputSource ? Microphone : is_device(object) ? kAudioObjectPlugInObject : is_stream(object) ? (object == InputStream ? Microphone : object == Stream ? Device : NullDevice) : kAudioObjectUnknown; break;
        case kAudioControlPropertyScope: number = kAudioObjectPropertyScopeInput; break;
        case kAudioControlPropertyElement: number = kAudioObjectPropertyElementMain; break;
        case kAudioSelectorControlPropertyCurrentItem:
        case kAudioSelectorControlPropertyAvailableItems: number = 'imic'; break;
        case kAudioSelectorControlPropertyItemKind: number = 0; break;
        case kAudioSelectorControlPropertyItemName: text = CFSTR("Built-In Microphone"); break;
        case kAudioObjectPropertyControlList: number = InputSource; break;
        case kAudioObjectPropertyOwnedObjects:
            if (object == Microphone) {
                const AudioObjectID owned[] = {InputStream, InputSource};
                memcpy(data, owned, sizeof owned);
                return 0;
            }
            if (is_device(object)) { number = object == Device ? Stream : NullStream; break; }
            // fall through
        case kAudioPlugInPropertyDeviceList: memcpy(data, devices, sizeof devices); return 0;
        case kAudioObjectPropertyName: text = state_for(object) == &input ? CFSTR("Runtime Microphone") : state_for(object) == &silent ? CFSTR("Runtime Null") : is_stream(object) ? CFSTR("Runtime Stereo Output") : CFSTR("Runtime Audio"); break;
        case kAudioObjectPropertyManufacturer: text = CFSTR("AndroidRuntime"); break;
        case kAudioPlugInPropertyBundleID: text = CFSTR("dev.iosruntime.audio"); break;
        case kAudioPlugInPropertyResourceBundle: text = CFSTR(""); break;
        case kAudioPlugInPropertyTranslateUIDToDevice:
            if (qualifier_size != sizeof(CFStringRef) || !qualifier) return kAudioHardwareBadPropertySizeError;
            number = CFEqual(*(CFStringRef const *)qualifier, CFSTR("DigitalMic")) ? Microphone :
                CFEqual(*(CFStringRef const *)qualifier, CFSTR("RuntimeAudio")) ? Device :
                CFEqual(*(CFStringRef const *)qualifier, CFSTR("Null_Device")) ? NullDevice : kAudioObjectUnknown; break;
        case kAudioDevicePropertyDeviceUID: text = object == Microphone ? CFSTR("DigitalMic") : object == NullDevice ? CFSTR("Null_Device") : CFSTR("RuntimeAudio"); break;
        case kAudioDevicePropertyModelUID: text = object == Microphone ? CFSTR("dev.iosruntime.audio.input") : object == NullDevice ? CFSTR("dev.iosruntime.audio.null") : CFSTR("dev.iosruntime.audio.model"); break;
        case kAudioDevicePropertyTransportType: number = object == Microphone ? kAudioDeviceTransportTypeBuiltIn : object == NullDevice ? 'null' : kAudioDeviceTransportTypeHDMI; break;
        case kAudioDevicePropertyDeviceIsAlive: number = 1; break;
        case kAudioStreamPropertyIsActive: number = atomic_load(&state_for(object)->active); break;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            number = object == Microphone ? a->mScope == kAudioObjectPropertyScopeInput :
                object == Device && a->mScope != kAudioObjectPropertyScopeInput; break;
        case kAudioDevicePropertyDeviceIsRunning: pthread_mutex_lock(&lock); number = state_for(object)->users > 0; pthread_mutex_unlock(&lock); break;
        case kAudioDevicePropertyStreams: number = object == Microphone ? InputStream : object == NullDevice ? NullStream : Stream; break;
        case kAudioDevicePropertyZeroTimeStampPeriod: number = Period; break;
        case kAudioDevicePropertyNominalSampleRate: { Float64 rate = Rate; memcpy(data, &rate, bytes); return 0; }
        case kAudioDevicePropertyAvailableNominalSampleRates: { AudioValueRange range = {Rate, Rate}; memcpy(data, &range, bytes); return 0; }
        case kAudioDevicePropertyPreferredChannelsForStereo: { UInt32 channels[] = {1,2}; memcpy(data, channels, bytes); return 0; }
        case kAudioDevicePropertyPreferredChannelLayout: {
            AudioChannelLayout layout = {.mChannelLayoutTag = object == Microphone ? (kAudioChannelLayoutTag_DiscreteInOrder | 4) : kAudioChannelLayoutTag_Stereo}; memcpy(data, &layout, bytes); return 0;
        }
        case kAudioStreamPropertyDirection: number = object == InputStream; break;
        case kAudioStreamPropertyTerminalType: number = object == InputStream ? kAudioStreamTerminalTypeMicrophone : object == NullStream ? kAudioStreamTerminalTypeUnknown : kAudioStreamTerminalTypeDigitalAudioInterface; break;
        case kAudioStreamPropertyStartingChannel: number = 1; break;
        case kAudioStreamPropertyVirtualFormat: case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription value = format(object); memcpy(data, &value, bytes); return 0;
        }
        case kAudioStreamPropertyAvailableVirtualFormats: case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription value = {format(object), {Rate,Rate}}; memcpy(data, &value, bytes); return 0;
        }
        default: break;
    }
    if (text) { CFRetain(text); memcpy(data, &text, bytes); }
    else memcpy(data, &number, bytes);
    return 0;
}
static OSStatus set(AudioServerPlugInDriverRef self, AudioObjectID object, pid_t pid,
    const AudioObjectPropertyAddress *a, UInt32 qualifier_size, const void *qualifier,
    UInt32 bytes, const void *data) {
    Boolean writable = false;
    OSStatus status = settable(self, object, pid, a, &writable);
    if (status) return status;
    if (!writable) return kAudioHardwareUnsupportedOperationError;
    if (is_device(object)) {
        if (bytes != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return *(const Float64 *)data == Rate ? 0 : kAudioDeviceUnsupportedFormatError;
    }
    if (a->mSelector == kAudioStreamPropertyIsActive) {
        if (bytes != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
        atomic_store(&state_for(object)->active, *(const UInt32 *)data != 0);
        return 0;
    }
    if (bytes != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
    AudioStreamBasicDescription expected = format(object);
    return memcmp(&expected, data, sizeof expected) ? kAudioDeviceUnsupportedFormatError : 0;
}
static OSStatus start(AudioServerPlugInDriverRef self, AudioObjectID object, UInt32 client_id) {
    if (!is_device(object)) return kAudioHardwareBadObjectError;
    AudioState *state = state_for(object);
    pthread_mutex_lock(&lock);
    if (!state->users && object == Microphone) {
        pcm_fd = open("/dev/idroid-mic-pcm", O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        demand_fd = open("/dev/idroid-mic-demand", O_RDWR | O_NONBLOCK | O_CLOEXEC);
        if (pcm_fd < 0 || demand_fd < 0) {
            if (pcm_fd >= 0) close(pcm_fd);
            if (demand_fd >= 0) close(demand_fd);
            pcm_fd = demand_fd = -1;
            pthread_mutex_unlock(&lock);
            return kAudioHardwareUnspecifiedError;
        }
        fprintf(stderr, "RuntimeAudio: input start client=%u\n", client_id);
    }
    if (!state->users && object == Device) {
        int fd = open("/dev/idroid-audio", O_WRONLY | O_CLOEXEC);
        if (fd < 0) { fprintf(stderr, "RuntimeAudio: open failed errno=%d\n", errno); pthread_mutex_unlock(&lock); return kAudioHardwareUnspecifiedError; }
        HL_AudioHeader format_header = {HL_AUDIO_MAGIC, Rate, 2, 32};
        uint8_t header[HL_AUDIO_HEADER_MIN_BYTES];
        if (!hl_write_AudioHeader(header, sizeof header, &format_header) ||
            write(fd, header, sizeof header) != sizeof header) { close(fd); pthread_mutex_unlock(&lock); return kAudioHardwareUnspecifiedError; }
        atomic_store(&output_fd, fd); atomic_store(&first_frame, false);

        fprintf(stderr, "RuntimeAudio: StartIO client=%u\n", client_id);
    }
    if (!state->users) {
        state->anchor = mach_absolute_time();
        ++state->seed;
    }
    ++state->users; pthread_mutex_unlock(&lock); return 0;
}
static OSStatus stop(AudioServerPlugInDriverRef self, AudioObjectID object, UInt32 client_id) {
    if (!is_device(object)) return kAudioHardwareBadObjectError;
    AudioState *state = state_for(object);
    pthread_mutex_lock(&lock);
    if (state->users == 1 && object == Microphone) {
        (void)write(demand_fd, "0", 1);
        close(pcm_fd); close(demand_fd);
        pcm_fd = demand_fd = -1;
        fprintf(stderr, "RuntimeAudio: input stop client=%u\n", client_id);
    }
    if (state->users && !--state->users && object == Device) { int fd = atomic_exchange(&output_fd, -1); if (fd >= 0) close(fd); }
    pthread_mutex_unlock(&lock); return 0;
}
static OSStatus timestamp(AudioServerPlugInDriverRef self, AudioObjectID object, UInt32 client_id,
    Float64 *sample, UInt64 *time, UInt64 *seed) {
    if (!is_device(object)) return kAudioHardwareBadObjectError;
    AudioState *state = state_for(object);
    pthread_mutex_lock(&lock);
    uint64_t periods = (uint64_t)((mach_absolute_time() - state->anchor) / (ticks_per_frame * Period));
    *sample = (Float64)(periods * Period); *time = state->anchor + (uint64_t)(*sample * ticks_per_frame); *seed = state->seed;
    pthread_mutex_unlock(&lock); return 0;
}
static OSStatus will(AudioServerPlugInDriverRef self, AudioObjectID object, UInt32 client_id,
    UInt32 operation, Boolean *do_it, Boolean *in_place) {
    if (!is_device(object)) return kAudioHardwareBadObjectError;
    *do_it = operation == (object == Microphone ? kAudioServerPlugInIOOperationReadInput :
        kAudioServerPlugInIOOperationWriteMix); *in_place = true; return 0;
}
static OSStatus phase(AudioServerPlugInDriverRef self, AudioObjectID object, UInt32 client_id,
    UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *info) {
    return is_device(object) ? 0 : kAudioHardwareBadObjectError;
}
static OSStatus io(AudioServerPlugInDriverRef self, AudioObjectID object, AudioObjectID stream,
    UInt32 client_id, UInt32 operation, UInt32 frames, const AudioServerPlugInIOCycleInfo *info,
    void *main_buffer, void *secondary_buffer) {
    if (object == Microphone && stream == InputStream) {
        if (operation != kAudioServerPlugInIOOperationReadInput || !main_buffer) return kAudioHardwareUnsupportedOperationError;
        float *samples = main_buffer;
        memset(samples, 0, frames * 4 * sizeof(float));
        if (!atomic_load(&input.active) || pcm_fd < 0) return 0;
        // Demand follows actual HAL reads. Neither pipe can block the audio thread.
        (void)write(demand_fd, "1", 1);
        int16_t mono[Period];
        for (UInt32 offset = 0; offset < frames;) {
            UInt32 n = frames - offset < Period ? frames - offset : Period;
            ssize_t count = read(pcm_fd, mono, n * sizeof(*mono));
            if (count <= 0) break;
            for (ssize_t i = 0; i < count / 2; i++, offset++)
                // The native input graph selects one of four microphone positions.
                for (unsigned channel = 0; channel < 4; ++channel)
                    samples[4 * offset + channel] = mono[i] / 32768.0f;
        }
        return 0;
    }
    if (object == NullDevice && stream == NullStream) return 0;
    if (object != Device || stream != Stream) return kAudioHardwareBadObjectError;
    if (operation != kAudioServerPlugInIOOperationWriteMix || !atomic_load(&state_for(object)->active)) return 0;
    int fd = atomic_load(&output_fd);
    if (fd < 0 || !main_buffer) return kAudioHardwareNotRunningError;
    // The kernel endpoint is nonblocking SOCK_SEQPACKET. Drop a full cycle on backpressure.
    ssize_t bytes = write(fd, main_buffer, (size_t)frames * 8);
    if (bytes < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    if (bytes != (ssize_t)frames * 8) return kAudioHardwareUnspecifiedError;
    if (!atomic_exchange(&first_frame, true)) fprintf(stderr, "RuntimeAudio: first IO frames=%u\n", frames);
    return 0;
}
static AudioServerPlugInDriverInterface interface = {
    NULL, query, retain, release, initialize, create, destroy, client, client,
    configuration, configuration, has, settable, size, get, set,
    start, stop, timestamp, will, phase, io, phase
};
__attribute__((visibility("default"))) void *RuntimeAudioFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    fprintf(stderr, "RuntimeAudio: factory\n");
    return CFEqual(type, kAudioServerPlugInTypeUUID) ? driver : NULL;
}
