// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Combine
import CoreGraphics
import CoreVideo
import Network
import OSLog
import SwiftDeskClient
import SwiftDeskCore
import UIKit
import VideoToolbox

private let displayLogger = Logger(subsystem: "xyz.pan1c.remote", category: "display")

enum SessionMediaSharingState: String {
    case off = "description"
    case authorizing = "starting"
    case waiting
    case capturing = "live"

    var isEnabled: Bool { self != .off }
    var isCapturing: Bool { self == .capturing }

    func statusKey(for device: String) -> String {
        "\(device).\(rawValue)"
    }

    func controlSymbol(_ base: String) -> String {
        switch self {
        case .off: "\(base).slash"
        case .authorizing, .waiting: base
        case .capturing: "\(base).fill"
        }
    }

    func controlActionKey(for device: String, shareKey: String) -> String {
        switch self {
        case .off: shareKey
        case .authorizing: "\(device).cancel"
        case .waiting, .capturing: "\(device).stop"
        }
    }

    func controlStatusKey(for device: String) -> String {
        self == .off ? "\(device).off" : statusKey(for: device)
    }
}

struct RemoteDisplay: Decodable, Identifiable, Equatable {
    let displayID: UInt32
    var id: Int32 { Int32(bitPattern: displayID) }
    let isPrimary: Bool
    let isVirtual: Bool
    let name: String
    let width: Int
    let height: Int
    let scale: Double?

    var title: String { isPrimary && !isVirtual ? String(localized: "Main Physical Display") : name }
    var isRetina: Bool { (scale ?? 1) > 1.5 }
    var logicalSize: CGSize {
        let factor = max(1, scale ?? 1)
        return CGSize(
            width: (Double(width) / factor).rounded(),
            height: (Double(height) / factor).rounded()
        )
    }
}

struct RemoteDisplayLayout: Equatable {
    var displays: [RemoteDisplay] = []
    var current: Int32 = 0
    var revision: UInt64 = 0
    var virtualDisplay = ""
    var locked = false
    var deferred = false

    var isFitted: Bool {
        activeDisplay?.isVirtual == true
    }

    var activeDisplay: RemoteDisplay? {
        displays.first { $0.id == current }
    }

    var physicalDisplays: [RemoteDisplay] {
        displays.filter { !$0.isVirtual }
    }
}

struct RemoteFocusRect: Decodable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

struct RemoteFocus {
    let request: UInt64
    let display: Int32
    let field: CGRect?
    let caret: CGRect?
    let secure: Bool
}

struct MobileFrame {
    let image: CGImage
    let desktopSize: CGSize
    let origin: CGPoint
    let display: Int32
    let displayRevision: UInt64

    init?(decoded: DecodedVideoFrame, display: Int32, displayRevision: UInt64) {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(decoded.pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let cgImage else { return nil }
        self.init(image: cgImage, desktopSize: CGSize(width: decoded.width, height: decoded.height),
                  display: display, displayRevision: displayRevision)
    }

    init(image: CGImage, desktopSize: CGSize, display: Int32, displayRevision: UInt64) {
        self.image = image
        self.desktopSize = desktopSize
        self.origin = .zero
        self.display = display
        self.displayRevision = displayRevision
    }
}

/// Maintains one frame in flight to the main thread so UIKit never queues stale frames.
private final class MobileFrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: MobileFrame?
    private var scheduled = false
    private let deliver: @MainActor (MobileFrame) -> Void

    init(deliver: @escaping @MainActor (MobileFrame) -> Void) {
        self.deliver = deliver
    }

    func push(_ frame: MobileFrame) {
        let shouldDispatch: Bool = lock.withLock {
            latest = frame
            if scheduled { return false }
            scheduled = true
            return true
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async { [self] in
            let next: MobileFrame? = lock.withLock {
                let f = latest
                latest = nil
                scheduled = false
                return f
            }
            if let next {
                deliver(next)
            }
        }
    }
}

@MainActor
final class MobileSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, authenticating, verification, awaitingFrame, viewing
        case suspended, reconnecting, reconnectFailed(String)
        case failed(MobileSessionError)
    }

    enum DisplayChange: Equatable {
        case idle, waiting, failed(String)
    }

    enum DisplayAction: Equatable {
        case fit(CGSize), physical(RemoteDisplay?)
    }

    private struct ResumeContext {
        let address: String
        var password: String
        var expectedHostDeviceID: String?
        let clientID: String
        let server: MobileServerConfig
        let forceRelay: Bool
        var fps: Int32
        var quality: MobileImageQuality
        var audioEnabled: Bool
    }

    @Published private(set) var phase = Phase.idle
    private(set) var needsPasswordRetry = false
    @Published private(set) var name = ""
    @Published private(set) var inputAllowed = false
    @Published private(set) var audioAllowed = true
    @Published private(set) var cameraAllowed = false
    @Published private(set) var cameraSharing = SessionMediaSharingState.off
    @Published private(set) var cameraError: String?
    @Published private(set) var cameraID: String?
    @Published private(set) var cameraDevices: [CameraDevice] = []
    @Published private(set) var isFlippingCamera = false

    var canFlipCamera: Bool {
        cameraAllowed && phase == .viewing && cameraSharing != .authorizing && !isFlippingCamera
            && Self.otherCameraID(current: cameraID, devices: cameraDevices) != nil
    }

    var cameraPosition: CameraDevice.Position {
        cameraDevices.first { $0.id == cameraID }?.position
            ?? cameraDevices.first { $0.position == .front }?.position
            ?? cameraDevices.first?.position
            ?? .unspecified
    }

    static func otherCameraID(current: String?, devices: [CameraDevice]) -> String? {
        guard let front = devices.first(where: { $0.position == .front }),
              let back = devices.first(where: { $0.position == .back }) else { return nil }
        let currentPosition = devices.first { $0.id == current }?.position ?? .front
        return currentPosition == .back ? front.id : back.id
    }
    @Published private(set) var microphoneAllowed = false
    @Published private(set) var microphoneSharing = SessionMediaSharingState.off
    @Published private(set) var microphoneError: String?
    @Published private(set) var microphoneID: String?
    @Published private(set) var microphoneDevices: [MicrophoneDevice] = []
    @Published private(set) var isSelectingMicrophone = false
    @Published private(set) var audioEnabled = true
    @Published private(set) var supportsFocus = false
    @Published private(set) var displayLayout = RemoteDisplayLayout()
    @Published private(set) var displayChange = DisplayChange.idle
    @Published private(set) var verificationError: String?
    @Published private(set) var transport = String(localized: "QUIC (Direct)")
    @Published private(set) var secured = true
    @Published private(set) var liveFPS: Int = 0
    @Published private(set) var rttMs: Int?
    @Published private(set) var discoveredHosts: [DiscoveredHost] = []
    @Published private(set) var supportsAdaptiveDisplay = false
    @Published private(set) var fitAvailable = false
    @Published private(set) var supportsHiDPI = false
    @Published private(set) var supportsDisplaySwitching = true
    @Published private(set) var remoteHostEdition: HostEdition = .full
    private(set) var lastDisplayAction: DisplayAction?
    private(set) var latestFrame: MobileFrame?
    let frames = PassthroughSubject<MobileFrame, Never>()
    let focus = PassthroughSubject<RemoteFocus, Never>()

    private let identity: DeviceIdentity
    private let audioPlayer = MobileAudioPlayer()
    private var bonjourBrowser: BonjourHostBrowser?
    private var activeClient: SwiftDeskClient?
    private var microphoneStartTask: Task<Void, Never>?
    private var microphoneRequest: UUID?
    private var cameraStartTask: Task<Void, Never>?
    private var cameraRequest: UUID?
    private var connectTask: Task<Void, Never>?
    private var firstFrameTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var frameGate: MobileFrameGate?
    private var framesInSecond = 0

    private var generation = UUID()
    private var displayRequest: UInt64 = 0
    private var displayRequestStartedAt: ContinuousClock.Instant?
    private var displayTimeout: Task<Void, Never>?
    private var diagnosticLines: [String] = []
    private var resumeContext: ResumeContext?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var inBackground = false
    private var suspendedAt: Date?
    private var isResumingInPlace = false
    private var reconnectAttempt = 0
    private var reconnectRetryTask: Task<Void, Never>?

    private static let displayTimeoutDuration: Duration = .seconds(25)
    private static let maxDiagnosticLines = 120
    private static let autoReconnectWindow: TimeInterval = 30 * 60
    private static let transientRetryDelay: Duration = .milliseconds(1500)
    private static let maxAutoReconnectAttempts = 2

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let keyURL = appSupport.appendingPathComponent("mobile-identity.key")
        self.identity = (try? DeviceIdentity.loadOrCreate(at: keyURL)) ?? DeviceIdentity()

    }

    private var browserGeneration = UUID()

    func setLANDiscovery(_ enabled: Bool) {
        guard enabled != (bonjourBrowser != nil) else { return }
        let generation = UUID()
        browserGeneration = generation
        bonjourBrowser?.stop()
        bonjourBrowser = nil
        discoveredHosts = []
        guard enabled else { return }
        let browser = BonjourHostBrowser { [weak self] hosts in
            Task { @MainActor in
                guard self?.browserGeneration == generation else { return }
                self?.discoveredHosts = hosts
            }
        }
        browser.start()
        self.bonjourBrowser = browser
    }

    func discoveredHost(for address: String) -> DiscoveredHost? {
        let id = MobileTargetKind.normalize(address)
        return discoveredHosts.first { MobileTargetKind.normalize($0.deviceID) == id }
    }

    var showsDesktop: Bool {
        switch phase {
        case .awaitingFrame, .viewing, .suspended, .reconnecting, .reconnectFailed:
            return true
        case .idle, .connecting, .authenticating, .verification, .failed:
            return false
        }
    }
    var canReconnect: Bool { resumeContext != nil }
    var acceptingInput: Bool { phase == .viewing && inputAllowed }
    var canTargetDisplay: Bool {
        acceptingInput && displayChange != .waiting && latestFrame?.displayRevision == displayLayout.revision
    }

    func connect(
        address: String,
        password: String,
        clientID: String,
        server: MobileServerConfig = MobileServerConfig(),
        forceRelay: Bool = false,
        fps: Int32 = 60,
        quality: MobileImageQuality = .balanced,
        audioEnabled: Bool = true,
        onAuthenticated: ((String, ConnectionCredential?) -> Void)? = nil
    ) {
        close()
        diagnosticLines.removeAll()
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        name = trimmed
        audioAllowed = true
        self.audioEnabled = audioEnabled
        let ctx = ResumeContext(
            address: trimmed,
            password: password,
            clientID: clientID,
            server: server,
            forceRelay: forceRelay,
            fps: fps,
            quality: quality,
            audioEnabled: audioEnabled
        )
        resumeContext = ctx
        recordDiagnostic("connect address=\(name) fps=\(fps) quality=\(quality.title) audio=\(audioEnabled)")
        phase = .connecting
        startNativeSession(with: ctx, onAuthenticated: onAuthenticated)
    }

    func reconnectInPlace(manual: Bool = false) {
        guard let ctx = resumeContext else {
            phase = .reconnectFailed(String(localized: "Session timed out while ScreenSwoop was in the background."))
            return
        }
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        teardownActiveClient()
        displayTimeout?.cancel()
        displayRequest = 0
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        displayLayout = RemoteDisplayLayout()
        inputAllowed = false
        liveFPS = 0
        rttMs = nil
        verificationError = nil
        if manual { reconnectAttempt = 0 }
        reconnectAttempt += 1
        isResumingInPlace = true
        phase = .reconnecting
        recordDiagnostic("reconnectInPlace attempt=\(reconnectAttempt) manual=\(manual) address=\(ctx.address)")
        startNativeSession(with: ctx)
    }

    func handleDidEnterBackground() {
        inBackground = true
        stopCamera()
        stopMicrophone()
        guard activeClient != nil, showsDesktop || phase == .connecting || phase == .authenticating else { return }
        recordDiagnostic("app entered background; requesting keep-alive background task")
        beginKeepAliveBackgroundTask()
    }

    func handleDidBecomeActive() {
        inBackground = false
        audioPlayer.resumeAfterInterruption()
        endKeepAliveBackgroundTask()
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil

        switch phase {
        case .viewing, .awaitingFrame:
            guard activeClient != nil else {
                if resumeContext != nil { reconnectInPlace(manual: true) }
                return
            }
            recordDiagnostic("app returned to foreground; session stayed alive")
            if let frame = latestFrame {
                frames.send(frame)
            }
        case .suspended:
            let elapsed = suspendedAt.map { Date().timeIntervalSince($0) } ?? 0
            if resumeContext != nil, elapsed <= Self.autoReconnectWindow {
                recordDiagnostic("app returned to foreground after \(Int(elapsed))s suspend; auto-reconnecting")
                reconnectInPlace(manual: true)
            } else {
                recordDiagnostic("suspended session expired after \(Int(elapsed))s")
                resumeContext = nil
                suspendedAt = nil
                phase = .reconnectFailed(String(localized: "Session timed out while ScreenSwoop was in the background."))
            }
        case .reconnecting:
            if activeClient == nil, resumeContext != nil {
                reconnectInPlace(manual: true)
            }
        default:
            break
        }
    }

    private func startNativeSession(
        with ctx: ResumeContext,
        onAuthenticated: ((String, ConnectionCredential?) -> Void)? = nil
    ) {
        let sessionGen = UUID()
        generation = sessionGen
        let audioPlayerRef = audioPlayer

        let gate = MobileFrameGate { [weak self] frame in
            guard let self, self.generation == sessionGen, self.showsDesktop else { return }
            if self.firstFrameTask != nil {
                self.firstFrameTask?.cancel()
                self.firstFrameTask = nil
            }
            self.framesInSecond += 1
            self.latestFrame = frame
            if self.phase == .awaitingFrame || self.phase == .reconnecting {
                self.phase = .viewing
            }
            if !self.inBackground {
                self.frames.send(frame)
            }
        }
        frameGate = gate

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var authenticatedContext = ctx
                let usesSavedPassword = ctx.password.isEmpty
                if usesSavedPassword {
                    let credential = try? await MobileConnectionCredentials.shared.load(for: ctx.address)
                    guard !Task.isCancelled, self.generation == sessionGen else { return }
                    guard let credential else {
                        self.handleConnectionError(
                            MobileSessionError("Couldn’t load the saved password. Enter the connection password."),
                            needsPasswordRetry: true
                        )
                        return
                    }
                    authenticatedContext.password = credential.password
                    authenticatedContext.expectedHostDeviceID = credential.hostDeviceID
                }
                let relayConfig = ctx.server.relayConfiguration
                let forceRelay = ctx.forceRelay && relayConfig != nil

                var directEndpoint: NWEndpoint?
                var useRelay: RelayServerConfiguration?

                var discoveredID: String?
                if !forceRelay, let bonjour = self.discoveredHost(for: ctx.address) {
                    directEndpoint = bonjour.endpoint
                    discoveredID = bonjour.deviceID
                } else if MobileTargetKind.classify(ctx.address) == .peerID || forceRelay {
                    guard let relayConfig else {
                        throw RelayTransportError.protocolError("Configure your ScreenSwoop Relay server in Settings to connect by Device ID.")
                    }
                    useRelay = relayConfig
                    discoveredID = normalizeDeviceID(ctx.address)
                } else {
                    let endpoint = MobileTargetKind.directHostAndPort(ctx.address)
                    directEndpoint = .hostPort(host: endpoint.host, port: endpoint.port)
                }

                if let expected = authenticatedContext.expectedHostDeviceID, let discoveredID,
                   normalizeDeviceID(expected) != normalizeDeviceID(discoveredID) {
                    throw AuthHandshakeError.unexpectedHostDeviceID(expected: expected, actual: discoveredID)
                }

                let deviceName = UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "ScreenSwoop for iPad") : String(localized: "ScreenSwoop for iPhone")
                let bitrate: Int
                switch ctx.quality {
                case .best: bitrate = 20_000_000
                case .balanced: bitrate = 10_000_000
                case .low: bitrate = 4_000_000
                }

                let prefs = SessionPreferences(
                    preferredCodec: .hevc,
                    targetFPS: Int(ctx.fps),
                    initialBitrateBps: bitrate,
                    audioEnabled: ctx.audioEnabled,
                    clipboardEnabled: true,
                    adaptiveDisplay: true
                )

                let client = SwiftDeskClient(
                    configuration: SwiftDeskClientConfiguration(
                        identity: self.identity,
                        clientName: deviceName,
                        password: authenticatedContext.password,
                        expectedHostDeviceID: authenticatedContext.expectedHostDeviceID ?? discoveredID,
                        preferences: prefs
                    )
                )

                let layoutBox = DisplayLayoutSnapshotBox()

                client.setCallbacks(
                    onVideoFrame: { decoded in
                        let (displayID, rev) = layoutBox.current
                        if let mobileFrame = MobileFrame(decoded: decoded, display: displayID, displayRevision: rev) {
                            gate.push(mobileFrame)
                        }
                    },
                    onAudioPCM: { pcm in
                        audioPlayerRef.enqueuePCM(pcm)
                    },
                    onDisplayList: { [weak self] list in
                        let (current, revision) = layoutBox.advance(for: list)
                        Task { @MainActor in
                            guard let self, self.generation == sessionGen else { return }
                            self.applyDisplayList(list, current: current, revision: revision)
                        }
                    },
                    onHostInputAvailability: { [weak self, weak client] _ in
                        Task { @MainActor in
                            guard let self, let client, self.generation == sessionGen,
                                  self.activeClient === client else { return }
                            self.applyHostInputAvailability(client.hostInputAvailability)
                        }
                    },
                    onDisconnect: { [weak self] error in
                        Task { @MainActor in
                            guard let self, self.generation == sessionGen else { return }
                            let failure = error.map(MobileSessionError.init) ?? MobileSessionError("The connection ended.")
                            self.handleConnectionError(failure)
                        }
                    }
                )

                self.phase = self.isResumingInPlace ? .reconnecting : .authenticating
                let info: ConnectedSessionInfo
                let viaRelay: Bool
                if let useRelay {
                    viaRelay = true
                    info = try await client.connectViaRelay(useRelay, targetDeviceID: ctx.address)
                } else if let directEndpoint {
                    viaRelay = false
                    info = try await client.connect(to: directEndpoint)
                } else {
                    throw RelayTransportError.protocolError("Unable to resolve Mac address.")
                }

                guard !Task.isCancelled, self.generation == sessionGen else {
                    await client.disconnect()
                    return
                }

                self.activeClient = client
                authenticatedContext.expectedHostDeviceID = info.hostDeviceID
                self.resumeContext = authenticatedContext
                self.isResumingInPlace = false
                self.reconnectAttempt = 0
                self.suspendedAt = nil
                if !info.hostName.isEmpty { self.name = info.hostName }
                let caps = info.hostCapabilities
                self.remoteHostEdition = caps.edition
                self.inputAllowed = caps.remoteInput
                self.audioAllowed = caps.systemAudio
                // An update can arrive while the connection handshake is returning.
                self.applyHostInputAvailability(client.hostInputAvailability)
                if !caps.systemAudio {
                    self.audioEnabled = false
                }
                self.supportsAdaptiveDisplay = caps.adaptiveDisplay
                self.fitAvailable = caps.adaptiveDisplay
                self.supportsHiDPI = caps.hiDPI
                self.supportsDisplaySwitching = caps.displaySwitching
                self.transport = viaRelay ? String(localized: "Relay (E2EE)") : String(localized: "QUIC (Direct)")
                self.secured = true

                let (initialDisplay, initialRevision) = layoutBox.setInitial(for: info.displays)
                self.applyDisplayList(info.displays, current: initialDisplay, revision: initialRevision)
                let enteredCredential = usesSavedPassword ? nil : ConnectionCredential(password: ctx.password, hostDeviceID: info.hostDeviceID)
                onAuthenticated?(info.hostName, enteredCredential)
                self.phase = .awaitingFrame
                self.recordDiagnostic("connected host=\(info.hostName) quic+hevc displays=\(info.displays.count)")
                self.watchFirstFrame(generation: sessionGen, client: client)
                self.startStatsLoop(generation: sessionGen, client: client)
            } catch {
                guard self.generation == sessionGen else { return }
                self.handleConnectionError(MobileSessionError(error), needsPasswordRetry: error is AuthHandshakeError)
            }
        }
    }

    // Keep the first-frame deadline independent of ping and keyframe writes, which can hang
    // while a relay connection is still alive but no picture is arriving.
    func watchFirstFrame(generation sessionGen: UUID, client: SwiftDeskClient?,
                         retryAfter: Duration = .seconds(3),
                         timeout: Duration = .seconds(20)) {
        firstFrameTask?.cancel()
        guard phase == .awaitingFrame else { return }
        firstFrameTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            for delay in [retryAfter, retryAfter * 3, timeout] {
                do { try await clock.sleep(until: start + min(delay, timeout)) }
                catch { return }
                guard let self, !Task.isCancelled, self.generation == sessionGen,
                      self.phase == .awaitingFrame else { return }
                if delay >= timeout || clock.now >= start + timeout {
                    self.recordDiagnostic("timed out waiting for first decoded video frame")
                    // Terminate cleanly instead of routing through handleConnectionError, which
                    // would auto-reconnect in place whenever showsDesktop && resumeContext != nil.
                    self.close()
                    self.phase = .failed(MobileSessionError("Timed out waiting for the remote screen. Please reconnect."))
                    return
                }
                if let client {
                    Task { try? await client.requestKeyframe() }
                }
            }
        }
    }

    #if DEBUG
    func simulateAwaitingFrameForTesting(generation sessionGen: UUID) {
        firstFrameTask?.cancel()
        firstFrameTask = nil
        generation = sessionGen
        resumeContext = ResumeContext(
            address: "127.0.0.1",
            password: "",
            clientID: "test-client",
            server: MobileServerConfig(),
            forceRelay: false,
            fps: 60,
            quality: .balanced,
            audioEnabled: false
        )
        phase = .awaitingFrame
    }

    func simulateDisplayListForTesting(
        _ displays: [DisplayDescriptor],
        inputAllowed: Bool,
        adaptiveDisplay: Bool = false,
        mediaAvailability: HostInputAvailability = .init()
    ) {
        applyHostInputAvailability(mediaAvailability)
        supportsAdaptiveDisplay = adaptiveDisplay
        fitAvailable = adaptiveDisplay
        self.inputAllowed = inputAllowed
        let active = displays.first { $0.isActive == true } ?? displays.first { $0.isPrimary } ?? displays.first
        let current = Int32(bitPattern: active?.id ?? 0)
        let revision = displayLayout.revision &+ 1
        applyDisplayList(displays, current: current, revision: revision)
        phase = .viewing
    }

    func simulateCameraSharingForTesting(_ state: SessionMediaSharingState, devices: [CameraDevice]) {
        cameraDevices = devices
        cameraSharing = state
    }

    func simulateFrameForTesting(_ image: CGImage) {
        let frame = MobileFrame(image: image, desktopSize: CGSize(width: image.width, height: image.height),
                                display: displayLayout.current, displayRevision: displayLayout.revision)
        latestFrame = frame
        frames.send(frame)
    }
    #endif

    private func startStatsLoop(generation sessionGen: UUID, client: SwiftDeskClient) {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.generation == sessionGen else { return }
                self.liveFPS = self.framesInSecond
                self.framesInSecond = 0
                if let rtt = try? await client.ping() {
                    self.rttMs = max(1, Int(rtt.rounded()))
                }
            }
        }
    }

    private func teardownActiveClient() {
        stopCamera()
        cameraAllowed = false
        cameraID = nil
        cameraDevices = []
        cameraError = nil
        stopMicrophone()
        microphoneAllowed = false
        microphoneError = nil
        generation = UUID()
        connectTask?.cancel()
        connectTask = nil
        firstFrameTask?.cancel()
        firstFrameTask = nil
        statsTask?.cancel()
        statsTask = nil
        audioPlayer.stop()
        let client = activeClient
        activeClient = nil
        frameGate = nil
        if let client {
            Task { await client.disconnect() }
        }
    }

    private func beginKeepAliveBackgroundTask() {
        endKeepAliveBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ScreenSwoop.SessionKeepAlive") { [weak self] in
            DispatchQueue.main.async {
                self?.handleBackgroundTaskExpired()
            }
        }
    }

    private func endKeepAliveBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        let taskID = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(taskID)
    }

    private func handleBackgroundTaskExpired() {
        recordDiagnostic("background keep-alive task expired")
        endKeepAliveBackgroundTask()
        if showsDesktop, resumeContext != nil {
            suspendForBackground(reason: "background time expired")
        } else if activeClient != nil {
            close()
        }
    }

    private func suspendForBackground(reason: String) {
        recordDiagnostic("suspending session (\(reason))")
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        endKeepAliveBackgroundTask()
        teardownActiveClient()
        displayTimeout?.cancel()
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        inputAllowed = false
        liveFPS = 0
        rttMs = nil
        isResumingInPlace = false
        if suspendedAt == nil { suspendedAt = Date() }
        phase = .suspended
    }

    func updateStreamOptions(fps: Int32, quality: MobileImageQuality) {
        resumeContext?.fps = fps
        resumeContext?.quality = quality
        guard let client = activeClient, phase == .viewing || phase == .awaitingFrame else { return }
        let bps: Int
        switch quality {
        case .best: bps = 16_000_000
        case .balanced: bps = 6_000_000
        case .low: bps = 2_000_000
        }
        recordDiagnostic("updateStreamOptions fps=\(fps) quality=\(quality.title) bps=\(bps)")
        Task {
            try? await client.updateBitrate(bps)
            try? await client.updateFPS(Int(fps))
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        guard audioAllowed else { return }
        audioEnabled = enabled
        resumeContext?.audioEnabled = enabled
        if enabled {
            audioPlayer.resumeAfterInterruption()
        } else {
            audioPlayer.stop()
        }
    }

    private func applyHostInputAvailability(_ availability: HostInputAvailability) {
        if cameraAllowed != availability.camera {
            if !availability.camera { stopCamera() }
            cameraDevices = availability.camera ? SwiftDeskClient.availableCameras() : []
            cameraError = nil
            cameraAllowed = availability.camera
        }
        if microphoneAllowed != availability.microphone {
            if !availability.microphone { stopMicrophone() }
            microphoneError = nil
            microphoneAllowed = availability.microphone
        }
    }

    func flipCamera() {
        guard !inBackground, canFlipCamera,
              let id = Self.otherCameraID(current: cameraID, devices: cameraDevices) else { return }
        cameraError = nil
        guard let request = cameraRequest, let client = activeClient else {
            cameraID = id
            return
        }
        isFlippingCamera = true
        Task { @MainActor [weak self] in
            guard let self, self.cameraRequest == request else { return }
            do {
                try await client.selectCamera(id: id)
                guard self.cameraRequest == request else { return }
                self.cameraID = id
                self.isFlippingCamera = false
            } catch {
                guard self.cameraRequest == request else { return }
                self.isFlippingCamera = false
                self.cameraError = String(localized: "camera.error.selection")
            }
        }
    }

    func setCameraEnabled(_ enabled: Bool) {
        cameraError = nil
        if !enabled {
            stopCamera()
            return
        }
        guard !inBackground, phase == .viewing, cameraAllowed, cameraRequest == nil,
              let client = activeClient else { return }

        let request = UUID()
        cameraRequest = request
        cameraSharing = .authorizing
        let selectedID = cameraID
        cameraStartTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await client.startCamera(cameraID: selectedID, onActivityChanged: { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.cameraRequest == request,
                              self.cameraSharing != .authorizing, let client = self.activeClient else { return }
                        self.cameraSharing = client.isCameraCapturing ? .capturing : .waiting
                    }
                }, onFailure: { [weak self] error in
                    Task { @MainActor in self?.handleCameraFailure(error, request: request) }
                })
                guard let self, self.cameraRequest == request else { return }
                self.cameraStartTask = nil
                self.cameraSharing = client.isCameraCapturing ? .capturing : .waiting
            } catch {
                self?.handleCameraFailure(error, request: request)
            }
        }
    }

    private func stopCamera() {
        guard cameraRequest != nil else { return }
        cameraRequest = nil
        cameraStartTask?.cancel()
        cameraStartTask = nil
        activeClient?.stopCamera()
        isFlippingCamera = false
        cameraSharing = .off
    }

    private func handleCameraFailure(_ error: Error, request: UUID) {
        guard cameraRequest == request else { return }
        stopCamera()
        guard activeClient?.hostInputAvailability.camera != false else { return }
        switch error as? CameraCaptureError {
        case .permissionDenied:
            cameraError = String(localized: "camera.error.permission")
        case .locked:
            cameraError = String(localized: "camera.error.locked")
        case .busy:
            cameraError = String(localized: "camera.error.busy")
        case .interrupted:
            cameraError = String(localized: "camera.error.interrupted")
        case .virtualCamera:
            cameraError = String(localized: "camera.error.virtual")
        default:
            cameraError = String(localized: "camera.error.generic")
        }
    }

    func refreshMicrophoneDevices() {
        microphoneDevices = microphoneSharing.isCapturing ? SwiftDeskClient.availableMicrophones() : []
    }

    func selectMicrophone(id: String?) {
        guard !inBackground, phase == .viewing, microphoneAllowed, microphoneSharing.isCapturing,
              !isSelectingMicrophone, id != microphoneID, let request = microphoneRequest,
              let client = activeClient else { return }
        microphoneError = nil
        isSelectingMicrophone = true
        Task { @MainActor [weak self] in
            guard let self, self.microphoneRequest == request else { return }
            do {
                try await client.selectMicrophone(id: id)
                guard self.microphoneRequest == request else { return }
                self.microphoneID = id
                self.isSelectingMicrophone = false
                self.refreshMicrophoneDevices()
            } catch {
                guard self.microphoneRequest == request else { return }
                self.isSelectingMicrophone = false
                self.microphoneError = String(localized: "microphone.error.selection")
                self.refreshMicrophoneDevices()
            }
        }
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        microphoneError = nil
        if !enabled {
            stopMicrophone()
            return
        }
        guard !inBackground, phase == .viewing, microphoneAllowed, microphoneRequest == nil,
              let client = activeClient else { return }

        let request = UUID()
        microphoneRequest = request
        microphoneSharing = .authorizing
        microphoneStartTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await client.startMicrophone(onActivityChanged: { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.microphoneRequest == request,
                              self.microphoneSharing != .authorizing, let client = self.activeClient else { return }
                        self.microphoneSharing = client.isMicrophoneCapturing ? .capturing : .waiting
                        self.refreshMicrophoneDevices()
                    }
                }, onFailure: { [weak self] error in
                    Task { @MainActor in self?.handleMicrophoneFailure(error, request: request) }
                })
                guard let self, self.microphoneRequest == request else { return }
                self.microphoneStartTask = nil
                self.microphoneSharing = client.isMicrophoneCapturing ? .capturing : .waiting
                self.refreshMicrophoneDevices()
            } catch {
                self?.handleMicrophoneFailure(error, request: request)
            }
        }
    }

    private func stopMicrophone() {
        guard microphoneRequest != nil else { return }
        microphoneRequest = nil
        microphoneStartTask?.cancel()
        microphoneStartTask = nil
        activeClient?.stopMicrophone()
        microphoneSharing = .off
        microphoneID = nil
        isSelectingMicrophone = false
        microphoneDevices = []
    }

    private func handleMicrophoneFailure(_ error: Error, request: UUID) {
        guard microphoneRequest == request else { return }
        stopMicrophone()
        guard activeClient?.hostInputAvailability.microphone != false else { return }
        switch error as? MicrophoneCaptureError {
        case .permissionDenied:
            microphoneError = String(localized: "Allow microphone access for ScreenSwoop in Settings.")
        case .interrupted, .routeChanged:
            microphoneError = String(localized: "Microphone sharing stopped because the audio input changed or was interrupted. Turn it on again when ready.")
        default:
            switch error as? MicrophoneRedirectionError {
            case .locked:
                microphoneError = String(localized: "Unlock the remote Mac before sharing your microphone.")
            case .unavailable:
                microphoneError = String(localized: "microphone.disabled")
            case .busy:
                microphoneError = String(localized: "Another session is using the microphone on the remote Mac. Try again when it’s free.")
            default:
                microphoneError = String(localized: "Couldn’t share your microphone. Check that a microphone is connected and try again.")
            }
        }
    }

    func close() {
        reconnectRetryTask?.cancel()
        reconnectRetryTask = nil
        endKeepAliveBackgroundTask()
        teardownActiveClient()
        resumeContext = nil
        needsPasswordRetry = false
        suspendedAt = nil
        isResumingInPlace = false
        reconnectAttempt = 0
        latestFrame = nil
        phase = .idle
        displayTimeout?.cancel()
        displayRequest = 0
        displayRequestStartedAt = nil
        lastDisplayAction = nil
        displayChange = .idle
        displayLayout = RemoteDisplayLayout()
        inputAllowed = false
        audioAllowed = true
        audioEnabled = true
        supportsFocus = false
        supportsAdaptiveDisplay = false
        fitAvailable = false
        supportsHiDPI = false
        supportsDisplaySwitching = true
        remoteHostEdition = .full
        transport = String(localized: "QUIC (Direct)")
        secured = true
        liveFPS = 0
        rttMs = nil
        verificationError = nil
    }

    func verify(_ code: String) {
        verificationError = nil
    }

    private func handleConnectionError(_ failure: MobileSessionError, needsPasswordRetry: Bool = false) {
        let diagnostic = failure.diagnostic
        recordDiagnostic("error inBackground=\(inBackground) resuming=\(isResumingInPlace) attempt=\(reconnectAttempt) msg=\(diagnostic)")
        let authFailure = needsPasswordRetry || Self.isAuthFailure(diagnostic)

        if inBackground, resumeContext != nil, (showsDesktop || isResumingInPlace), !authFailure {
            suspendForBackground(reason: "connection ended in background: \(diagnostic)")
            return
        }

        if isResumingInPlace {
            if authFailure {
                close()
                self.needsPasswordRetry = needsPasswordRetry
                phase = .failed(failure)
                return
            }
            if reconnectAttempt < Self.maxAutoReconnectAttempts, resumeContext != nil {
                teardownActiveClient()
                phase = .reconnecting
                reconnectRetryTask?.cancel()
                reconnectRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.transientRetryDelay)
                    guard !Task.isCancelled, let self, !self.inBackground, self.phase == .reconnecting else { return }
                    self.reconnectInPlace(manual: false)
                }
                return
            }
            teardownActiveClient()
            isResumingInPlace = false
            displayTimeout?.cancel()
            displayChange = .idle
            inputAllowed = false
            liveFPS = 0
            rttMs = nil
            phase = .reconnectFailed(failure.message)
            return
        }

        if showsDesktop, resumeContext != nil, !authFailure, !Self.isPeerManualClose(diagnostic) {
            reconnectInPlace(manual: true)
            return
        }

        close()
        self.needsPasswordRetry = needsPasswordRetry
        phase = .failed(failure)
    }

    private static func isAuthFailure(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("password")
            || lower.contains("wrong")
            || lower.contains("denied")
            || lower.contains("not allowed")
            || lower.contains("unauthorized")
            || lower.contains("rejected")
    }

    private static func isPeerManualClose(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("peer close")
            || lower.contains("closed manually")
            || lower.contains("mac disconnected")
    }

    // MARK: - Input Injection over QUIC Control Stream

    func click(_ point: CGPoint, button: Int32, count: UInt8 = 1, modifiers: UInt8 = 0) {
        guard acceptingInput, let client = activeClient else { return }
        let (nx, ny) = normalize(point)
        let btn = mapButton(button)
        client.enqueueInput(.mouseDown(button: btn, x: nx, y: ny, clickCount: Int(max(1, count))))
        client.enqueueInput(.mouseUp(button: btn, x: nx, y: ny))
    }

    func mouse(_ point: CGPoint, kind: Int32, button: Int32, modifiers: UInt8 = 0) {
        guard acceptingInput, let client = activeClient else { return }
        let (nx, ny) = normalize(point)
        let btn = mapButton(button)
        let event: RemoteInputEvent
        switch kind {
        case 1: event = .mouseDown(button: btn, x: nx, y: ny, clickCount: 1)
        case 2: event = .mouseUp(button: btn, x: nx, y: ny)
        default: event = .mouseMove(x: nx, y: ny)
        }
        client.enqueueInput(event)
    }

    func scroll(dx: Int32, dy: Int32, modifiers: UInt8) {
        guard acceptingInput, let client = activeClient else { return }
        client.enqueueInput(.scroll(deltaX: Double(dx), deltaY: Double(dy), isPrecise: true))
    }

    func focusLoginField() {
        guard canTargetDisplay, displayLayout.locked else { return }
        activeClient?.enqueueInput(.focusLoginField)
    }

    func key(_ code: UInt16, down: Bool, modifiers: UInt8, lockScreenOnly: Bool = false) {
        guard acceptingInput, let client = activeClient else { return }
        let mods = mapModifiers(modifiers)
        let event: RemoteInputEvent = down
            ? .keyDown(keyCode: code, modifiers: mods, characters: nil)
            : .keyUp(keyCode: code, modifiers: mods)
        client.enqueueInput(event, lockScreenOnly: lockScreenOnly || displayLayout.locked)
    }

    func tapKey(_ code: UInt16, modifiers: UInt8 = 0, lockScreenOnly: Bool = false) {
        key(code, down: true, modifiers: modifiers, lockScreenOnly: lockScreenOnly)
        key(code, down: false, modifiers: modifiers, lockScreenOnly: lockScreenOnly)
    }

    func text(_ text: String, lockScreenOnly: Bool = false) {
        guard acceptingInput, !text.isEmpty, let client = activeClient else { return }
        client.enqueueInput(.textInput(text: text), lockScreenOnly: lockScreenOnly || displayLayout.locked)
    }

    func requestFocus(_ request: UInt64, display: Int32) {}

    @discardableResult
    func fit(
        to viewport: CGSize,
        hidpi: MobileHiDPIMode = .auto,
        clientScale: CGFloat = 1,
        clientPhysicalSize: CGSize = .zero
    ) -> Bool {
        guard fitAvailable, acceptingInput, !displayLayout.locked, let client = activeClient else {
            return false
        }
        let scale: Double
        switch hidpi {
        case .off: scale = 1.0
        case .on: scale = 2.0
        case .auto: scale = max(1.0, Double(clientScale))
        }

        displayRequest += 1
        let reqID = displayRequest
        lastDisplayAction = .fit(viewport)
        displayChange = .waiting
        displayRequestStartedAt = .now

        Task { @MainActor [weak self] in
            do {
                let ack = try await client.requestViewportResize(
                    widthPoints: max(320, Int(viewport.width.rounded())),
                    heightPoints: max(240, Int(viewport.height.rounded())),
                    scaleFactor: scale
                )
                guard let self, self.displayRequest == reqID else { return }
                if let start = self.displayRequestStartedAt {
                    self.recordDiagnostic("fitAck accepted=\(ack.accepted) elapsed=\(start.duration(to: .now))")
                }
                self.displayRequestStartedAt = nil
                if ack.accepted {
                    self.displayChange = .idle
                } else if let reason = ack.errorMessage {
                    self.displayChange = .failed(MobileSessionError(reason).message)
                } else {
                    self.displayChange = .failed(String(localized: "The Mac couldn’t resize its virtual display."))
                }
            } catch {
                guard let self, self.displayRequest == reqID else { return }
                self.displayRequestStartedAt = nil
                self.displayChange = .failed(MobileSessionError(error).message)
            }
        }
        return true
    }

    func selectDisplay(_ display: RemoteDisplay?) {
        guard let client = activeClient, displayChange != .waiting else { return }
        let target = display?.displayID ?? displayLayout.physicalDisplays.first { $0.isPrimary }?.displayID ?? 0
        lastDisplayAction = .physical(display)
        displayRequest += 1
        let request = displayRequest
        displayChange = .waiting
        displayTimeout?.cancel()
        displayTimeout = Task { [weak self] in
            do {
                try await client.selectDisplay(target)
                try await Task.sleep(for: Self.displayTimeoutDuration)
                guard !Task.isCancelled, self?.displayRequest == request else { return }
                self?.displayChange = .failed(String(localized: "Display change timed out."))
            } catch {
                guard !Task.isCancelled, self?.displayRequest == request else { return }
                self?.displayChange = .failed(MobileSessionError(error).message)
            }
        }
    }

    private func applyDisplayList(_ list: [DisplayDescriptor], current: Int32, revision: UInt64) {
        guard revision >= displayLayout.revision else { return }
        let active = list.first { $0.isActive == true } ?? list.first { $0.isPrimary } ?? list.first
        let screens = list.map {
            RemoteDisplay(displayID: $0.id, isPrimary: $0.isPrimary, isVirtual: $0.isVirtual,
                          name: $0.name, width: $0.width, height: $0.height, scale: $0.scaleFactor)
        }
        displayLayout = RemoteDisplayLayout(displays: screens, current: current, revision: revision,
                                            virtualDisplay: list.first { $0.isVirtual }?.name ?? "",
                                            locked: active?.showsLockScreen == true)
        if case .physical(let requested) = lastDisplayAction {
            displayTimeout?.cancel()
            displayChange = (requested.map { $0.id == current } ?? (active?.isPrimary == true))
                ? .idle : .failed(String(localized: "The requested display is unavailable."))
        }
    }

    func dismissDisplayError() {
        if case .failed = displayChange {
            displayChange = .idle
        }
    }

    func recordDiagnostic(_ message: String) {
        let timestamp = Self.logTimestampFormatter.string(from: Date())
        let line = "[\(timestamp)] \(message)"
        diagnosticLines.append(line)
        if diagnosticLines.count > Self.maxDiagnosticLines {
            diagnosticLines.removeFirst(diagnosticLines.count - Self.maxDiagnosticLines)
        }
        displayLogger.info("\(message, privacy: .public)")
    }

    func diagnosticReport() -> String {
        let device = UIDevice.current
        let displays = displayLayout.displays.map { "\($0.id):\($0.name)(\($0.width)x\($0.height))" }.joined(separator: ", ")
        let frameInfo = latestFrame.map {
            "display=\($0.display) rev=\($0.displayRevision) desktop=\(Int($0.desktopSize.width))x\(Int($0.desktopSize.height)) img=\($0.image.width)x\($0.image.height)"
        } ?? "none"
        let header = [
            String(localized: "ScreenSwoop Mobile Display Diagnostics (Native QUIC + HEVC)"),
            "Device: \(device.model) (\(device.systemName) \(device.systemVersion))",
            "Host: \(name)",
            "Capabilities: adaptive=\(supportsAdaptiveDisplay) fitAvailable=\(fitAvailable) input=\(inputAllowed)",
            "State: phase=\(String(describing: phase)) change=\(String(describing: displayChange)) lastReq=\(displayRequest)",
            "Layout: current=\(displayLayout.current) fitted=\(displayLayout.isFitted) virtual='\(displayLayout.virtualDisplay)' rev=\(displayLayout.revision) displays=[\(displays)]",
            "LatestFrame: \(frameInfo)",
            "--- Timeline ---",
        ]
        return (header + diagnosticLines).joined(separator: "\n")
    }

    private static let logTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private func normalize(_ point: CGPoint) -> (Double, Double) {
        let size = latestFrame?.desktopSize ?? CGSize(width: 1, height: 1)
        let w = max(1.0, Double(size.width))
        let h = max(1.0, Double(size.height))
        return (max(0.0, min(Double(point.x) / w, 1.0)), max(0.0, min(Double(point.y) / h, 1.0)))
    }

    private func mapButton(_ raw: Int32) -> RemoteInputEvent.MouseButton {
        switch raw {
        case 2: return .right
        case 4: return .middle
        default: return .left
        }
    }

    private func mapModifiers(_ bits: UInt8) -> RemoteInputEvent.Modifiers {
        var mods: RemoteInputEvent.Modifiers = []
        if (bits & 1) != 0 { mods.insert(.shift) }
        if (bits & 2) != 0 { mods.insert(.control) }
        if (bits & 4) != 0 { mods.insert(.option) }
        if (bits & 8) != 0 { mods.insert(.command) }
        return mods
    }

}

private final class DisplayLayoutSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var display: Int32 = 0
    private var revision: UInt64 = 1

    var current: (Int32, UInt64) {
        lock.withLock { (display, revision) }
    }

    func setInitial(for list: [DisplayDescriptor]) -> (Int32, UInt64) {
        let active = list.first { $0.isActive == true } ?? list.first { $0.isPrimary } ?? list.first
        let current = Int32(bitPattern: active?.id ?? 0)
        return lock.withLock {
            if self.revision == 1 {
                self.display = current
            }
            return (current, 1)
        }
    }

    func advance(for list: [DisplayDescriptor]) -> (Int32, UInt64) {
        let active = list.first { $0.isActive == true } ?? list.first { $0.isPrimary } ?? list.first
        let current = Int32(bitPattern: active?.id ?? 0)
        return lock.withLock {
            self.display = current
            self.revision &+= 1
            return (self.display, self.revision)
        }
    }
}
