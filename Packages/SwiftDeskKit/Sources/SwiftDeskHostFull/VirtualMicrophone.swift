// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreAudio
import Foundation
import SwiftDeskHostCore

/// One redirected session at a time. The driver exposes one input stream
/// to applications, and no output device or readable audio property.
final class VirtualMicrophone: HostMicrophoneSink, @unchecked Sendable {
    private static let lock = NSLock()
    private static var occupied = false
    private static let address = AudioObjectPropertyAddress(
        mSelector: 0x73736D63, // 'ssmc', CFData (writer UUID + command or native Float32)
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
    )

    private static func findDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var uid = "xyz.pan1c.remote.microphone" as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let status = withUnsafePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        var property = Self.address
        var writable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &property, &writable) == noErr,
              writable.boolValue else { return nil }
        return device
    }

    static var isAvailable: Bool { findDevice() != nil }

    private let writer = UUID().uuid
    private let device: AudioDeviceID
    private var active = false
    private var renewedAt = ContinuousClock.now

    init() throws {
        guard let device = Self.findDevice() else { throw MicrophoneRedirectionError.unavailable }
        self.device = device
        try Self.lock.withLock {
            guard !Self.occupied else { throw MicrophoneRedirectionError.busy }
            try submit(command: 1)
            Self.occupied = true
            active = true
        }
    }

    func hasReaders() throws -> Bool {
        try Self.lock.withLock {
            // The driver has only an input stream. Our CFData writer never starts
            // I/O. Ask HAL about readers in *all* processes, not just this one.
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
            )
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: running))
            guard active, AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr,
                  size == MemoryLayout<UInt32>.size, running <= 1 else {
                throw MicrophoneRedirectionError.unavailable
            }
            // The driver recovers abandoned writers after two seconds. Renew
            // locally when idle, without sending dummy samples over the tunnel.
            if renewedAt.duration(to: .now) >= .seconds(1) {
                try submit(command: 1)
                renewedAt = .now
            }
            return running != 0
        }
    }

    func write(_ samples: [Float]) throws {
        try Self.lock.withLock {
            guard active, samples.count == 512 else { throw MicrophoneRedirectionError.unavailable }
            try submit(samples: samples)
            renewedAt = .now
        }
    }

    func close() {
        Self.lock.withLock {
            guard active else { return }
            active = false
            try? submit(command: 0)
            Self.occupied = false
        }
    }

    private func submit(command: UInt8? = nil, samples: [Float] = []) throws {
        var data = Data(capacity: 16 + max(1, samples.count * MemoryLayout<Float>.size))
        withUnsafeBytes(of: writer) { data.append(contentsOf: $0) }
        if let command {
            data.append(command)
        } else {
            samples.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        var value = data as CFData
        var address = Self.address
        let status = withUnsafePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), pointer)
        }
        if command == 1, status == kAudioHardwareIllegalOperationError { throw MicrophoneRedirectionError.busy }
        guard status == noErr else { throw MicrophoneRedirectionError.unavailable }
    }

    deinit { close() }
}
#endif
