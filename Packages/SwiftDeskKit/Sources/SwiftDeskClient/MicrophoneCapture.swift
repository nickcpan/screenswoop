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
    #if os(iOS)
    // Successive host demand intervals create new capture objects, but they
    // share the hardware. Start the next engine after disposing of the old one.
    private static let mobileControlQueue = DispatchQueue(label: "xyz.pan1c.remote.microphone.control", qos: .userInitiated)
    private static let logger = Logger(subsystem: "xyz.pan1c.remote", category: "microphone")
    #else
    private let queueKey = DispatchSpecificKey<Void>()
    #endif
    private let queue: DispatchQueue
    private let requestLock = NSLock()
    private let permission: @Sendable () async -> Bool
    private var request: UUID?
    private var route: UUID?
    private var routeMuted = false
    #if os(iOS)
    private var mobileRouteRevision: UInt64 = 0
    private var mobileInterrupted = false
    #endif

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
    private var sessionObservers: [NSObjectProtocol] = []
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

    init(controlQueue: DispatchQueue? = nil, permission: @escaping @Sendable () async -> Bool) {
        self.permission = permission
        #if os(iOS)
        queue = controlQueue ?? Self.mobileControlQueue
        #else
        queue = controlQueue ?? DispatchQueue(label: "xyz.pan1c.remote.microphone.control", qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: ())
        #endif
    }

    deinit {
        #if os(iOS)
        // There can be no callback holding self once deinit starts. Move the
        // remaining resources to the worker without retaining a deinitializing object.
        let engine = engine
        let observers = observers + sessionObservers
        let active = active
        let pipeline = pipeline
        guard active != nil else { return }
        queue.async {
            pipeline?.stop()
            Self.teardownMobileCapture(engine: engine, observers: observers, ending: active)
        }
        #else
        stop()
        #endif
    }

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
                                #if os(iOS)
                                try self.startMobileRoute(id, onPCM: onPCM, onFailure: onFailure)
                                #else
                                try self.startOnQueue(id, onPCM: onPCM, onFailure: onFailure)
                                #endif
                            } catch {
                                if self.active == id { self.teardownOnQueue() }
                                #if os(iOS)
                                if !(error is CancellationError) {
                                    Self.logger.error("Microphone startup failed (\((error as NSError).code, privacy: .public))")
                                }
                                #endif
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
            #if os(iOS)
            mobileInterrupted = false
            #endif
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
        requestLock.withLock {
            #if os(iOS)
            guard !mobileInterrupted else { return false }
            #endif
            return request == id && self.route == route && !routeMuted
        }
    }

    private func muteRoute(_ id: UUID, route: UUID) {
        requestLock.withLock {
            if request == id, self.route == route { routeMuted = true }
        }
    }

    private func cancel(_ id: UUID) {
        #if os(iOS)
        requestLock.withLock {
            guard request == id else { return }
            request = nil
            queue.async {
                if self.active == id { self.teardownOnQueue() }
            }
        }
        #else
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
        #endif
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

    #if os(iOS)
    private func startMobileRoute(
        _ id: UUID,
        onPCM: @escaping @Sendable ([Float]) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void,
        preserveAudioSession: Bool = false
    ) throws {
        do {
            try startOnQueue(id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: preserveAudioSession)
        } catch MicrophoneCaptureError.routeChanged where preferredDeviceID == nil {
            // The system can change its default again while starting the engine.
            // Make one attempt with its new route under the same sharing grant.
            try startOnQueue(id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true)
        }
    }
    #endif

    private func startOnQueue(
        _ id: UUID,
        onPCM: @escaping @Sendable ([Float]) -> Void,
        onFailure: @escaping @Sendable (Error) -> Void,
        preserveAudioSession: Bool = false
    ) throws {
        guard isCurrent(id) else { throw CancellationError() }
        teardownOnQueue(preserveAudioSession: preserveAudioSession)
        active = id
        let route = UUID()
        requestLock.withLock {
            self.route = route
            routeMuted = false
            #if os(iOS)
            mobileRouteRevision = 0
            #endif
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
            self.preferredDeviceID = selectedID
            let reopen = {
                #if os(iOS)
                try self.startMobileRoute(id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true)
                #else
                try self.startOnQueue(id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true)
                #endif
            }
            do {
                #if os(macOS)
                do { try reopen() } catch MicrophoneCaptureError.routeChanged where previousID != nil && selectedID == nil {
                    try reopen()
                }
                #else
                try reopen()
                #endif
            } catch let switchError {
                self.preferredDeviceID = previousID
                if selectedID == previousID {
                    self.failOnQueue(id, error: switchError, onFailure: onFailure)
                } else {
                    do {
                        try reopen()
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
        let session = AVAudioSession.sharedInstance()
        if !preserveAudioSession {
            observeMobileInterruptions(session: session, capture: id, onFailure: onFailure)
            try coordinator.beginCapture(id)
        }
        guard isCurrent(id) else { throw CancellationError() }
        let preferredDeviceID = self.preferredDeviceID
        try coordinator.setCaptureDevice(preferredDeviceID, capture: id)
        var currentRoute = session.currentRoute
        // Route publication may lag activation or a change in preferred input.
        let deadline = ContinuousClock.now + .milliseconds(500)
        while preferredDeviceID.map({ id in !currentRoute.inputs.contains(where: { $0.uid == id }) })
                ?? currentRoute.inputs.isEmpty {
            guard isCurrent(id, route: route) else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw MicrophoneCaptureError.routeChanged }
            Thread.sleep(forTimeInterval: 0.02)
            currentRoute = session.currentRoute
        }
        let captureRoute = MobileMicrophoneRoute(currentRoute)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        // On speakerphone prevent remote playback bleeding back into voice input.
        // Keep headset routes intact. Some newer phones provide this in default mode.
        let speaker = currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        var needsProcessing = speaker && currentRoute.inputs.contains { $0.portType == .builtInMic }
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
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, (8_000...384_000).contains(format.sampleRate),
              format.commonFormat == .pcmFormatFloat32 else { throw MicrophoneCaptureError.unavailable }
        let reportRouteChange: @Sendable () -> Void = { [weak self, weak engine] in
            guard let self, let revision = self.requestLock.withLock({ () -> UInt64? in
                guard self.request == id, self.route == route else { return nil }
                self.routeMuted = true
                self.mobileRouteRevision &+= 1
                return self.mobileRouteRevision
            }) else { return }
            // Check a pinned input promptly, off the notification thread. A
            // delayed notification may describe the switch *to* this input.
            if let preferredDeviceID {
                self.queue.async { [weak self] in
                    guard let self, self.isCurrent(id, route: route),
                          !session.currentRoute.inputs.contains(where: { $0.uid == preferredDeviceID }) else { return }
                    self.failOnQueue(id, error: MicrophoneCaptureError.routeChanged, onFailure: onFailure)
                }
            }
            // Notification callbacks can run inside an AVAudioSession or engine
            // operation. Inspect the resulting route only after it settles.
            self.queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self, weak engine] in
                guard let self, let engine else { return }
                guard self.requestLock.withLock({
                    self.request == id && self.route == route && self.mobileRouteRevision == revision
                }) else { return }
                coordinator.refreshCaptureDevices(id)
                let updatedRoute = MobileMicrophoneRoute(session.currentRoute)
                let usableEngine = engine.isRunning && engine.inputNode.outputFormat(forBus: 0) == format
                switch captureRoute.action(for: updatedRoute, engineUsable: usableEngine, pinned: preferredDeviceID != nil) {
                case .keep:
                    self.pipeline?.discardBufferedAudio { [weak self] in
                        guard let self else { return }
                        self.requestLock.withLock {
                            if self.request == id, self.route == route, self.mobileRouteRevision == revision {
                                self.routeMuted = false
                            }
                        }
                    }
                case .stop:
                    Self.logger.notice("Pinned microphone route changed")
                    self.failOnQueue(id, error: MicrophoneCaptureError.routeChanged, onFailure: onFailure)
                case .reopen:
                    Self.logger.notice("Reopening the system microphone route")
                    do {
                        try self.startMobileRoute(
                            id, onPCM: onPCM, onFailure: onFailure, preserveAudioSession: true
                        )
                    } catch is CancellationError {
                        // Discarded when the sharing request ends.
                    } catch {
                        self.failOnQueue(id, error: error, onFailure: onFailure)
                    }
                }
            }
        }
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            reportRouteChange()
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { _ in
            reportRouteChange()
        })
        #endif

        guard isCurrent(id) else { throw CancellationError() }
        let pipeline = try MicrophonePipeline(
            nativeFormat: format,
            onPCM: { [weak self] samples in
                guard self?.canDeliver(id, route: route) == true else { return }
                #if os(iOS)
                if let preferredDeviceID, !session.currentRoute.inputs.contains(where: { $0.uid == preferredDeviceID }) {
                    self?.muteRoute(id, route: route)
                    reportFailure(MicrophoneCaptureError.routeChanged)
                    return
                }
                guard self?.canDeliver(id, route: route) == true else { return }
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
        guard MobileMicrophoneRoute(session.currentRoute) == captureRoute else { throw MicrophoneCaptureError.routeChanged }
        input.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in
            pipeline.receive(buffer)
        }
        self.engine = engine
        try engine.start()
        guard MobileMicrophoneRoute(session.currentRoute) == captureRoute else { throw MicrophoneCaptureError.routeChanged }
        coordinator.refreshCaptureDevices(id)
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
        if notify {
            #if os(iOS)
            Self.logger.error("Microphone capture failed (\((error as NSError).code, privacy: .public))")
            #endif
            onFailure(error)
        }
    }

    private func teardownOnQueue(preserveAudioSession: Bool = false) {
        requestLock.withLock { route = nil }
        rebuildRoute = nil
        pipeline?.stop()
        pipeline = nil
        #if os(macOS)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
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
        let removedObservers = preserveAudioSession ? observers : observers + sessionObservers
        Self.teardownMobileCapture(engine: engine, observers: removedObservers, ending: preserveAudioSession ? nil : active)
        if !preserveAudioSession { sessionObservers.removeAll() }
        observers.removeAll()
        engine = nil
        #endif
        active = nil
    }

    #if os(iOS)
    private func observeMobileInterruptions(
        session: AVAudioSession, capture id: UUID, onFailure: @escaping @Sendable (Error) -> Void
    ) {
        // Keep these observers for the whole capture request, including when
        // the old engine is being replaced by a new route.
        let reportInterruption: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.requestLock.withLock {
                guard self.request == id, !self.mobileInterrupted else { return }
                self.mobileInterrupted = true
                self.queue.async {
                    guard self.isCurrent(id) else { return }
                    self.failOnQueue(id, error: MicrophoneCaptureError.interrupted, onFailure: onFailure)
                }
            }
        }
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { note in
            if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                reportInterruption()
            }
        })
        sessionObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { _ in
            reportInterruption()
        })
    }

    private static func teardownMobileCapture(
        engine: AVAudioEngine?, observers: [NSObjectProtocol], ending capture: UUID?
    ) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        if let capture { MobileAudioSession.shared.endCapture(capture) }
    }
    #endif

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
struct MobileMicrophoneRoute: Equatable {
    enum Action: Equatable {
        case keep, stop, reopen
    }

    let inputs: [String]
    let outputs: [String]

    init(inputs: [String], outputs: [String]) {
        self.inputs = inputs
        self.outputs = outputs
    }

    fileprivate init(_ route: AVAudioSessionRouteDescription) {
        self.init(inputs: route.inputs.map(\.uid), outputs: route.outputs.map(\.uid))
    }

    func action(for current: Self, engineUsable: Bool, pinned: Bool) -> Action {
        if pinned {
            return inputs == current.inputs && engineUsable ? .keep : .stop
        }
        return self == current && engineUsable ? .keep : .reopen
    }
}

/// Coordinates access to the app's shared audio session from the capture and playback engines.
public final class MobileAudioSession: @unchecked Sendable {
    public static let shared = MobileAudioSession()

    private let lock = NSLock()
    private lazy var session = AVAudioSession.sharedInstance()
    // The UI can read a snapshot even while an audio worker holds the session
    // lock across a hardware or route transition.
    private let devicesLock = NSLock()
    private var captureDevices: [MicrophoneDevice] = []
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
            guard capture.isEmpty else { throw MicrophoneCaptureError.alreadyRunning }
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
            devicesLock.withLock { captureDevices = [] }
            if session.preferredInput != nil { try? session.setPreferredInput(nil) }
            if playback.isEmpty { deactivate() } else { try? activate(capturing: false) }
        }
    }

    fileprivate func availableCaptureDevices() -> [MicrophoneDevice] {
        devicesLock.withLock { captureDevices }
    }

    fileprivate func refreshCaptureDevices(_ id: UUID) {
        lock.withLock {
            guard capture == [id] else { return }
            let devices = (session.availableInputs ?? []).map { MicrophoneDevice(id: $0.uid, name: $0.portName) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            devicesLock.withLock { captureDevices = devices }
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
    #if os(iOS)
    private let worker: DispatchQueue
    #endif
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
        let queue = DispatchQueue(label: "xyz.pan1c.remote.microphone.pcm", qos: .userInitiated)
        #if os(iOS)
        worker = queue
        #endif
        source = DispatchSource.makeUserDataAddSource(queue: queue)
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

    #if os(iOS)
    /// Delivery is muted until this barrier has passed the in-flight conversion.
    /// Discard both pending tap buffers and any partial encoder packet.
    func discardBufferedAudio(then resume: @escaping @Sendable () -> Void) {
        worker.async { [weak self] in
            guard let self else { return }
            self.converter.reset()
            os_unfair_lock_lock(&self.lock)
            self.count = 0
            os_unfair_lock_unlock(&self.lock)
            resume()
        }
    }
    #endif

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

    #if os(iOS)
    func reset() {
        converter?.reset()
        framesInChunk = 0
    }
    #endif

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
