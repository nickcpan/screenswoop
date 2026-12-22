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

public struct MicrophoneDevice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
}

/// Captures the selected local input only after an explicit start.
public final class MicrophoneCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "xyz.pan1c.remote.microphone.control", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private let requestLock = NSLock()
    private let permission: @Sendable () async -> Bool
    private var request: UUID?
    private var route: UUID?
    private var routeMuted = false

    // Owned by the control queue.
    private var active: UUID?
    private var pipeline: MicrophonePipeline?
    private var observers: [NSObjectProtocol] = []
    private var preferredDeviceID: String?
    private var rebuildRoute: ((String?) throws -> Void)?
    #if os(macOS)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var session: AVCaptureSession?
    private var samples: MacMicrophoneSamples?
    #else
    private var engine: AVAudioEngine?
    #endif

    static func availableDevices() -> [MicrophoneDevice] {
        #if os(macOS)
        return AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
            .devices.filter { $0.isConnected && !isLoopback($0.uniqueID) }
            .map { MicrophoneDevice(id: $0.uniqueID, name: $0.localizedName) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        #else
        return MobileAudioSession.shared.availableCaptureDevices()
        #endif
    }

    convenience init(deviceID: String?) {
        self.init()
        preferredDeviceID = deviceID
    }

    func selectDevice(id: String?) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard self.preferredDeviceID != id else { return }
                    #if os(macOS)
                    if id == nil, self.active != nil {
                        _ = try Self.inputDevice(Self.defaultInputDevice())
                    } else {
                        try Self.validateSelection(id)
                    }
                    #else
                    if let id, let active = self.active {
                        try MobileAudioSession.shared.validateCaptureDevice(id, capture: active)
                    }
                    #endif
                    if let rebuildRoute = self.rebuildRoute {
                        try rebuildRoute(id)
                    } else {
                        self.preferredDeviceID = id
                    }
                })
            }
        }
    }

    public convenience init() {
        self.init(permission: { await Self.requestPermission() })
    }

    init(permission: @escaping @Sendable () async -> Bool) {
        self.permission = permission
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    func authorize() async throws {
        try Task.checkCancellation()
        let granted = await permission()
        try Task.checkCancellation()
        guard granted else { throw MicrophoneCaptureError.permissionDenied }
    }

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
                try await authorize()
                guard isCurrent(id) else { throw CancellationError() }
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

    private func isCurrent(_ id: UUID, route: UUID) -> Bool {
        requestLock.withLock { request == id && self.route == route }
    }

    private func canDeliver(_ id: UUID, route: UUID) -> Bool {
        requestLock.withLock { request == id && self.route == route && !routeMuted }
    }

    private func muteRoute(_ id: UUID, route: UUID) {
        requestLock.withLock {
            if request == id, self.route == route { routeMuted = true }
        }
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
        onFailure: @escaping @Sendable (Error) -> Void,
        preserveAudioSession: Bool = false,
        allowsLateDefaultRouteChange: Bool = false
    ) throws {
        guard isCurrent(id) else { throw CancellationError() }
        teardownOnQueue(preserveAudioSession: preserveAudioSession)
        active = id
        let route = UUID()
        requestLock.withLock {
            self.route = route
            routeMuted = false
        }

        let reportFailure: @Sendable (Error) -> Void = { [weak self] error in
            guard let self else { return }
            self.queue.async {
                guard self.isCurrent(id, route: route) else { return }
                self.failOnQueue(id, error: error, onFailure: onFailure)
            }
        }

        rebuildRoute = { [weak self] selectedID in
            guard let self, self.isCurrent(id) else { throw CancellationError() }
            let previousID = self.preferredDeviceID
            let clearsPreference = previousID != nil && selectedID == nil
            self.preferredDeviceID = selectedID
            do {
                do {
                    try self.startOnQueue(
                        id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true,
                        allowsLateDefaultRouteChange: clearsPreference
                    )
                } catch MicrophoneCaptureError.routeChanged where clearsPreference {
                    try self.startOnQueue(
                        id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true,
                        allowsLateDefaultRouteChange: true
                    )
                }
            } catch let switchError {
                self.preferredDeviceID = previousID
                if selectedID == previousID {
                    self.failOnQueue(id, error: switchError, onFailure: onFailure)
                } else {
                    do {
                        try self.startOnQueue(
                            id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true,
                            allowsLateDefaultRouteChange: selectedID != nil && previousID == nil
                        )
                    } catch {
                        self.failOnQueue(id, error: error, onFailure: onFailure)
                    }
                }
                throw switchError
            }
        }

        let center = NotificationCenter.default
        #if os(macOS)
        // Pin a capture session to the selected device. Installing an engine tap
        // with a stale format during a headset switch can raise an NSException.
        let preferredDeviceID = self.preferredDeviceID
        let device = try preferredDeviceID ?? Self.defaultInputDevice()
        let microphone = try Self.inputDevice(device)
        let input = try AVCaptureDeviceInput(device: microphone)
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input) else { throw MicrophoneCaptureError.unavailable }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw MicrophoneCaptureError.unavailable }
        session.addOutput(output)
        guard output.connection(with: .audio) != nil else { throw MicrophoneCaptureError.unavailable }

        // Request a stable delivery format without setting the hardware sample rate.
        let format = MacMicrophoneSamples.format
        output.audioSettings = format.settings
        self.session = session
        let reportRouteLoss: @Sendable (MicrophoneCaptureError) -> Void = { [weak self] error in
            guard preferredDeviceID == nil, let self else {
                reportFailure(error)
                return
            }
            // Core Audio may publish the replacement default just after AVFoundation
            // reports the old route lost. Give the default-device listener that window.
            self.muteRoute(id, route: route)
            self.queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                guard self.isCurrent(id, route: route) else { return }
                if (try? Self.defaultInputDevice()) != device {
                    try? self.rebuildRoute?(nil)
                } else {
                    reportFailure(error)
                }
            }
        }
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: microphone, queue: nil) { _ in
            reportRouteLoss(.routeChanged)
        })
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            observers.append(center.addObserver(forName: name, object: session, queue: nil) { _ in
                reportRouteLoss(.interrupted)
            })
        }
        if preferredDeviceID == nil {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.isCurrent(id, route: route),
                      (try? Self.defaultInputDevice()) != device else { return }
                try? self.rebuildRoute?(nil)
            }
            var address = Self.inputDeviceAddress
            guard AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener) == noErr
            else { throw MicrophoneCaptureError.unavailable }
            deviceListener = listener
        }
        #else
        let coordinator = MobileAudioSession.shared
        if !preserveAudioSession { try coordinator.beginCapture(id) }
        let session = AVAudioSession.sharedInstance()
        let preferredDeviceID = self.preferredDeviceID
        try coordinator.setCaptureDevice(preferredDeviceID, capture: id)
        var currentInputs = session.currentRoute.inputs.map(\.uid)
        if preferredDeviceID != nil || allowsLateDefaultRouteChange {
            // Preferred input changes can take time to become the active route.
            let deadline = ContinuousClock.now + .milliseconds(500)
            while preferredDeviceID.map({ !currentInputs.contains($0) }) ?? currentInputs.isEmpty {
                guard isCurrent(id, route: route) else { throw CancellationError() }
                guard ContinuousClock.now < deadline else { throw MicrophoneCaptureError.routeChanged }
                Thread.sleep(forTimeInterval: 0.02)
                currentInputs = session.currentRoute.inputs.map(\.uid)
            }
        }
        let inputUIDs = currentInputs
        guard !inputUIDs.isEmpty else { throw MicrophoneCaptureError.unavailable }

        let engine = AVAudioEngine()
        let input = engine.inputNode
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
        let lateRouteDeadline = ContinuousClock.now + .seconds(1)
        let reportRouteChange: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.muteRoute(id, route: route)
            guard allowsLateDefaultRouteChange, ContinuousClock.now < lateRouteDeadline else {
                reportFailure(MicrophoneCaptureError.routeChanged)
                return
            }
            // Clearing the preferred input can publish the default route after
            // the first engine has already opened.
            self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) {
                guard self.isCurrent(id, route: route) else { return }
                try? self.rebuildRoute?(nil)
            }
        }
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            reportRouteChange()
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                reportFailure(MicrophoneCaptureError.interrupted)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { _ in
            if session.currentRoute.inputs.map(\.uid) != inputUIDs {
                reportRouteChange()
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
            reportFailure(MicrophoneCaptureError.interrupted)
        })
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, (8_000...384_000).contains(format.sampleRate),
              format.commonFormat == .pcmFormatFloat32 else { throw MicrophoneCaptureError.unavailable }
        #endif

        guard isCurrent(id) else { throw CancellationError() }
        let pipeline = try MicrophonePipeline(
            nativeFormat: format,
            onPCM: { [weak self] samples in
                guard self?.canDeliver(id, route: route) == true else { return }
                #if os(iOS)
                if let preferredDeviceID, !session.currentRoute.inputs.contains(where: { $0.uid == preferredDeviceID }) {
                    return
                }
                #endif
                onPCM(samples)
            },
            onFailure: reportFailure
        )
        self.pipeline = pipeline
        #if os(macOS)
        let samples = try MacMicrophoneSamples(receive: pipeline.receive, onFailure: reportFailure)
        self.samples = samples
        output.setSampleBufferDelegate(samples, queue: samples.queue)
        guard try preferredDeviceID != nil || Self.defaultInputDevice() == device else { throw MicrophoneCaptureError.routeChanged }
        session.startRunning()
        guard session.isRunning, microphone.isConnected, try preferredDeviceID != nil || Self.defaultInputDevice() == device
        else { throw MicrophoneCaptureError.routeChanged }
        #else
        input.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in
            pipeline.receive(buffer)
        }
        self.engine = engine
        try engine.start()
        guard session.currentRoute.inputs.map(\.uid) == inputUIDs else { throw MicrophoneCaptureError.routeChanged }
        #endif
        guard isCurrent(id) else { throw CancellationError() }
        pipeline.enable()
    }

    private func failOnQueue(_ id: UUID, error: Error, onFailure: @Sendable (Error) -> Void) {
        teardownOnQueue()
        // If stop won the race, suppress this notification.
        let notify = requestLock.withLock {
            guard request == id else { return false }
            request = nil
            return true
        }
        if notify { onFailure(error) }
    }

    private func teardownOnQueue(preserveAudioSession: Bool = false) {
        requestLock.withLock { route = nil }
        rebuildRoute = nil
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
        if let session {
            (session.outputs.first as? AVCaptureAudioDataOutput)?.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
            self.session = nil
        }
        samples = nil
        #else
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
        }
        if !preserveAudioSession, let active { MobileAudioSession.shared.endCapture(active) }
        #endif
        active = nil
    }

    #if os(macOS)
    private static var inputDeviceAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func defaultInputDevice() throws -> String {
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
        let identifier = uid.takeRetainedValue() as String
        guard !isLoopback(identifier) else {
            throw MicrophoneCaptureError.virtualMicrophone
        }
        return identifier
    }

    static func validateSelection(_ id: String?) throws {
        if let id { _ = try inputDevice(id) }
    }

    private static func inputDevice(_ id: String) throws -> AVCaptureDevice {
        guard !isLoopback(id) else { throw MicrophoneCaptureError.virtualMicrophone }
        guard let device = AVCaptureDevice(uniqueID: id), device.isConnected, device.hasMediaType(.audio)
        else { throw MicrophoneCaptureError.unavailable }
        return device
    }

    private static func isLoopback(_ id: String) -> Bool {
        id == "xyz.pan1c.remote.microphone"
    }
    #endif
}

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
            if session.preferredInput != nil { try? session.setPreferredInput(nil) }
            if playback.isEmpty { deactivate() } else { try? activate(capturing: false) }
        }
    }

    fileprivate func availableCaptureDevices() -> [MicrophoneDevice] {
        lock.withLock {
            guard !capture.isEmpty else { return [] }
            return (session.availableInputs ?? []).map { MicrophoneDevice(id: $0.uid, name: $0.portName) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    fileprivate func validateCaptureDevice(_ uid: String, capture id: UUID) throws {
        try lock.withLock {
            guard capture == [id], session.availableInputs?.contains(where: { $0.uid == uid }) == true
            else { throw MicrophoneCaptureError.unavailable }
        }
    }

    fileprivate func setCaptureDevice(_ uid: String?, capture id: UUID) throws {
        try lock.withLock {
            if let uid {
                guard capture == [id], let port = session.availableInputs?.first(where: { $0.uid == uid })
                else { throw MicrophoneCaptureError.unavailable }
                if session.preferredInput?.uid != uid { try session.setPreferredInput(port) }
            } else if capture == [id], session.preferredInput != nil {
                try session.setPreferredInput(nil)
            }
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

/// The input callback copies to preallocated slots and signals one coalescing worker.
/// A slot stays occupied until conversion completes, which also bounds callback backlog.
final class MicrophonePipeline: @unchecked Sendable {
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
