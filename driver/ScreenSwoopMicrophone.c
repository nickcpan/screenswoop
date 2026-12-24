// Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <sched.h>
#include <stdatomic.h>
#include <string.h>

enum {
    DeviceID = 2,
    StreamID = 3,
    MicrophoneData = 'ssmc',
    SampleRate = 48000,
    WriterIDBytes = 16,
    PacketFrames = 512,
    PacketCount = 16, // Accommodate a batched input tap without pre-filling or delaying playback.
    HistoryFrames = 4096,
    TimestampPeriod = 16384
};

static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *interfacePointer = &interface;
static _Atomic ULONG references;
static _Atomic UInt32 runningClients;
static AudioServerPlugInHostRef host;
static _Atomic UInt64 clockOrigin;
static Float64 ticksPerFrame;
static UInt64 staleTicks;

static const AudioStreamBasicDescription streamFormat = {
    .mSampleRate = SampleRate,
    .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = sizeof(Float32),
    .mFramesPerPacket = 1,
    .mBytesPerFrame = sizeof(Float32),
    .mChannelsPerFrame = 1,
    .mBitsPerChannel = 32
};

typedef struct {
    UInt64 arrival;
    Float32 samples[PacketFrames];
} Packet;

// The control thread serializes resets and writes with reads. The IO thread
// tries once and delivers silence if a control call holds the gate.
static atomic_flag audioGate = ATOMIC_FLAG_INIT;
// HAL can proxy property operations with PID 0. A per-grant ID also
// prevents an unrelated writer from accidentally mixing or clearing a live
// session. This is a lease, not an identity check for local applications.
static UInt8 writerID[WriterIDBytes];
static UInt64 writerLastSeen;
static pid_t writerPID;
static Packet packets[PacketCount];
static UInt32 firstPacket;
static UInt32 queuedPackets;
static UInt32 firstPacketOffset;
typedef struct {
    UInt64 sampleTime;
    UInt64 arrival;
    Float32 sample;
} HistoryFrame;

static HistoryFrame history[HistoryFrames];
static UInt64 historyStart;
static UInt64 historyEnd;

static void lockAudio(void) {
    while (atomic_flag_test_and_set_explicit(&audioGate, memory_order_acquire)) {
        sched_yield();
    }
}

static void unlockAudio(void) {
    atomic_flag_clear_explicit(&audioGate, memory_order_release);
}

static void resetAudio(void) {
    firstPacket = 0;
    queuedPackets = 0;
    firstPacketOffset = 0;
    historyStart = historyEnd;
}

static void removeFirstPacket(void) {
    firstPacket = (firstPacket + 1) % PacketCount;
    --queuedPackets;
    firstPacketOffset = 0;
}

static void discardExpiredPackets(UInt64 now) {
    while (queuedPackets && now - packets[firstPacket].arrival >= staleTicks) {
        removeFirstPacket();
    }
}

static void readPackets(Float32 *output, UInt32 frames, UInt64 now,
                        bool recordHistory, UInt64 sampleTime) {
    discardExpiredPackets(now);
    while (frames && queuedPackets) {
        UInt32 available = PacketFrames - firstPacketOffset;
        UInt32 count = frames < available ? frames : available;
        const Packet *packet = &packets[firstPacket];
        memcpy(output, packet->samples + firstPacketOffset, count * sizeof(Float32));
        if (recordHistory) {
            for (UInt32 offset = 0; offset < count; ++offset) {
                UInt64 time = sampleTime + offset;
                history[time % HistoryFrames] = (HistoryFrame){time, packet->arrival, output[offset]};
            }
            sampleTime += count;
        }
        output += count;
        frames -= count;
        firstPacketOffset += count;
        if (firstPacketOffset == PacketFrames) {
            removeFirstPacket();
        }
    }
}

static HRESULT queryInterface(void *driver, REFIID uuid, LPVOID *outInterface) {
    if (!outInterface) {
        return E_POINTER;
    }
    *outInterface = NULL;
    if (driver != &interfacePointer) {
        return E_NOINTERFACE;
    }

    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    Boolean supported = requested &&
        (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID));
    if (requested) {
        CFRelease(requested);
    }
    if (!supported) {
        return E_NOINTERFACE;
    }
    atomic_fetch_add_explicit(&references, 1, memory_order_relaxed);
    *outInterface = &interfacePointer;
    return S_OK;
}

static ULONG addRef(void *driver) {
    return atomic_fetch_add_explicit(&references, 1, memory_order_relaxed) + 1;
}

static ULONG release(void *driver) {
    return atomic_fetch_sub_explicit(&references, 1, memory_order_relaxed) - 1;
}

static OSStatus initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef newHost) {
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS) {
        return kAudioHardwareUnspecifiedError;
    }
    host = newHost;
    ticksPerFrame = 1e9 * timebase.denom / timebase.numer / SampleRate;
    staleTicks = (UInt64)(ticksPerFrame * SampleRate / 5); // 200 ms
    atomic_store_explicit(&clockOrigin, mach_absolute_time(), memory_order_release);
    return noErr;
}

static OSStatus createDevice(AudioServerPlugInDriverRef driver, CFDictionaryRef description,
                             const AudioServerPlugInClientInfo *client, AudioObjectID *device) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroyDevice(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    return device == DeviceID ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus deviceClient(AudioServerPlugInDriverRef driver, AudioObjectID device,
                             const AudioServerPlugInClientInfo *client) {
    return device == DeviceID ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus configurationChange(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                    UInt64 action, void *info) {
    return device == DeviceID ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

// List sizes depend on scope. Empty lists let HAL discover that there are no
// outputs, controls, boxes or independent clock devices.
static OSStatus propertySize(AudioObjectID object, const AudioObjectPropertyAddress *address,
                             UInt32 *size) {
    const AudioObjectPropertySelector selector = address->mSelector;
    const AudioObjectPropertyScope scope = address->mScope;
    const bool global = scope == kAudioObjectPropertyScopeGlobal;
    const bool input = scope == kAudioObjectPropertyScopeInput;
    const bool output = scope == kAudioObjectPropertyScopeOutput;

    if (object != kAudioObjectPlugInObject && object != DeviceID && object != StreamID) {
        return kAudioHardwareBadObjectError;
    }
    if (address->mElement != kAudioObjectPropertyElementMain) {
        return kAudioHardwareUnknownPropertyError;
    }

    if (global) {
        switch (selector) {
            case kAudioObjectPropertyBaseClass:
            case kAudioObjectPropertyClass:
            case kAudioObjectPropertyOwner:
                *size = sizeof(UInt32);
                return noErr;
            case kAudioObjectPropertyName:
            case kAudioObjectPropertyManufacturer:
                *size = sizeof(CFStringRef);
                return noErr;
        }
    }

    if (object == kAudioObjectPlugInObject && global) {
        switch (selector) {
            case kAudioPlugInPropertyBundleID:
                *size = sizeof(CFStringRef);
                return noErr;
            case kAudioObjectPropertyOwnedObjects:
            case kAudioPlugInPropertyDeviceList:
            case kAudioPlugInPropertyTranslateUIDToDevice:
            case kAudioPlugInPropertyTranslateUIDToBox:
            case kAudioPlugInPropertyTranslateUIDToClockDevice:
                *size = sizeof(AudioObjectID);
                return noErr;
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList:
                *size = 0;
                return noErr;
        }
    }

    if (object == DeviceID) {
        if (global || input || output) {
            switch (selector) {
                case kAudioObjectPropertyOwnedObjects:
                case kAudioDevicePropertyStreams:
                    *size = output ? 0 : sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyControlList:
                    *size = 0;
                    return noErr;
            }
        }
        if (input || output) {
            switch (selector) {
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    *size = sizeof(UInt32);
                    return noErr;
            }
        }
        if (input && selector == kAudioDevicePropertyPreferredChannelLayout) {
            *size = offsetof(AudioChannelLayout, mChannelDescriptions);
            return noErr;
        }
        if (global) {
            switch (selector) {
                case kAudioObjectPropertyModelName:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *size = sizeof(CFStringRef);
                    return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    *size = sizeof(AudioObjectID);
                    return noErr;
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockIsStable:
                case kAudioDevicePropertyClockAlgorithm:
                    *size = sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *size = sizeof(Float64);
                    return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *size = sizeof(AudioValueRange);
                    return noErr;
                case kAudioObjectPropertyCustomPropertyInfoList:
                    *size = sizeof(AudioServerPlugInCustomPropertyInfo);
                    return noErr;
                case MicrophoneData:
                    *size = sizeof(CFDataRef);
                    return noErr;
            }
        }
    }

    if (object == StreamID && global) {
        switch (selector) {
            case kAudioObjectPropertyOwnedObjects:
                *size = 0;
                return noErr;
            case kAudioStreamPropertyIsActive:
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyTerminalType:
            case kAudioStreamPropertyStartingChannel:
            case kAudioStreamPropertyLatency:
                *size = sizeof(UInt32);
                return noErr;
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                *size = sizeof(AudioStreamBasicDescription);
                return noErr;
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                *size = sizeof(AudioStreamRangedDescription);
                return noErr;
        }
    }

    return kAudioHardwareUnknownPropertyError;
}

static Boolean hasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                           const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return propertySize(object, address, &size) == noErr;
}

static OSStatus isPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                                   const AudioObjectPropertyAddress *address, Boolean *settable) {
    UInt32 size;
    OSStatus status = propertySize(object, address, &size);
    if (status == noErr) {
        *settable = address->mSelector == MicrophoneData;
    }
    return status;
}

static OSStatus qualifiedPropertySize(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                      UInt32 qualifierSize, const void *qualifier, UInt32 *size) {
    OSStatus status = propertySize(object, address, size);
    if (status != noErr || *size == 0 || qualifierSize == 0 ||
        address->mSelector != kAudioObjectPropertyOwnedObjects) {
        return status;
    }
    if (!qualifier || qualifierSize % sizeof(AudioClassID) != 0) {
        return kAudioHardwareBadPropertySizeError;
    }

    const UInt8 *bytes = qualifier;
    AudioClassID childClass = object == kAudioObjectPlugInObject ? kAudioDeviceClassID : kAudioStreamClassID;
    for (UInt32 offset = 0; offset < qualifierSize; offset += sizeof(AudioClassID)) {
        AudioClassID filter;
        memcpy(&filter, bytes + offset, sizeof(filter));
        if (filter == childClass || filter == kAudioObjectClassID) {
            return noErr;
        }
    }
    *size = 0;
    return noErr;
}

static OSStatus getPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                                    const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                                    const void *qualifier, UInt32 *size) {
    return qualifiedPropertySize(object, address, qualifierSize, qualifier, size);
}

static OSStatus getPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                                const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                                const void *qualifier, UInt32 capacity, UInt32 *size, void *data) {
    OSStatus status = qualifiedPropertySize(object, address, qualifierSize, qualifier, size);
    if (status != noErr || *size == 0) {
        return status;
    }
    if (capacity < *size) {
        *size = 0;
        return kAudioHardwareBadPropertySizeError;
    }

    union {
        UInt32 number;
        Float64 rate;
        CFTypeRef cf;
        AudioValueRange range;
        AudioChannelLayout layout;
        AudioStreamBasicDescription format;
        AudioStreamRangedDescription rangedFormat;
        AudioServerPlugInCustomPropertyInfo custom;
    } value = {0};

    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass:
            value.number = kAudioObjectClassID;
            break;
        case kAudioObjectPropertyClass:
            if (object == kAudioObjectPlugInObject) {
                value.number = kAudioPlugInClassID;
            } else {
                value.number = object == DeviceID ? kAudioDeviceClassID : kAudioStreamClassID;
            }
            break;
        case kAudioObjectPropertyOwner:
            if (object == kAudioObjectPlugInObject) {
                value.number = kAudioObjectUnknown;
            } else {
                value.number = object == DeviceID ? kAudioObjectPlugInObject : DeviceID;
            }
            break;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyModelName:
            value.cf = CFRetain(CFSTR("ScreenSwoop Microphone"));
            break;
        case kAudioObjectPropertyManufacturer:
            value.cf = CFRetain(CFSTR("ScreenSwoop"));
            break;
        case kAudioPlugInPropertyBundleID:
            value.cf = CFRetain(CFSTR("xyz.pan1c.remote.microphone.driver"));
            break;
        case kAudioDevicePropertyDeviceUID:
            value.cf = CFRetain(CFSTR("xyz.pan1c.remote.microphone"));
            break;
        case kAudioDevicePropertyModelUID:
            value.cf = CFRetain(CFSTR("xyz.pan1c.remote.microphone.model"));
            break;
        case kAudioPlugInPropertyDeviceList:
        case kAudioDevicePropertyRelatedDevices:
            value.number = DeviceID;
            break;
        case kAudioObjectPropertyOwnedObjects:
            value.number = object == kAudioObjectPlugInObject ? DeviceID : StreamID;
            break;
        case kAudioDevicePropertyStreams:
            value.number = StreamID;
            break;
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyTranslateUIDToClockDevice: {
            if (qualifierSize != sizeof(CFStringRef) || !qualifier) {
                *size = 0;
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef uid;
            memcpy(&uid, qualifier, sizeof(uid));
            if (!uid || CFGetTypeID(uid) != CFStringGetTypeID()) {
                *size = 0;
                return kAudioHardwareIllegalOperationError;
            }
            value.number = kAudioObjectUnknown;
            if (address->mSelector == kAudioPlugInPropertyTranslateUIDToDevice &&
                CFEqual(uid, CFSTR("xyz.pan1c.remote.microphone"))) {
                value.number = DeviceID;
            }
            break;
        }
        case kAudioDevicePropertyTransportType:
            value.number = kAudioDeviceTransportTypeVirtual;
            break;
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyClockIsStable:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyStartingChannel:
            value.number = 1;
            break;
        case kAudioDevicePropertyDeviceIsRunning:
            value.number = atomic_load_explicit(&runningClients, memory_order_relaxed) != 0;
            break;
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
            value.number = address->mScope == kAudioObjectPropertyScopeInput;
            break;
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            value.number = 0;
            break;
        case kAudioDevicePropertyClockAlgorithm:
            value.number = kAudioDeviceClockAlgorithmRaw;
            break;
        case kAudioDevicePropertyZeroTimeStampPeriod:
            value.number = TimestampPeriod;
            break;
        case kAudioDevicePropertyNominalSampleRate:
            value.rate = SampleRate;
            break;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            value.range = (AudioValueRange){SampleRate, SampleRate};
            break;
        case kAudioDevicePropertyPreferredChannelLayout:
            value.layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
            break;
        case kAudioObjectPropertyCustomPropertyInfoList:
            value.custom = (AudioServerPlugInCustomPropertyInfo){
                MicrophoneData,
                kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                kAudioServerPlugInCustomPropertyDataTypeNone
            };
            break;
        case MicrophoneData:
            value.cf = CFDataCreate(NULL, NULL, 0);
            if (!value.cf) {
                *size = 0;
                return kAudioHardwareUnspecifiedError;
            }
            break;
        case kAudioStreamPropertyTerminalType:
            value.number = kAudioStreamTerminalTypeMicrophone;
            break;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            value.format = streamFormat;
            break;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            value.rangedFormat = (AudioStreamRangedDescription){streamFormat, {SampleRate, SampleRate}};
            break;
        default:
            *size = 0;
            return kAudioHardwareUnknownPropertyError;
    }

    memcpy(data, &value, *size);
    return noErr;
}

static OSStatus setPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t pid,
                                const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                                const void *qualifier, UInt32 size, const void *data) {
    UInt32 propertyBytes;
    OSStatus status = propertySize(object, address, &propertyBytes);
    if (status != noErr) {
        return status;
    }
    if (address->mSelector != MicrophoneData) {
        return kAudioHardwareIllegalOperationError;
    }
    if (size != propertyBytes || qualifierSize || !data) {
        return kAudioHardwareBadPropertySizeError;
    }

    CFDataRef payload;
    memcpy(&payload, data, sizeof(payload));
    if (!payload || CFGetTypeID(payload) != CFDataGetTypeID()) {
        return kAudioHardwareIllegalOperationError;
    }

    // CFData = 16-byte writer ID + (open/close byte, or a block of audio).
    CFIndex bytes = CFDataGetLength(payload);
    Float32 samples[PacketFrames];
    bool command = bytes == WriterIDBytes + 1;
    if (!command && bytes != WriterIDBytes + sizeof(samples)) {
        return kAudioHardwareBadPropertySizeError;
    }
    const UInt8 *identifier = CFDataGetBytePtr(payload);
    const UInt8 *body = identifier + WriterIDBytes;
    if (command) {
        if (body[0] > 1) {
            return kAudioHardwareIllegalOperationError;
        }
    } else {
        memcpy(samples, body, sizeof(samples));
        for (UInt32 frame = 0; frame < PacketFrames; ++frame) {
            Float32 sample = samples[frame];
            samples[frame] = isfinite(sample) ? fminf(1, fmaxf(-1, sample)) : 0;
        }
    }

    lockAudio();
    UInt64 now = mach_continuous_time();
    bool owns = writerLastSeen && (!writerPID || !pid || writerPID == pid)
        && memcmp(writerID, identifier, WriterIDBytes) == 0;
    if (command && body[0] == 1) {
        // Recover automatically after a crashed host. The same writer can
        // renew a standby lease with this command when no media is flowing.
        if (writerLastSeen && !owns && now - writerLastSeen < 10 * staleTicks) {
            unlockAudio();
            return kAudioHardwareIllegalOperationError;
        }
        resetAudio();
        memcpy(writerID, identifier, WriterIDBytes);
        writerPID = pid;
        writerLastSeen = now;
        unlockAudio();
        return noErr;
    }
    if (!owns) {
        unlockAudio();
        return kAudioHardwareIllegalOperationError;
    }
    writerLastSeen = now;
    if (command) {
        resetAudio();
        writerLastSeen = 0;
        memset(writerID, 0, sizeof(writerID));
    } else if (atomic_load_explicit(&runningClients, memory_order_relaxed) != 0) {
        discardExpiredPackets(now);
        if (queuedPackets == PacketCount) {
            removeFirstPacket();
        }
        Packet *packet = &packets[(firstPacket + queuedPackets) % PacketCount];
        packet->arrival = now;
        memcpy(packet->samples, samples, sizeof(samples));
        ++queuedPackets;
    }
    unlockAudio();
    return noErr;
}

static void notifyRunningChanged(void) {
    if (host) {
        AudioObjectPropertyAddress running = {
            kAudioDevicePropertyDeviceIsRunning,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        host->PropertiesChanged(host, DeviceID, 1, &running);
    }
}

static OSStatus startIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (device != DeviceID) {
        return kAudioHardwareBadObjectError;
    }
    lockAudio();
    UInt32 previous = atomic_fetch_add_explicit(&runningClients, 1, memory_order_relaxed);
    unlockAudio();
    if (previous == 0) {
        notifyRunningChanged();
    }
    return noErr;
}

static OSStatus stopIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32 client) {
    if (device != DeviceID) {
        return kAudioHardwareBadObjectError;
    }
    lockAudio();
    UInt32 previous = atomic_load_explicit(&runningClients, memory_order_relaxed);
    if (previous == 0) {
        unlockAudio();
        return kAudioHardwareIllegalOperationError;
    }
    atomic_store_explicit(&runningClients, previous - 1, memory_order_relaxed);
    if (previous == 1) {
        memset(history, 0, sizeof(history));
        historyEnd = 0;
        resetAudio();
    }
    unlockAudio();
    if (previous == 1) {
        notifyRunningChanged();
    }
    return noErr;
}

static OSStatus getZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                 UInt32 client, Float64 *sampleTime, UInt64 *hostTime, UInt64 *seed) {
    if (device != DeviceID) {
        return kAudioHardwareBadObjectError;
    }
    UInt64 origin = atomic_load_explicit(&clockOrigin, memory_order_acquire);
    Float64 ticksPerPeriod = TimestampPeriod * ticksPerFrame;
    UInt64 periods = (UInt64)((mach_absolute_time() - origin) / ticksPerPeriod);
    *sampleTime = (Float64)periods * TimestampPeriod;
    *hostTime = origin + (UInt64)(periods * ticksPerPeriod);
    *seed = 1;
    return noErr;
}

static OSStatus willDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  UInt32 client, UInt32 operation, Boolean *willDo, Boolean *inPlace) {
    if (device != DeviceID) {
        return kAudioHardwareBadObjectError;
    }
    *willDo = operation == kAudioServerPlugInIOOperationReadInput;
    *inPlace = *willDo;
    return noErr;
}

static OSStatus ioOperationBoundary(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                    UInt32 client, UInt32 operation, UInt32 frames,
                                    const AudioServerPlugInIOCycleInfo *cycle) {
    return device == DeviceID ? noErr : kAudioHardwareBadObjectError;
}

// All clients requesting a given hardware sample see the same frame. Requests
// for expired, discarded or skipped sample times stay silent and never drain
// the queue a second time.
static void readCycle(Float32 *output, UInt32 frames, const AudioTimeStamp *inputTime, UInt64 now) {
    if (!(inputTime->mFlags & kAudioTimeStampSampleTimeValid) ||
        !(inputTime->mSampleTime >= 0 && inputTime->mSampleTime < 0x1p63)) {
        readPackets(output, frames, now, false, 0);
        return;
    }

    UInt64 start = (UInt64)inputTime->mSampleTime;
    UInt64 end = start + frames;
    UInt64 cachedStart = start > historyStart ? start : historyStart;
    UInt64 cachedEnd = end < historyEnd ? end : historyEnd;
    for (UInt64 frame = cachedStart; frame < cachedEnd; ++frame) {
        const HistoryFrame *cached = &history[frame % HistoryFrames];
        if (cached->sampleTime == frame && now - cached->arrival < staleTicks) {
            output[frame - start] = cached->sample;
        }
    }

    if (end <= historyEnd) {
        return;
    }

    UInt64 freshStart = start > historyEnd ? start : historyEnd;
    readPackets(output + (freshStart - start), (UInt32)(end - freshStart), now, true, freshStart);
    if (freshStart > historyEnd) {
        historyStart = freshStart;
    }
    if (end - historyStart > HistoryFrames) {
        historyStart = end - HistoryFrames;
    }
    historyEnd = end;
}

static OSStatus doIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device,
                              AudioObjectID stream, UInt32 client, UInt32 operation, UInt32 frames,
                              const AudioServerPlugInIOCycleInfo *cycle, void *mainBuffer,
                              void *secondaryBuffer) {
    if (device != DeviceID || stream != StreamID) {
        return kAudioHardwareBadObjectError;
    }
    if (operation != kAudioServerPlugInIOOperationReadInput || !mainBuffer) {
        return kAudioHardwareUnsupportedOperationError;
    }
    memset(mainBuffer, 0, (size_t)frames * sizeof(Float32));
    if (atomic_flag_test_and_set_explicit(&audioGate, memory_order_acquire)) {
        return noErr;
    }
    if (atomic_load_explicit(&runningClients, memory_order_relaxed) != 0) {
        readCycle(mainBuffer, frames, &cycle->mInputTime, mach_continuous_time());
    }
    unlockAudio();
    return noErr;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = queryInterface,
    .AddRef = addRef,
    .Release = release,
    .Initialize = initialize,
    .CreateDevice = createDevice,
    .DestroyDevice = destroyDevice,
    .AddDeviceClient = deviceClient,
    .RemoveDeviceClient = deviceClient,
    .PerformDeviceConfigurationChange = configurationChange,
    .AbortDeviceConfigurationChange = configurationChange,
    .HasProperty = hasProperty,
    .IsPropertySettable = isPropertySettable,
    .GetPropertyDataSize = getPropertyDataSize,
    .GetPropertyData = getPropertyData,
    .SetPropertyData = setPropertyData,
    .StartIO = startIO,
    .StopIO = stopIO,
    .GetZeroTimeStamp = getZeroTimeStamp,
    .WillDoIOOperation = willDoIOOperation,
    .BeginIOOperation = ioOperationBoundary,
    .DoIOOperation = doIOOperation,
    .EndIOOperation = ioOperationBoundary
};

__attribute__((visibility("default")))
void *ScreenSwoopMicrophoneFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    addRef(&interfacePointer);
    return &interfacePointer;
}
