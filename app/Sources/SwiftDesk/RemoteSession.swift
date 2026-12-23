// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import AudioToolbox
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import Network
import ScreenSwoopCommon
import SwiftDeskClient
import SwiftDeskCore

/// A macOS viewer connection and its media, input, and clipboard state.
@MainActor
final class RemoteSession: ObservableObject {
    @Published private(set) var peerID: String = ""
    @Published private(set) var peerDeviceID: String?
    @Published private(set) var sessionID: UUID?
    @Published private(set) var sessionReady = false
    @Published private(set) var passwordRequested = false
    @Published var passwordSaveFailed = false
    // A user can forget the password in the manager while this window is
    // waiting for authentication. Read the latest choice at handshake success.
    @Published var rememberPassword = false
    @Published private(set) var connectionState: String = "idle"
    @Published private(set) var sessionQuality = SessionQuality()
    @Published private(set) var lastError: LocalizedMessage?
    @Published private(set) var remoteInputAllowed = true
    @Published private(set) var remoteAudioAllowed = true
    @Published private(set) var remoteCameraAllowed = false
    @Published private(set) var cameraSharing = SessionMediaSharingState.off
    @Published private(set) var sessionCameraID: String?
    @Published private(set) var isSelectingCamera = false
    @Published var cameraError: LocalizedMessage?
    @Published private(set) var remoteMicrophoneAllowed = false
    @Published private(set) var microphoneSharing = SessionMediaSharingState.off
    @Published private(set) var sessionMicrophoneID: String?
    @Published private(set) var isSelectingMicrophone = false
    @Published var microphoneError: LocalizedMessage?
    @Published private(set) var remoteClipboardAllowed = true
    @Published private(set) var remoteFileTransferAllowed = true
    @Published private(set) var sessionAudioEnabled = RemoteAudioPreference.defaultValue
    @Published private(set) var clipboardMode = ClipboardSyncMode.defaultValue
    @Published private(set) var clipboardFileSyncEnabled = ClipboardFileSyncPreference.defaultValue
    @Published var showInsecurePrompt = false
    @Published private(set) var displays: [PeerDisplay] = []
    @Published private(set) var remoteDisplayState: RemoteDisplayState?
    @Published private(set) var displayError: LocalizedMessage?
    @Published private(set) var peerSupportsAdaptiveDisplay = false
    @Published private(set) var peerSupportsHiDPI = false
    @Published private(set) var peerSupportsDisplaySwitching = true
    @Published private(set) var peerHostEdition: HostEdition = .full
    @Published private(set) var peerHostname = ""

    var connectionMessage: LocalizedMessage {
        if let sessionTransport, connectionState == sessionTransport.description { return sessionTransport }
        return LocalizedMessage(connectionState)
    }

    var onFrame: ((VideoFrame) -> Void)?
    var onCursorData: ((RemoteCursorData) -> Void)?
    var onCursorID: ((String) -> Void)?
    var onRemoteClipboard: (([ClipboardWireItem]) -> Void)?
    var onFileProgress: ((ClipboardFileProgress) -> Void)?
    private var fileStatus: ClipboardFileProgress?
    private var upload: Task<Void, Never>?
    private var fileCancellation: Task<Void, Never>?
    private var uploadPaths: [String] = []
    private var pasteAfterUpload = false
    private var explicitFileUpload: UUID?
    var writeRemoteClipboardFiles: (([URL]) -> Bool)?
    var onConnected: (() -> Void)?
    var onSessionClosed: (() -> Void)?

    private var activeClient: SwiftDeskClient?
    private var microphoneStartTask: Task<Void, Never>?
    private var microphoneRequest: UUID?
    private var cameraStartTask: Task<Void, Never>?
    private var cameraRequest: UUID?
    private var demoServer: (any DemoServer)?
    private var audioPlayer: MacAudioPlayer?
    private var statsTask: Task<Void, Never>?
    private var firstFrameTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?

    private var displayRequestID = 0
    private var frameSequence: UInt32 = 0
    private var framesInSecond = 0
    private var lastFrameSize: CGSize = .zero
    private var lastLoggedFrame: String?
    private var sessionTransport: LocalizedMessage?
    private var clipboardSequence: UInt64 = 0

    private weak var core: CoreClient?

    var supportsSystemShortcutEventTap: Bool { core?.profile.product.supportsSystemShortcutEventTap ?? false }
    var logLines: [String] { core?.logLines ?? [] }
    var hasClipboardFocus: Bool { core?.focusedClipboardSession === self }

    init(core: CoreClient) {
        self.core = core
    }

    func log(_ message: String) {
        core?.log(message)
    }

    func setClipboardFocused(_ focused: Bool) {
        if focused {
            core?.focusedClipboardSession = self
        } else if hasClipboardFocus {
            core?.focusedClipboardSession = nil
        }
    }

    func noteFrame(width: Int, height: Int) {
        let size = "\(width)x\(height)"
        guard size != lastLoggedFrame else { return }
        lastLoggedFrame = size
        log("video frame \(size)")
    }

    // MARK: - Connection Lifecycle

    func startSession(
        peer: String,
        password: String,
        rememberPassword: Bool = false,
        useSavedPassword: Bool = false,
        forceRelay: Bool,
        audioEnabled: Bool = RemoteAudioPreference.defaultValue,
        clipboardMode: ClipboardSyncMode = ClipboardSyncMode.defaultValue,
        fileCopyPaste: Bool = ClipboardFileSyncPreference.defaultValue,
        imageQuality: StreamImageQuality = .balanced,
        targetFPS: Int = 60
    ) {
        let trimmedPeer = SavedHosts.normalize(peer)
        guard !trimmedPeer.isEmpty else {
            lastError = "Enter a Mac address or select a discovered Mac."
            return
        }
        guard let core, core.connected else {
            lastError = "ScreenSwoop is disconnected. Open the app again to reconnect."
            return
        }

        clearSession()
        let newSessionID = UUID()
        sessionID = newSessionID
        peerID = trimmedPeer
        self.rememberPassword = rememberPassword
        remoteAudioAllowed = true
        remoteClipboardAllowed = true
        remoteFileTransferAllowed = false
        sessionAudioEnabled = audioEnabled
        self.clipboardMode = clipboardMode
        self.clipboardFileSyncEnabled = fileCopyPaste
        passwordRequested = false
        lastError = nil
        displayError = nil
        connectionState = "connecting"
        core.registerRemoteSession(self)
        log("session.start peer=\(trimmedPeer) audio=\(audioEnabled) quality=\(imageQuality.rpcValue)")

        if core.isPreview {
            return
        }

        connectTask = Task { @MainActor [weak self, weak core] in
            guard let self, let core, !Task.isCancelled, self.sessionID == newSessionID else { return }
            defer {
                if self.sessionID == newSessionID { self.connectTask = nil }
            }
            var usedSavedCredential = false
            do {
                let bitrate = Self.bitrate(for: imageQuality)
                let clampedFPS = max(15, min(targetFPS, 120))
                let prefs = SessionPreferences(
                    preferredCodec: .hevc,
                    targetFPS: clampedFPS,
                    initialBitrateBps: bitrate,
                    audioEnabled: audioEnabled,
                    clipboardEnabled: clipboardMode.isEnabled,
                    adaptiveDisplay: true
                )

                var targetEndpoint: NWEndpoint?
                var useRelayConfig: RelayServerConfiguration?
                var effectivePassword = password

                var discoveredID: String?
                let demo = trimmedPeer.lowercased() == "mock" ? core.makeDemoServer() : nil
                if let demo {
                    self.demoServer = demo
                    let port = try await demo.start()
                    guard self.sessionID == newSessionID, !Task.isCancelled else {
                        await demo.stop()
                        return
                    }
                    targetEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
                    effectivePassword = ""
                } else {
                    switch core.connectionTarget(trimmedPeer, forceRelay: forceRelay) {
                    case .nearby(let host):
                        targetEndpoint = host.endpoint
                        discoveredID = host.deviceID
                    case .deviceID:
                        guard let relayCfg = core.relayConfiguration else {
                            throw CoreError.requestFailed("Configure your ScreenSwoop Relay server in Settings → Network to connect by Device ID.")
                        }
                        useRelayConfig = relayCfg
                    case .direct:
                        targetEndpoint = try Self.parseEndpoint(trimmedPeer)
                    }
                }

                let canLoadSavedPassword = useSavedPassword && demo == nil
                if canLoadSavedPassword, password.isEmpty {
                    let saved: ConnectionCredential?
                    do {
                        saved = try await core.loadPassword(for: trimmedPeer)
                    } catch {
                        guard self.sessionID == newSessionID, !Task.isCancelled else { return }
                        self.log("Could not load saved password: \(error.localizedDescription)")
                        self.passwordRequested = true
                        self.lastError = "Couldn’t read the saved password. Enter the current password."
                        self.connectionState = "authentication required"
                        return
                    }
                    guard self.sessionID == newSessionID, !Task.isCancelled else { return }
                    if let saved {
                        usedSavedCredential = true
                        if looksLikeDeviceID(trimmedPeer), normalizeDeviceID(saved.hostDeviceID) != trimmedPeer {
                            throw AuthHandshakeError.unexpectedHostDeviceID(expected: trimmedPeer, actual: saved.hostDeviceID)
                        }
                        effectivePassword = saved.password
                        discoveredID = saved.hostDeviceID
                    } else {
                        core.removeMissingPasswordAccount(trimmedPeer)
                    }
                }

                let client = SwiftDeskClient(
                    configuration: SwiftDeskClientConfiguration(
                        files: self.fileHandlers(for: newSessionID),
                        identity: core.identity,
                        clientName: Host.current().localizedName ?? "ScreenSwoop Mac",
                        password: effectivePassword,
                        expectedHostDeviceID: discoveredID,
                        preferences: prefs
                    )
                )

                let player = MacAudioPlayer()
                self.audioPlayer = player
                player.muted = !self.sessionAudioEnabled
                client.setCallbacks(
                    onVideoFrame: { [weak self] decoded in
                        Task { @MainActor in
                            self?.handleDecodedFrame(decoded, session: newSessionID)
                        }
                    },
                    onAudioPCM: { [weak player] pcm in
                        player?.enqueuePCM(pcm)
                    },
                    onClipboard: { [weak self] payload in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            self.handleRemoteClipboard(payload)
                        }
                    },
                    onDisplayList: { [weak self] list in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            self.applyDisplayList(list)
                        }
                    },
                    onCursorShape: { [weak self] shape in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            self.handleRemoteCursorShape(shape)
                        }
                    },
                    onHostInputAvailability: { [weak self, weak client] _ in
                        Task { @MainActor in
                            guard let self, let client, self.sessionID == newSessionID,
                                  self.activeClient === client else { return }
                            self.applyHostInputAvailability(client.hostInputAvailability)
                        }
                    },
                    onDisconnect: { [weak self] err in
                        Task { @MainActor in
                            guard let self, self.sessionID == newSessionID else { return }
                            self.finishSession(
                                state: self.sessionReady ? "closed" : "failed",
                                error: err.map(LocalizedMessage.init(error:)),
                                notify: self.sessionReady
                            )
                        }
                    }
                )

                let info: ConnectedSessionInfo
                let isRelayPath: Bool
                if let relayCfg = useRelayConfig {
                    isRelayPath = true
                    info = try await client.connectViaRelay(relayCfg, targetDeviceID: trimmedPeer)
                } else if let endpoint = targetEndpoint {
                    isRelayPath = false
                    info = try await client.connect(to: endpoint)
                } else {
                    throw CoreError.requestFailed("Unable to resolve connection target.")
                }

                guard !Task.isCancelled, self.sessionID == newSessionID else {
                    await client.disconnect()
                    return
                }

                self.activeClient = client
                let remoteCaps = info.hostCapabilities
                self.peerHostEdition = remoteCaps.edition
                self.remoteInputAllowed = remoteCaps.remoteInput
                self.remoteAudioAllowed = remoteCaps.systemAudio
                // An update can arrive while the connection handshake is returning.
                self.applyHostInputAvailability(client.hostInputAvailability)
                if !remoteCaps.systemAudio {
                    self.sessionAudioEnabled = false
                    player.muted = true
                }
                self.remoteClipboardAllowed = remoteCaps.clipboard
                self.remoteFileTransferAllowed = remoteCaps.fileTransfer
                self.peerDeviceID = info.hostDeviceID
                self.peerHostname = info.hostName
                self.peerSupportsAdaptiveDisplay = remoteCaps.adaptiveDisplay
                self.peerSupportsHiDPI = remoteCaps.hiDPI
                self.peerSupportsDisplaySwitching = remoteCaps.displaySwitching
                self.applyDisplayList(info.displays)
                let transport = LocalizedMessage(isRelayPath ? "connected · Relay (E2EE)" : "connected · QUIC (direct)")
                self.sessionTransport = transport
                self.connectionState = transport.description
                self.sessionQuality = SessionQuality(fps: [:], speed: nil, delay: nil, codec: "HEVC")
                self.sessionReady = true
                self.passwordRequested = false
                self.lastError = nil
                self.log("connected to \(info.hostName) (\(info.hostDeviceID)) via \(isRelayPath ? "E2EE Relay" : "Direct QUIC") + HEVC")
                if self.rememberPassword, demo == nil, !password.isEmpty {
                    do {
                        try core.savePassword(
                            ConnectionCredential(password: password, hostDeviceID: info.hostDeviceID),
                            for: trimmedPeer
                        )
                    } catch {
                        self.passwordSaveFailed = true
                        self.log("Could not save the connection password: \(error.localizedDescription)")
                    }
                }
                self.watchFirstFrame(for: newSessionID)
                self.startStatsLoop(for: newSessionID, client: client)
                self.onConnected?()
            } catch let authErr as AuthHandshakeError {
                guard self.sessionID == newSessionID else { return }
                switch authErr {
                case .authenticationRejected(let reason):
                    self.stopConnection()
                    self.passwordRequested = true
                    self.lastError = LocalizedMessage(reason)
                    self.connectionState = "authentication required"
                case .unexpectedHostDeviceID where usedSavedCredential:
                    self.stopConnection()
                    self.passwordRequested = true
                    self.lastError = LocalizedMessage(error: authErr)
                    self.connectionState = "authentication required"
                default:
                    self.finishSession(state: "failed", error: LocalizedMessage(error: authErr), notify: false)
                }
                self.log("auth failed: \(authErr.localizedDescription)")
            } catch {
                guard self.sessionID == newSessionID else { return }
                self.finishSession(state: "failed", error: LocalizedMessage(error: error), notify: false)
                self.log("session failed: \(error.localizedDescription)")
            }
        }
    }

    func continueInsecureConnection() {
        showInsecurePrompt = false
    }

    func rejectInsecureConnection() {
        showInsecurePrompt = false
        closeSession()
    }

    func closeSession() {
        finishSession(state: "idle", error: nil, notify: sessionID != nil)
    }

    private func finishSession(state: String, error: LocalizedMessage?, notify: Bool) {
        clearSession()
        setClipboardFocused(false)
        lastError = error
        connectionState = state
        core?.unregisterRemoteSession(self)
        if notify { onSessionClosed?() }
    }

    private func stopConnection() {
        stopSessionCamera()
        stopSessionMicrophone()
        connectTask?.cancel()
        connectTask = nil
        statsTask?.cancel()
        statsTask = nil
        firstFrameTask?.cancel()
        firstFrameTask = nil
        audioPlayer?.muted = true
        audioPlayer = nil
        upload?.cancel()
        upload = nil
        fileCancellation?.cancel()
        fileCancellation = nil

        let client = activeClient
        activeClient = nil
        let demo = demoServer
        demoServer = nil

        if client != nil || demo != nil {
            Task {
                await client?.disconnect()
                await demo?.stop()
            }
        }
    }

    private func clearSession() {
        sessionID = nil
        stopConnection()
        remoteCameraAllowed = false
        sessionCameraID = nil
        cameraError = nil
        remoteMicrophoneAllowed = false
        sessionMicrophoneID = nil
        microphoneError = nil
        uploadPaths = []
        fileStatus = nil
        pasteAfterUpload = false
        explicitFileUpload = nil
        remoteInputAllowed = true
        remoteAudioAllowed = true
        remoteClipboardAllowed = true
        remoteFileTransferAllowed = true
        sessionAudioEnabled = RemoteAudioPreference.defaultValue
        clipboardMode = ClipboardSyncMode.defaultValue
        clipboardFileSyncEnabled = ClipboardFileSyncPreference.defaultValue
        sessionReady = false
        passwordRequested = false
        passwordSaveFailed = false
        showInsecurePrompt = false
        sessionTransport = nil
        sessionQuality = SessionQuality()
        displays = []
        peerSupportsAdaptiveDisplay = false
        peerSupportsHiDPI = false
        peerSupportsDisplaySwitching = true
        peerHostEdition = .full
        peerDeviceID = nil
        peerHostname = ""
        remoteDisplayState = nil
        displayError = nil
        displayRequestID = 0
        frameSequence = 0
        framesInSecond = 0
        lastFrameSize = .zero
        lastLoggedFrame = nil
        clipboardSequence = 0
    }

    // MARK: - Adaptive Display, Quality, Audio, Clipboard, Input

    func sendViewport(
        session id: UUID,
        width: Int,
        height: Int,
        hidpi: RetinaSharpness = .auto,
        clientScale: CGFloat = 1,
        clientPhysicalSize: CGSize = .zero
    ) {
        guard sessionID == id, sessionReady, width > 0, height > 0 else { return }
        displayRequestID += 1
        let reqID = displayRequestID
        displayError = nil

        guard let client = activeClient else { return }
        let effectiveScale: Double
        switch hidpi {
        case .off: effectiveScale = 1.0
        case .on: effectiveScale = 2.0
        case .auto: effectiveScale = max(1.0, Double(clientScale))
        }

        Task { @MainActor [weak self] in
            do {
                let ack = try await client.requestViewportResize(
                    widthPoints: width,
                    heightPoints: height,
                    scaleFactor: effectiveScale
                )
                self?.applyResizeOutcome(
                    session: id,
                    requestID: reqID,
                    error: ack.accepted ? nil : (ack.errorMessage ?? "The virtual display could not resize")
                )
            } catch {
                self?.applyResizeOutcome(session: id, requestID: reqID, error: error.localizedDescription)
            }
        }
    }

    /// Applies an adaptive resize outcome while ensuring stale responses never overwrite newer ones.
    func applyResizeOutcome(session id: UUID, requestID: Int, error: String?) {
        guard sessionID == id else { return }
        guard requestID == 0 || requestID == displayRequestID else { return }
        if let error, !error.isEmpty {
            displayError = LocalizedMessage(error)
        } else if requestID != 0 {
            if lastError == displayError { lastError = nil }
            displayError = nil
        }
    }

    /// Preview/test helper to mark a session connected without opening a network socket.
    func simulatePreviewSessionConnected(session id: UUID, adaptiveDisplay: Bool = true) {
        clearSession()
        sessionID = id
        sessionReady = true
        peerSupportsAdaptiveDisplay = adaptiveDisplay
        peerSupportsHiDPI = adaptiveDisplay
        lastError = nil
        connectionState = "connected"
        core?.registerRemoteSession(self)
    }

    func setFPS(_ fps: Int) {
        let clamped = max(15, min(fps, 120))
        log("target fps updated to \(clamped)")
        guard let client = activeClient else { return }
        Task { try? await client.updateFPS(clamped) }
    }

    func setImageQuality(_ quality: StreamImageQuality) {
        guard let client = activeClient else { return }
        let bps = Self.bitrate(for: quality)
        Task { try? await client.updateBitrate(bps) }
    }

    func setSessionAudioEnabled(_ enabled: Bool) {
        guard sessionID != nil, remoteAudioAllowed else { return }
        sessionAudioEnabled = enabled
        audioPlayer?.muted = !enabled
    }

    private func applyHostInputAvailability(_ availability: HostInputAvailability) {
        if remoteCameraAllowed != availability.camera {
            if !availability.camera { stopSessionCamera() }
            cameraError = nil
            remoteCameraAllowed = availability.camera
        }
        if remoteMicrophoneAllowed != availability.microphone {
            if !availability.microphone { stopSessionMicrophone() }
            microphoneError = nil
            remoteMicrophoneAllowed = availability.microphone
        }
    }

    func selectSessionCamera(id: String?) {
        guard sessionReady, remoteCameraAllowed, cameraSharing != .authorizing,
              !isSelectingCamera, id != sessionCameraID else { return }
        cameraError = nil
        guard let request = cameraRequest, let client = activeClient else {
            sessionCameraID = id
            return
        }
        isSelectingCamera = true
        Task { @MainActor [weak self] in
            guard let self, self.cameraRequest == request else { return }
            do {
                try await client.selectCamera(id: id)
                guard self.cameraRequest == request else { return }
                self.sessionCameraID = id
                self.isSelectingCamera = false
            } catch {
                guard self.cameraRequest == request else { return }
                self.isSelectingCamera = false
                self.cameraError = "camera.error.selection"
            }
        }
    }

    func setSessionCameraEnabled(_ enabled: Bool) {
        cameraError = nil
        if !enabled {
            stopSessionCamera()
            return
        }
        guard sessionReady, remoteCameraAllowed, cameraRequest == nil,
              let client = activeClient else { return }

        let request = UUID()
        cameraRequest = request
        cameraSharing = .authorizing
        let selectedID = sessionCameraID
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

    private func stopSessionCamera() {
        guard cameraRequest != nil else { return }
        cameraRequest = nil
        cameraStartTask?.cancel()
        cameraStartTask = nil
        activeClient?.stopCamera()
        isSelectingCamera = false
        cameraSharing = .off
    }

    private func handleCameraFailure(_ error: Error, request: UUID) {
        guard cameraRequest == request else { return }
        stopSessionCamera()
        guard activeClient?.hostInputAvailability.camera != false else { return }
        switch error as? CameraCaptureError {
        case .permissionDenied:
            cameraError = "camera.error.permission"
        case .locked:
            cameraError = "camera.error.locked"
        case .busy:
            cameraError = "camera.error.busy"
        case .interrupted:
            cameraError = "camera.error.interrupted"
        case .virtualCamera:
            cameraError = "camera.error.virtual"
        default:
            cameraError = "camera.error.generic"
        }
    }

    func selectSessionMicrophone(id: String?) {
        guard sessionReady, remoteMicrophoneAllowed, microphoneSharing != .authorizing,
              !isSelectingMicrophone, id != sessionMicrophoneID else { return }
        microphoneError = nil
        guard let request = microphoneRequest, let client = activeClient else {
            sessionMicrophoneID = id
            return
        }
        isSelectingMicrophone = true
        Task { @MainActor [weak self] in
            guard let self, self.microphoneRequest == request else { return }
            do {
                try await client.selectMicrophone(id: id)
                guard self.microphoneRequest == request else { return }
                self.sessionMicrophoneID = id
                self.isSelectingMicrophone = false
            } catch {
                guard self.microphoneRequest == request else { return }
                self.isSelectingMicrophone = false
                self.microphoneError = "microphone.error.selection"
            }
        }
    }

    func setSessionMicrophoneEnabled(_ enabled: Bool) {
        microphoneError = nil
        if !enabled {
            stopSessionMicrophone()
            return
        }
        guard sessionReady, remoteMicrophoneAllowed, microphoneRequest == nil,
              let client = activeClient else { return }

        let request = UUID()
        microphoneRequest = request
        microphoneSharing = .authorizing
        let selectedID = sessionMicrophoneID
        microphoneStartTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                try await client.startMicrophone(microphoneID: selectedID, onActivityChanged: { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.microphoneRequest == request,
                              self.microphoneSharing != .authorizing, let client = self.activeClient else { return }
                        self.microphoneSharing = client.isMicrophoneCapturing ? .capturing : .waiting
                    }
                }, onFailure: { [weak self] error in
                    Task { @MainActor in self?.handleMicrophoneFailure(error, request: request) }
                })
                guard let self, self.microphoneRequest == request else { return }
                self.microphoneStartTask = nil
                self.microphoneSharing = client.isMicrophoneCapturing ? .capturing : .waiting
            } catch {
                self?.handleMicrophoneFailure(error, request: request)
            }
        }
    }

    private func stopSessionMicrophone() {
        guard microphoneRequest != nil else { return }
        microphoneRequest = nil
        microphoneStartTask?.cancel()
        microphoneStartTask = nil
        activeClient?.stopMicrophone()
        isSelectingMicrophone = false
        microphoneSharing = .off
    }

    private func handleMicrophoneFailure(_ error: Error, request: UUID) {
        guard microphoneRequest == request else { return }
        let underlying = error as NSError
        let phase = microphoneSharing == .authorizing ? "start" : "stream"
        log("microphone.\(phase) failed: \(underlying.domain) (\(underlying.code)) \(error.localizedDescription)")
        stopSessionMicrophone()
        guard activeClient?.hostInputAvailability.microphone != false else { return }
        let captureError = underlying.code == kAudioUnitErr_FormatNotSupported
            ? MicrophoneCaptureError.routeChanged : error as? MicrophoneCaptureError
        switch captureError {
        case .permissionDenied:
            microphoneError = "Allow microphone access for ScreenSwoop in System Settings → Privacy & Security → Microphone."
        case .virtualMicrophone:
            microphoneError = "Select a physical microphone in System Settings → Sound → Input, then try again."
        case .interrupted, .routeChanged:
            microphoneError = "Microphone sharing stopped because the audio input changed or was interrupted. Turn it on again when ready."
        default:
            switch error as? MicrophoneRedirectionError {
            case .locked:
                microphoneError = "Unlock the remote Mac before sharing your microphone."
            case .unavailable:
                microphoneError = "microphone.disabled"
            case .busy:
                microphoneError = "Another session is using the microphone on the remote Mac. Try again when it’s free."
            default:
                microphoneError = "Couldn’t share your microphone. Check that a microphone is connected and try again."
            }
        }
    }

    func setSessionClipboard(mode: ClipboardSyncMode, fileSync: Bool) {
        clipboardMode = mode
        clipboardFileSyncEnabled = fileSync
        if !fileSync || !mode.allowsOutgoing { cancelClipboardFilePaste() }
    }

    func pushClipboard(_ items: [ClipboardWireItem]) {
        guard hasClipboardFocus, let client = activeClient, sessionReady,
              remoteClipboardAllowed, !items.isEmpty else { return }
        clipboardSequence += 1
        let seq = clipboardSequence
        if let textItem = items.first(where: { $0.format == "text" }), let text = textItem.text {
            let payload = ClipboardPayload(kind: .plainText, data: Data(text.utf8), sequence: seq)
            sendClipboard(payload, using: client)
        } else if let imgItem = items.first(where: { $0.format == "image_png" }),
                  let b64 = imgItem.base64,
                  let data = Data(base64Encoded: b64)
        {
            let payload = ClipboardPayload(kind: .pngImage, data: data, sequence: seq)
            sendClipboard(payload, using: client)
        }
    }

    private func sendClipboard(_ payload: ClipboardPayload, using client: SwiftDeskClient) {
        Task { [weak self] in
            guard let self, self.hasClipboardFocus, self.activeClient === client else { return }
            try? await client.sendClipboard(payload)
        }
    }

    func fileHandlers(for session: UUID) -> FileTransferHandlers {
        FileTransferHandlers(allowed: { [weak self] in
            guard let self else { return false }
            return sessionID == session && sessionReady && hasClipboardFocus &&
                remoteFileTransferAllowed && clipboardFileSyncEnabled && clipboardMode.allowsIncoming
        }, uploadAllowed: { [weak self] in
            guard let self else { return false }
            return sessionID == session && sessionReady && (hasClipboardFocus || explicitFileUpload != nil) &&
                remoteFileTransferAllowed && clipboardFileSyncEnabled && clipboardMode.allowsOutgoing
        }, receive: { [weak self] urls in
            guard let self, sessionID == session, sessionReady, hasClipboardFocus,
                  clipboardMode.allowsIncoming, clipboardFileSyncEnabled, remoteFileTransferAllowed,
                  writeRemoteClipboardFiles?(urls) == true else { return false }
            return true
        }, progress: { [weak self] progress in
            guard let self, sessionID == session else { return }
            let status = ClipboardFileProgress(
                active: !progress.finished && !progress.canceled && progress.error == nil,
                percent: progress.totalBytes > 0 ? Double(progress.bytes) / Double(progress.totalBytes) : 0,
                completedBytes: progress.bytes, totalBytes: progress.totalBytes, fileCount: progress.count,
                completedFiles: progress.completed, currentFile: progress.name, isFinished: progress.finished,
                isCanceled: progress.canceled, isFailed: progress.error != nil, error: progress.error)
            fileStatus = status
            onFileProgress?(status)
        })
    }

    @discardableResult
    func pushClipboardFiles(_ paths: [String], paste: Bool = false) -> Bool {
        guard hasClipboardFocus else { return false }
        return startFileUpload(paths, paste: paste, explicit: false)
    }

    /// Only URLs supplied by the drop are uploaded. This does not grant clipboard focus.
    @discardableResult
    func pushDroppedFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy({ $0.isFileURL && !$0.path.isEmpty }) else { return false }
        return startFileUpload(urls.map(\.path), paste: true, explicit: true)
    }

    private func startFileUpload(_ paths: [String], paste: Bool, explicit: Bool) -> Bool {
        guard let client = activeClient, sessionReady, clipboardMode.allowsOutgoing,
              clipboardFileSyncEnabled, remoteFileTransferAllowed, !paths.isEmpty, upload == nil else { return false }
        let explicitID = explicit ? UUID() : nil
        explicitFileUpload = explicitID
        let cancellation = fileCancellation
        uploadPaths = paths
        pasteAfterUpload = paste
        upload = Task { [weak self] in
            defer {
                if let explicitID, self?.explicitFileUpload == explicitID {
                    self?.explicitFileUpload = nil
                }
                if !Task.isCancelled, self?.activeClient === client {
                    self?.upload = nil
                    self?.uploadPaths = []
                    self?.pasteAfterUpload = false
                }
            }
            do {
                await cancellation?.value
                try Task.checkCancellation()
                guard let self, self.activeClient === client,
                      self.hasClipboardFocus || (explicitID != nil && self.explicitFileUpload == explicitID)
                else { return }
                try await client.sendFiles(paths.map { URL(fileURLWithPath: $0) })
                guard !Task.isCancelled, self.activeClient === client else { return }
                if self.pasteAfterUpload { self.pasteFiles(client, explicitID: explicitID) }
            } catch {
                if !Task.isCancelled { self?.log("File transfer: " + error.localizedDescription) }
            }
        }
        return true
    }

    func deferFilePasteIfNeeded(_ paths: [String]) -> Bool {
        guard hasClipboardFocus, upload != nil else { return false }
        if uploadPaths != paths {
            cancelClipboardFilePaste()
            return false
        }
        pasteAfterUpload = true
        return true
    }

    private func pasteFiles(_ client: SwiftDeskClient, explicitID: UUID?) {
        guard hasClipboardFocus || (explicitID != nil && explicitFileUpload == explicitID),
              remoteInputAllowed, remoteDisplayState?.screenLocked != true,
              clipboardFileSyncEnabled, clipboardMode.allowsOutgoing else { return }
        client.enqueueInput(.keyDown(keyCode: 9, modifiers: .command, characters: nil))
        client.enqueueInput(.keyUp(keyCode: 9, modifiers: .command))
    }

    func fetchClipboardFileStatus() async -> ClipboardFileProgress? { fileStatus }

    func cancelClipboardFilePaste() {
        upload?.cancel()
        upload = nil
        uploadPaths = []
        pasteAfterUpload = false
        explicitFileUpload = nil
        if let client = activeClient {
            let previous = fileCancellation
            fileCancellation = Task {
                await previous?.value
                await client.cancelFiles()
            }
        }
    }

    @discardableResult
    func sendInput(_ event: [String: Any]) -> Bool {
        guard sessionReady, remoteInputAllowed, let client = activeClient else { return false }
        guard let translated = translateInputEvent(event) else { return false }
        client.enqueueInput(translated, lockScreenOnly: remoteDisplayState?.screenLocked == true)
        return true
    }

    func useRemotePhysicalDisplay(_ id: UInt32? = nil) {
        guard let client = activeClient, sessionReady else { return }
        let target = id ?? displays.first { $0.isPrimary && !$0.isVirtual }?.displayID ?? 0
        displayRequestID += 1
        Task {
            do { try await client.selectDisplay(target) }
            catch { if activeClient === client { displayError = LocalizedMessage(error.localizedDescription) } }
        }
    }

    private func applyDisplayList(_ list: [DisplayDescriptor]) {
        let active = list.first { $0.isActive == true } ?? list.first { $0.isPrimary } ?? list.first
        displays = list.map(PeerDisplay.init)
        remoteDisplayState = RemoteDisplayState(
            current: Int(active?.id ?? 0),
            virtualDisplayID: list.first { $0.isVirtual }?.name ?? "",
            screenLocked: active?.showsLockScreen == true,
            physicalDisplaysDisabled: list.contains { !$0.isVirtual && $0.isDisabled == true },
            deferred: false
        )
    }

    // MARK: - Private Helpers

    // Keep this deadline independent of ping and keyframe writes. Both can hang
    // while a relay connection is still alive but no picture is arriving.
    func watchFirstFrame(for id: UUID, retryAfter: Duration = .seconds(3),
                         timeout: Duration = .seconds(20)) {
        firstFrameTask?.cancel()
        guard lastFrameSize == .zero else { return }
        firstFrameTask = Task { [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            for delay in [retryAfter, retryAfter * 3, timeout] {
                do { try await clock.sleep(until: start + min(delay, timeout)) }
                catch { return }
                guard let self, !Task.isCancelled, self.sessionID == id,
                      self.lastFrameSize == .zero else { return }
                if delay >= timeout || clock.now >= start + timeout {
                    self.log("Timed out waiting for first decoded video frame")
                    self.finishSession(
                        state: "failed",
                        error: "Timed out waiting for the remote screen. Please reconnect.",
                        notify: true
                    )
                    return
                }
                if let client = self.activeClient {
                    Task { try? await client.requestKeyframe() }
                }
            }
        }
    }

    private func handleDecodedFrame(_ decoded: DecodedVideoFrame, session: UUID) {
        guard sessionID == session else { return }
        if firstFrameTask != nil {
            firstFrameTask?.cancel()
            firstFrameTask = nil
        }
        frameSequence &+= 1
        framesInSecond += 1
        lastFrameSize = CGSize(width: decoded.width, height: decoded.height)

        let rowBytes = CVPixelBufferGetBytesPerRow(decoded.pixelBuffer)
        let frame = VideoFrame(
            session: session,
            display: remoteDisplayState?.current ?? 0,
            displayName: displays.first { $0.id == remoteDisplayState?.current }?.name ?? "",
            width: decoded.width,
            height: decoded.height,
            stride: rowBytes,
            seq: frameSequence,
            data: Data(),
            pixelBuffer: decoded.pixelBuffer
        )
        onFrame?(frame)
    }

    private func handleRemoteCursorShape(_ shape: CursorShape) {
        if let rgba = shape.rgba {
            let data = RemoteCursorData(
                id: shape.id,
                width: shape.width,
                height: shape.height,
                hotX: shape.hotX,
                hotY: shape.hotY,
                scale: shape.scale,
                rgba: rgba
            )
            onCursorData?(data)
        } else {
            onCursorID?(shape.id)
        }
    }

    private func handleRemoteClipboard(_ payload: ClipboardPayload) {
        guard sessionReady, hasClipboardFocus, clipboardMode.allowsIncoming, remoteClipboardAllowed else { return }
        switch payload.kind {
        case .plainText:
            if let text = String(data: payload.data, encoding: .utf8) {
                onRemoteClipboard?([ClipboardWireItem(format: "text", text: text)])
            }
        case .pngImage:
            onRemoteClipboard?([ClipboardWireItem(format: "image_png", base64: payload.data.base64EncodedString())])
        }
    }

    private func startStatsLoop(for id: UUID, client: SwiftDeskClient) {
        statsTask?.cancel()
        statsTask = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            var lastTick = clock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.sessionID == id else { return }
                let now = clock.now
                let elapsed = lastTick.duration(to: now)
                lastTick = now
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                let rawFrames = self.framesInSecond
                self.framesInSecond = 0
                let receivedBytes = client.takeReceivedByteCount()
                let fps = elapsedSeconds > 0.1 ? Int((Double(rawFrames) / elapsedSeconds).rounded()) : rawFrames
                let bytesPerSec = elapsedSeconds > 0.1 ? Double(receivedBytes) / elapsedSeconds : Double(receivedBytes)
                let speedText = Self.formatSpeed(bytesPerSecond: bytesPerSec)
                let delayMs = (try? await client.ping()).map { max(1, Int($0.rounded())) }
                guard !Task.isCancelled, self.sessionID == id else { return }
                let displayKey = String(self.remoteDisplayState?.current ?? 0)
                self.sessionQuality = SessionQuality(
                    fps: [displayKey: fps],
                    speed: speedText,
                    delay: delayMs ?? self.sessionQuality.delay,
                    codec: "HEVC"
                )
            }
        }
    }

    /// Translates UI input event dictionaries into typed `SwiftDeskKit.RemoteInputEvent` values.
    func translateInputEvent(_ dict: [String: Any]) -> RemoteInputEvent? {
        guard let type = dict["type"] as? String else { return nil }
        let mods = parseModifiers(dict)
        let refW = max(1.0, lastFrameSize.width > 0 ? lastFrameSize.width : Double(displays.first?.width ?? 1))
        let refH = max(1.0, lastFrameSize.height > 0 ? lastFrameSize.height : Double(displays.first?.height ?? 1))

        switch type {
        case "mouse_move":
            let x = Double(dict["x"] as? Int ?? 0) / refW
            let y = Double(dict["y"] as? Int ?? 0) / refH
            return .mouseMove(x: x, y: y)

        case "mouse_button":
            let x = Double(dict["x"] as? Int ?? 0) / refW
            let y = Double(dict["y"] as? Int ?? 0) / refH
            let btn = parseMouseButton(dict["button"] as? String ?? "left")
            let down = dict["down"] as? Bool ?? true
            let clickCount = max(1, dict["click_count"] as? Int ?? 1)
            return down ? .mouseDown(button: btn, x: x, y: y, clickCount: clickCount) : .mouseUp(button: btn, x: x, y: y)

        case "mouse_wheel":
            let dx = Double(dict["dx"] as? Int ?? 0)
            let dy = Double(dict["dy"] as? Int ?? 0)
            let precise = dict["precise"] as? Bool ?? true
            return .scroll(deltaX: dx, deltaY: dy, isPrecise: precise)

        case "key":
            guard let rawCode = dict["chr"] as? Int ?? dict["code"] as? Int ?? dict["key_code"] as? Int else {
                if let text = dict["unicode"] as? String, !text.isEmpty {
                    return .textInput(text: text)
                }
                return nil
            }
            let code = UInt16(clamping: rawCode)
            let down = dict["down"] as? Bool ?? true
            return down ? .keyDown(keyCode: code, modifiers: mods, characters: nil) : .keyUp(keyCode: code, modifiers: mods)

        case "unicode", "text":
            if let text = dict["text"] as? String, !text.isEmpty {
                return .textInput(text: text)
            }
            return nil

        default:
            return nil
        }
    }

    private func parseMouseButton(_ raw: String) -> RemoteInputEvent.MouseButton {
        switch raw.lowercased() {
        case "right": return .right
        case "middle", "wheel": return .middle
        default: return .left
        }
    }

    private func parseModifiers(_ dict: [String: Any]) -> RemoteInputEvent.Modifiers {
        var mods: RemoteInputEvent.Modifiers = []
        if dict["shift"] as? Bool == true { mods.insert(.shift) }
        if dict["ctrl"] as? Bool == true { mods.insert(.control) }
        if dict["alt"] as? Bool == true { mods.insert(.option) }
        if dict["command"] as? Bool == true { mods.insert(.command) }
        if dict["capslock"] as? Bool == true { mods.insert(.capsLock) }
        return mods
    }

    static func formatSpeed(bytesPerSecond: Double) -> String {
        let clamped = max(0.0, bytesPerSecond)
        if clamped < 1024 {
            return "\(Int(clamped.rounded())) B/s"
        } else if clamped < 1024 * 1024 {
            return "\(Int((clamped / 1024.0).rounded())) KB/s"
        } else {
            return String(format: "%.1f MB/s", clamped / (1024.0 * 1024.0))
        }
    }

    private static func bitrate(for quality: StreamImageQuality) -> Int {
        switch quality {
        case .best: return 24_000_000      // 24 Mbps (~3.0 MB/s, ideal for LAN / fiber)
        case .balanced: return 8_000_000   // 8 Mbps  (~1.0 MB/s, crisp Retina on WAN)
        case .low: return 2_500_000        // 2.5 Mbps (~312 KB/s, smooth on tight WAN / mobile)
        }
    }

    private static func parseEndpoint(_ address: String) throws -> NWEndpoint {
        // Support IPv6 [host]:port, host:port, or plain host/IP (default port 24800).
        if address.hasPrefix("["), let closeIdx = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<closeIdx])
            let after = address[address.index(after: closeIdx)...]
            let portVal: UInt16
            if after.hasPrefix(":"), let parsed = UInt16(after.dropFirst()) {
                portVal = parsed
            } else {
                portVal = SwiftDeskProtocol.defaultPort
            }
            return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: portVal)!)
        }

        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let portVal = UInt16(parts[1]), portVal > 0 {
            return .hostPort(host: NWEndpoint.Host(String(parts[0])), port: NWEndpoint.Port(rawValue: portVal)!)
        }
        return .hostPort(
            host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: SwiftDeskProtocol.defaultPort)!
        )
    }
}
