// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import Foundation
import SwiftDeskCore
import os

#if os(macOS)
import CoreAudio
#endif

public enum MicrophoneCaptureError: LocalizedError {
    case permissionDenied
    case alreadyRunning
    case unavailable
    case virtualMicrophone
    case interrupted
    case routeChanged
    case conversionFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: return "Microphone access was denied."
        case .alreadyRunning: return "Microphone capture is already running."
        case .unavailable: return "No microphone input is available."
        case .virtualMicrophone: return "Select a physical microphone as the Mac’s input device."
        case .interrupted: return "Microphone capture was interrupted."
        case .routeChanged: return "The microphone input changed."
        case .conversionFailed: return "The microphone audio could not be converted."
        }
    }
}

/// Captures the selected local input only after an explicit start.
public final class MicrophoneCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xyz.pan1c.remote.microphone.control", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let requestLock = NSLock()
    private let permission: @Sendable () async -> Bool
    private var request: UUID?

    // Owned by the control queue.
    private var active: UUID?
    private var engine: AVAudioEngine?
    private var pipeline: MicrophonePipeline?
    private var observers: [NSObjectProtocol] = []
    #if os(macOS)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    #endif

    public convenience init() {
        self.init(permission: { await Self.requestPermission() })
    }

    init(permission: @escaping @Sendable () async -> Bool) {
        self.permission = permission
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    /// Delivers stereo, interleaved Float32 PCM at 48 kHz in 512-frame chunks on a worker queue.
    public func start(
        onPCM: @escaping @Sendable ([Float]) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) async throws {
        try Task.checkCancellation()
        let id = try reserve()
        try await withTaskCancellationHandler {
            do {
                guard isCurrent(id) else { throw CancellationError() }
                let granted = await permission()
                try Task.checkCancellation()
                guard isCurrent(id) else { throw CancellationError() }
                guard granted else { throw MicrophoneCaptureError.permissionDenied }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    queue.async {
                        continuation.resume(with: Result {
                            do {
                                try self.startOnQueue(id, onPCM: onPCM, onFailure: onFailure)
                            } catch {
                                if self.active == id { self.teardownOnQueue() }
                                throw error
                            }
                        })
                    }
                }
                try Task.checkCancellation()
                guard isCurrent(id) else { throw CancellationError() }
            } catch {
                cancel(id)
                throw error
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    public func stop() {
        guard let id = requestLock.withLock({ request }) else { return }
        cancel(id)
    }

    private func reserve() throws -> UUID {
        try requestLock.withLock {
            guard request == nil else { throw MicrophoneCaptureError.alreadyRunning }
            let id = UUID()
            request = id
            return id
        }
    }

    private func isCurrent(_ id: UUID) -> Bool {
        requestLock.withLock { request == id }
    }

    private func cancel(_ id: UUID) {
        requestLock.withLock {
            if request == id { request = nil }
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            if active == id { teardownOnQueue() }
        } else {
            queue.sync {
                if active == id { teardownOnQueue() }
            }
        }
    }

    private static func requestPermission() async -> Bool {
        #if os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
        #else
        return await AVAudioApplication.requestRecordPermission()
        #endif
    }

    private func startOnQueue(
        _ id: UUID,
        onPCM: @escaping @Sendable ([Float]) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void
    ) throws {
        guard isCurrent(id) else { throw CancellationError() }
        teardownOnQueue()
        active = id

        let reportFailure: @Sendable (Error) -> Void = { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.active == id, self.isCurrent(id) else { return }
                self.teardownOnQueue()
                // If stop won the race, suppress this notification.
                let notify = self.requestLock.withLock {
                    guard self.request == id else { return false }
                    self.request = nil
                    return true
                }
                if notify { onFailure(error) }
            }
        }

        #if os(iOS)
        try MobileAudioSession.shared.beginCapture(id)
        let session = AVAudioSession.sharedInstance()
        let inputUIDs = session.currentRoute.inputs.map(\.uid)
        guard !inputUIDs.isEmpty else { throw MicrophoneCaptureError.unavailable }
        #else
        let device = try Self.defaultInputDevice()
        #endif

        let engine = AVAudioEngine()
        let input = engine.inputNode
        #if os(iOS)
        // On speakerphone prevent remote playback bleeding back into voice input.
        // Keep headset routes intact. Some newer phones provide this in default mode.
        let speaker = session.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        var needsProcessing = speaker && session.currentRoute.inputs.contains { $0.portType == .builtInMic }
        if #available(iOS 18.2, *), session.isEchoCancelledInputEnabled {
            needsProcessing = false
        }
        if needsProcessing {
            try? input.setVoiceProcessingEnabled(true)
            if input.isVoiceProcessingEnabled {
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: false, duckingLevel: .min
                )
            }
        }
        #else
        // Bind the input to the verified device before attaching the tap. A default
        // device change must never redirect a live tap to ScreenSwoop's own output.
        guard let unit = input.audioUnit else { throw MicrophoneCaptureError.unavailable }
        var deviceID = device
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else { throw MicrophoneCaptureError.unavailable }
        #endif
        let center = NotificationCenter.default
        #if os(iOS)
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            reportFailure(MicrophoneCaptureError.routeChanged)
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                reportFailure(MicrophoneCaptureError.interrupted)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { _ in
            if session.currentRoute.inputs.map(\.uid) != inputUIDs {
                reportFailure(MicrophoneCaptureError.routeChanged)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
            reportFailure(MicrophoneCaptureError.interrupted)
        })
        #else
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if (try? Self.defaultInputDevice()) != device {
                reportFailure(MicrophoneCaptureError.routeChanged)
            }
        }
        var address = Self.inputDeviceAddress
        guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr
        else { throw MicrophoneCaptureError.unavailable }
        deviceListener = listener
        #endif

        func startTap(_ format: AVAudioFormat) throws {
            guard isCurrent(id) else { throw CancellationError() }
            guard format.channelCount > 0, (8_000...384_000).contains(format.sampleRate),
                  format.commonFormat == .pcmFormatFloat32
            else { throw MicrophoneCaptureError.unavailable }
            let pipeline = try MicrophonePipeline(
                nativeFormat: format,
                onPCM: { [weak self] samples in
                    guard self?.isCurrent(id) == true else { return }
                    onPCM(samples)
                },
                onFailure: reportFailure
            )
            #if os(macOS)
            let tapFormat: AVAudioFormat? = format
            #else
            let tapFormat: AVAudioFormat? = nil
            #endif
            input.installTap(onBus: 0, bufferSize: 512, format: tapFormat) { buffer, _ in
                pipeline.receive(buffer)
            }
            do {
                try engine.start()
            } catch {
                pipeline.stop()
                input.removeTap(onBus: 0)
                throw error
            }
            self.engine = engine
            self.pipeline = pipeline
        }

        #if os(macOS)
        let tap = try MacMicrophoneInput(readFormat: {
            try Self.verifiedFormat(engine, device: device)
        }, startTap: startTap)

        // Bluetooth negotiation can post a delayed notification even when the
        // engine is still running with the verified input and matching tap.
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
            [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.active == id, self.isCurrent(id), let engine = self.engine else { return }
                let current = try? Self.verifiedFormat(engine, device: device)
                if !tap.isValid(isRunning: engine.isRunning, verifiedFormat: current) {
                    reportFailure(MicrophoneCaptureError.routeChanged)
                }
            }
        })
        let current = try Self.verifiedFormat(engine, device: device)
        guard tap.isValid(isRunning: engine.isRunning, verifiedFormat: current) else {
            throw MicrophoneCaptureError.routeChanged
        }
        #else
        try startTap(input.outputFormat(forBus: 0))
        guard session.currentRoute.inputs.map(\.uid) == inputUIDs else { throw MicrophoneCaptureError.routeChanged }
        #endif
        guard isCurrent(id) else { throw CancellationError() }
        pipeline?.enable()
    }

    private func teardownOnQueue() {
        pipeline?.stop()
        pipeline = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        #if os(macOS)
        if let deviceListener {
            var address = Self.inputDeviceAddress
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, deviceListener)
            self.deviceListener = nil
        }
        #endif
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        #if os(iOS)
        if let active { MobileAudioSession.shared.endCapture(active) }
        #endif
        active = nil
    }

    #if os(macOS)
    private static func verifiedFormat(_ engine: AVAudioEngine, device: AudioDeviceID) throws -> AVAudioFormat {
        let input = engine.inputNode
        var currentDevice = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard let unit = input.audioUnit, AudioUnitGetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &currentDevice, &size
        ) == noErr, currentDevice == device, try defaultInputDevice() == device
        else { throw MicrophoneCaptureError.routeChanged }
        // The output bus can still reflect the pre-call rate while a headset switches modes.
        return input.inputFormat(forBus: 0)
    }

    private static var inputDeviceAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func defaultInputDevice() throws -> AudioDeviceID {
        var address = inputDeviceAddress
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown
        else { throw MicrophoneCaptureError.unavailable }

        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
              let uid
        else { throw MicrophoneCaptureError.unavailable }
        guard (uid.takeRetainedValue() as String) != "xyz.pan1c.remote.microphone" else {
            throw MicrophoneCaptureError.virtualMicrophone
        }
        return device
    }
    #endif
}

#if os(macOS)
struct MacMicrophoneInput {
    let format: AVAudioFormat

    /// Starting I/O can finish a Bluetooth format change. Rebuild the tap and
    /// converter once on the same engine, only if the verified hardware changed format.
    init(readFormat: () throws -> AVAudioFormat, startTap: (AVAudioFormat) throws -> Void) throws {
        let initial = try readFormat()
        do {
            try startTap(initial)
            format = initial
        } catch let error as NSError where error.code == kAudioUnitErr_FormatNotSupported {
            let updated = try readFormat()
            guard updated != initial else { throw error }
            try startTap(updated)
            format = updated
        }
    }

    func isValid(isRunning: Bool, verifiedFormat: AVAudioFormat?) -> Bool {
        isRunning && verifiedFormat == format
    }
}
#endif

#if os(iOS)
/// Coordinates access to the app's shared audio session from the capture and playback engines.
public final class MobileAudioSession: @unchecked Sendable {
    public static let shared = MobileAudioSession()

    private let lock = NSLock()
    private let session = AVAudioSession.sharedInstance()
    private var playback: Set<UUID> = []
    private var capture: Set<UUID> = []

    private init() {}

    public func beginPlayback(_ id: UUID) throws {
        try lock.withLock {
            try activate(capturing: !capture.isEmpty)
            playback.insert(id)
        }
    }

    public func endPlayback(_ id: UUID) {
        lock.withLock {
            if playback.remove(id) != nil, playback.isEmpty, capture.isEmpty { deactivate() }
        }
    }

    fileprivate func beginCapture(_ id: UUID) throws {
        try lock.withLock {
            do {
                try activate(capturing: true)
                capture.insert(id)
            } catch {
                if capture.isEmpty {
                    if playback.isEmpty { deactivate() } else { try? activate(capturing: false) }
                }
                throw error
            }
        }
    }

    fileprivate func endCapture(_ id: UUID) {
        lock.withLock {
            guard capture.remove(id) != nil, capture.isEmpty else { return }
            if playback.isEmpty { deactivate() } else { try? activate(capturing: false) }
        }
    }

    private func activate(capturing: Bool) throws {
        let category: AVAudioSession.Category = capturing ? .playAndRecord : .playback
        let options: AVAudioSession.CategoryOptions = capturing
            ? [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
            : []
        // An output engine rebuild must preserve any active voice processor's route and mode.
        if capture.isEmpty || session.category != category {
            if session.category != category || session.categoryOptions != options || session.mode != .default {
                try session.setCategory(category, mode: .default, options: options)
            }
            if #available(iOS 18.2, *), capturing, session.isEchoCancelledInputAvailable {
                try? session.setPrefersEchoCancelledInput(true)
            }
        }
        if session.preferredIOBufferDuration != 0.0053 {
            try? session.setPreferredIOBufferDuration(0.0053)
        }
        try session.setActive(true)
    }

    private func deactivate() {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
}
#endif

/// The input tap copies to preallocated slots and signals one coalescing worker.
/// A slot stays occupied until conversion completes, which also bounds callback backlog.
private final class MicrophonePipeline: @unchecked Sendable {
    private let capacity: AVAudioFrameCount
    private let slots: [AVAudioPCMBuffer]
    private let source: DispatchSourceUserDataAdd
    private let converter: MicrophonePCMConverter
    private let onPCM: ([Float]) -> Void
    private let onFailure: (Error) -> Void
    private var lock = os_unfair_lock_s()
    private var enabled = false
    private var nextRead = 0
    private var count = 0

    init(nativeFormat: AVAudioFormat, onPCM: @escaping ([Float]) -> Void, onFailure: @escaping (Error) -> Void) throws {
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: nativeFormat.sampleRate,
            channels: min(nativeFormat.channelCount, 2)
        ) else { throw MicrophoneCaptureError.unavailable }
        // The tap's requested size is a hint. Leave space for batched delivery
        // on devices with high native sample rates.
        let capacity = max(8192, AVAudioFrameCount(ceil(nativeFormat.sampleRate * 0.1)) + 512)
        var slots = [AVAudioPCMBuffer]()
        for _ in 0..<4 {
            guard let slot = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
                throw MicrophoneCaptureError.unavailable
            }
            slots.append(slot)
        }
        self.capacity = capacity
        self.slots = slots
        converter = try MicrophonePCMConverter(inputFormat: format, capacity: capacity)
        self.onPCM = onPCM
        self.onFailure = onFailure
        source = DispatchSource.makeUserDataAddSource(queue: DispatchQueue(
            label: "xyz.pan1c.remote.microphone.pcm", qos: .userInitiated
        ))
        source.setEventHandler { [weak self] in self?.drain() }
        source.activate()
    }

    func enable() {
        os_unfair_lock_lock(&lock)
        enabled = true
        os_unfair_lock_unlock(&lock)
    }

    func stop() {
        os_unfair_lock_lock(&lock)
        enabled = false
        os_unfair_lock_unlock(&lock)
        source.cancel()
    }

    func receive(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength != 0, buffer.frameLength <= capacity,
              let input = buffer.floatChannelData, os_unfair_lock_trylock(&lock)
        else { return }
        guard enabled, count < slots.count else {
            os_unfair_lock_unlock(&lock)
            return
        }
        let slot = slots[(nextRead + count) % slots.count]
        guard buffer.format.sampleRate == slot.format.sampleRate,
              buffer.format.channelCount >= slot.format.channelCount
        else {
            os_unfair_lock_unlock(&lock)
            return
        }
        slot.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let stride = buffer.stride
        let output = slot.floatChannelData!
        for channel in 0..<Int(slot.format.channelCount) {
            if stride == 1 {
                output[channel].update(from: input[channel], count: frames)
            } else {
                for frame in 0..<frames { output[channel][frame] = input[channel][frame * stride] }
            }
        }
        count += 1
        os_unfair_lock_unlock(&lock)
        source.add(data: 1)
    }

    private func drain() {
        while let buffer = pendingBuffer() {
            do {
                try converter.consume(buffer, onPCM: onPCM)
            } catch {
                stop()
                onFailure(error)
                return
            }
            os_unfair_lock_lock(&lock)
            nextRead = (nextRead + 1) % slots.count
            count -= 1
            os_unfair_lock_unlock(&lock)
        }
    }

    private func pendingBuffer() -> AVAudioPCMBuffer? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return enabled && count > 0 ? slots[nextRead] : nil
    }
}

/// Stateful sample-rate conversion and encoder packetization, used only on the PCM worker.
final class MicrophonePCMConverter {
    private let converter: AVAudioConverter?
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private var chunk = [Float](repeating: 0, count: AudioToolboxEncoder.framesPerPacket * 2)
    private var framesInChunk = 0

    init(inputFormat: AVAudioFormat, capacity: AVAudioFrameCount) throws {
        guard let outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: AudioToolboxEncoder.sampleRate,
            channels: inputFormat.channelCount
        ), let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: capacity),
           let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        else { throw MicrophoneCaptureError.conversionFailed }
        self.input = input
        self.output = output
        if inputFormat.sampleRate == outputFormat.sampleRate {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw MicrophoneCaptureError.conversionFailed
            }
            converter.primeMethod = .none
            self.converter = converter
        }
    }

    func consume(_ buffer: AVAudioPCMBuffer, onPCM: ([Float]) -> Void) throws {
        guard let converter else {
            packetize(buffer, onPCM: onPCM)
            return
        }
        var offset = 0
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, inputStatus in
                let frames = min(Int(requested), Int(buffer.frameLength) - offset, Int(self.input.frameCapacity))
                guard frames > 0 else {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                self.input.frameLength = AVAudioFrameCount(frames)
                let source = buffer.floatChannelData!
                let dest = self.input.floatChannelData!
                for channel in 0..<Int(buffer.format.channelCount) {
                    dest[channel].update(from: source[channel].advanced(by: offset), count: frames)
                }
                offset += frames
                inputStatus.pointee = .haveData
                return self.input
            }
            if status == .error { throw error ?? MicrophoneCaptureError.conversionFailed }
            packetize(output, onPCM: onPCM)
            if status != .haveData || output.frameLength == 0 { return }
        }
    }

    private func packetize(_ buffer: AVAudioPCMBuffer, onPCM: ([Float]) -> Void) {
        let channels = buffer.floatChannelData!
        let left = channels[0]
        let right = channels[buffer.format.channelCount == 1 ? 0 : 1]
        for frame in 0..<Int(buffer.frameLength) {
            chunk[framesInChunk * 2] = left[frame]
            chunk[framesInChunk * 2 + 1] = right[frame]
            framesInChunk += 1
            if framesInChunk == AudioToolboxEncoder.framesPerPacket {
                onPCM(chunk)
                framesInChunk = 0
            }
        }
    }
}
