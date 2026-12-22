// Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
#include <CoreAudio/AudioServerPlugIn.h>
#include <assert.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

enum { PacketFrames = 512 };
static AudioServerPlugInDriverRef driver;
static AudioObjectID device;
static AudioObjectID stream;
static UInt32 runningNotifications;

static OSStatus propertiesChanged(AudioServerPlugInHostRef host, AudioObjectID object,
                                  UInt32 count, const AudioObjectPropertyAddress *addresses) {
    assert(host && object == device && count == 1);
    assert(addresses[0].mSelector == kAudioDevicePropertyDeviceIsRunning);
    ++runningNotifications;
    return noErr;
}

static AudioObjectPropertyAddress global(AudioObjectPropertySelector selector) {
    return (AudioObjectPropertyAddress){
        selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
}

static UInt32 readProperty(AudioObjectID object, const AudioObjectPropertyAddress *address,
                           UInt32 capacity, void *out) {
    UInt32 actual;
    assert((*driver)->GetPropertyData(driver, object, 0, address, 0, NULL,
                                      capacity, &actual, out) == noErr);
    return actual;
}

static UInt32 hasReaders(void) {
    AudioObjectPropertyAddress running = global(kAudioDevicePropertyDeviceIsRunning);
    UInt32 value;
    assert(readProperty(device, &running, sizeof(value), &value) == sizeof(value));
    return value;
}

static OSStatus writeProperty(CFTypeRef value) {
    AudioObjectPropertyAddress mic = global('ssmc');
    return (*driver)->SetPropertyData(driver, device, 0, &mic, 0, NULL, sizeof(value), &value);
}

static OSStatus command(UInt8 writer, UInt8 open) {
    UInt8 bytes[17] = {writer};
    bytes[16] = open;
    CFDataRef data = CFDataCreate(NULL, bytes, sizeof(bytes));
    OSStatus status = writeProperty(data);
    CFRelease(data);
    return status;
}

static OSStatus writePacket(UInt8 writer, Float32 sample) {
    Float32 packet[PacketFrames];
    for (UInt32 i = 0; i < PacketFrames; ++i) {
        packet[i] = sample;
    }
    UInt8 bytes[16 + sizeof(packet)] = {writer};
    memcpy(bytes + 16, packet, sizeof(packet));
    CFDataRef data = CFDataCreate(NULL, bytes, sizeof(bytes));
    OSStatus status = writeProperty(data);
    CFRelease(data);
    return status;
}

static void sendPacket(Float32 sample) {
    assert(writePacket(1, sample) == noErr);
}

static void expectAudio(Float64 sampleTime, UInt32 frames, Float32 expected) {
    Float32 buffer[2 * PacketFrames];
    assert(frames <= 2 * PacketFrames);
    memset(buffer, 0xFF, sizeof(buffer));
    AudioServerPlugInIOCycleInfo cycle = {
        .mInputTime = {.mSampleTime = sampleTime, .mFlags = kAudioTimeStampSampleTimeValid}
    };
    assert((*driver)->DoIOOperation(driver, device, stream, 1,
                                    kAudioServerPlugInIOOperationReadInput, frames,
                                    &cycle, buffer, NULL) == noErr);
    for (UInt32 i = 0; i < frames; ++i) {
        assert(buffer[i] == expected);
    }
}

static void waitMilliseconds(long milliseconds) {
    struct timespec remaining = {
        .tv_sec = milliseconds / 1000, .tv_nsec = (milliseconds % 1000) * 1000000
    };
    while (nanosleep(&remaining, &remaining) != 0) {
        continue;
    }
}

int main(int argc, char **argv) {
    assert(argc == 2);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1],
                                                           (CFIndex)strlen(argv[1]), true);
    assert(url);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CFRelease(url);
    assert(plugin);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(factories && CFArrayGetCount(factories) == 1);
    AudioServerPlugInDriverRef instance = CFPlugInInstanceCreate(NULL,
        (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0), kAudioServerPlugInTypeUUID);
    CFRelease(factories);
    assert(instance);
    void *queried = NULL;
    assert((*instance)->QueryInterface(instance,
              CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &queried) == S_OK);
    assert(queried == instance);
    driver = queried;
    AudioServerPlugInHostInterface mockHost = {.PropertiesChanged = propertiesChanged};
    assert((*driver)->Initialize(driver, &mockHost) == noErr);

    AudioObjectPropertyAddress address = global(kAudioPlugInPropertyDeviceList);
    assert(readProperty(kAudioObjectPlugInObject, &address, sizeof(device), &device) == sizeof(device));
    address = global(kAudioDevicePropertyDeviceUID);
    CFStringRef uid;
    readProperty(device, &address, sizeof(uid), &uid);
    assert(CFEqual(uid, CFSTR("xyz.pan1c.remote.microphone")));
    address = global(kAudioPlugInPropertyTranslateUIDToDevice);
    AudioObjectID translated;
    UInt32 actual;
    assert((*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &address, sizeof(uid), &uid,
                                      sizeof(translated), &actual, &translated) == noErr);
    assert(translated == device);
    CFRelease(uid);

    address = global(kAudioObjectPropertyName);
    CFStringRef name;
    readProperty(device, &address, sizeof(name), &name);
    assert(CFEqual(name, CFSTR("ScreenSwoop Microphone")));
    CFRelease(name);

    address = global(kAudioDevicePropertyStreams);
    address.mScope = kAudioObjectPropertyScopeInput;
    assert(readProperty(device, &address, sizeof(stream), &stream) == sizeof(stream));
    address.mScope = kAudioObjectPropertyScopeOutput;
    assert(readProperty(device, &address, 0, &actual) == 0);

    address = global(kAudioStreamPropertyPhysicalFormat);
    AudioStreamBasicDescription format;
    readProperty(stream, &address, sizeof(format), &format);
    assert(format.mSampleRate == 48000 && format.mChannelsPerFrame == 1);
    assert(format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags == kAudioFormatFlagsNativeFloatPacked);
    assert(format.mBytesPerFrame == sizeof(Float32) && format.mBitsPerChannel == 32);

    address = global(kAudioObjectPropertyCustomPropertyInfoList);
    AudioServerPlugInCustomPropertyInfo custom;
    assert(readProperty(device, &address, sizeof(custom), &custom) == sizeof(custom));
    assert(custom.mSelector == 'ssmc');
    assert(custom.mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList);
    assert(custom.mQualifierDataType == kAudioServerPlugInCustomPropertyDataTypeNone);
    address = global(custom.mSelector);
    Boolean settable = false;
    assert((*driver)->IsPropertySettable(driver, device, 0, &address, &settable) == noErr && settable);
    assert(writeProperty(CFSTR("invalid")) == kAudioHardwareIllegalOperationError);
    UInt8 malformed = 0;
    CFDataRef bad = CFDataCreate(NULL, &malformed, 1);
    assert(writeProperty(bad) == kAudioHardwareBadPropertySizeError);
    CFRelease(bad);

    Boolean willDo, inPlace;
    assert((*driver)->WillDoIOOperation(driver, device, 1, kAudioServerPlugInIOOperationReadInput,
                                        &willDo, &inPlace) == noErr && willDo && inPlace);
    assert((*driver)->WillDoIOOperation(driver, device, 1, kAudioServerPlugInIOOperationWriteMix,
                                        &willDo, &inPlace) == noErr && !willDo);
    assert(writePacket(1, 0.25f) != noErr); // No writer grant.
    assert(command(1, 1) == noErr);
    sendPacket(0.25f);
    assert(command(1, 1) == noErr); // Renewing a standby writer doesn't start I/O.
    assert(hasReaders() == 0 && runningNotifications == 0);
    assert((*driver)->StartIO(driver, device, 1) == noErr);
    assert(hasReaders() == 1);
    expectAudio(0, PacketFrames, 0);
    sendPacket(0.25f);
    assert(command(2, 1) != noErr);
    assert(command(2, 0) != noErr);
    assert(writePacket(2, 0.875f) != noErr);
    expectAudio(512, 256, 0.25f);
    expectAudio(512, 256, 0.25f); // Another reader of the same hardware samples.
    expectAudio(768, 256, 0.25f);
    expectAudio(1024, PacketFrames, 0); // Underflow.
    sendPacket(0.5f);
    expectAudio(1024, PacketFrames, 0); // Previously returned silence stays silent.
    expectAudio(1536, PacketFrames, 0.5f);

    sendPacket(0.75f);
    CFDataRef readback;
    assert(readProperty(device, &address, sizeof(readback), &readback) == sizeof(readback));
    assert(CFDataGetLength(readback) == 0);
    assert(writeProperty(readback) != noErr);
    assert(command(1, 0) == noErr);
    assert(command(2, 1) == noErr);
    assert(command(1, 0) != noErr); // Retired writer cannot flush its successor.
    assert(command(2, 0) == noErr);
    assert(command(1, 1) == noErr);
    CFRelease(readback);
    expectAudio(1536, PacketFrames, 0); // Reset drops the history and queued audio.
    expectAudio(2048, PacketFrames, 0);

    sendPacket(0.125f);
    sendPacket(0.25f);
    sendPacket(0.375f);
    sendPacket(0.5f);
    for (unsigned i = 0; i < 13; ++i) { sendPacket(0.625f); }
    expectAudio(2560, PacketFrames, 0.25f); // Full queue drops its oldest packet.
    expectAudio(3072, PacketFrames, 0.375f);
    waitMilliseconds(230);
    expectAudio(3072, PacketFrames, 0); // Expired history.
    expectAudio(3584, PacketFrames, 0); // Expired queue.
    sendPacket(0.875f);
    expectAudio(4096, PacketFrames, 0.875f);

    Float64 before, after;
    UInt64 beforeHost, afterHost, seed, afterSeed;
    assert((*driver)->GetZeroTimeStamp(driver, device, 1, &before, &beforeHost, &seed) == noErr);
    waitMilliseconds(400);
    assert((*driver)->GetZeroTimeStamp(driver, device, 1, &after, &afterHost, &afterSeed) == noErr);
    UInt32 period;
    address = global(kAudioDevicePropertyZeroTimeStampPeriod);
    readProperty(device, &address, sizeof(period), &period);
    assert(period >= 10923 && after > before && afterHost > beforeHost && seed == afterSeed);
    assert((UInt64)(after - before) % period == 0);
    mach_timebase_info_data_t timebase;
    assert(mach_timebase_info(&timebase) == KERN_SUCCESS);
    Float64 sampleNanoseconds = (after - before) * 1e9 / 48000;
    Float64 hostNanoseconds = (Float64)(afterHost - beforeHost) * timebase.numer / timebase.denom;
    assert(sampleNanoseconds - hostNanoseconds < 100 && hostNanoseconds - sampleNanoseconds < 100);

    sendPacket(0.5f);
    assert((*driver)->StartIO(driver, device, 2) == noErr);
    assert((*driver)->StopIO(driver, device, 1) == noErr);
    assert(hasReaders() == 1); // Second reader is still using the input.
    expectAudio(4608, PacketFrames, 0.5f);
    sendPacket(0.75f);
    assert((*driver)->StopIO(driver, device, 2) == noErr);
    assert(hasReaders() == 0);
    assert((*driver)->StartIO(driver, device, 1) == noErr);
    expectAudio(0, PacketFrames, 0);
    sendPacket(0.5f);
    expectAudio(512, PacketFrames, 0.5f);
    assert((*driver)->StopIO(driver, device, 1) == noErr);
    assert(runningNotifications == 4);
    assert((*driver)->Release(driver) == 1);
    assert((*instance)->Release(instance) == 0);
    CFRelease(plugin);
    puts("ScreenSwoop Microphone plug-in tests passed.");
}
