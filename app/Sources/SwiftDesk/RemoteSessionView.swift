// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import AVFoundation
import Combine
import ScreenSwoopCommon
import SwiftDeskClient
import SwiftDeskCore
import SwiftUI

/// Holds the newest decoded frame and delivers it directly to the Metal renderer.
/// Avoids publishing every frame through SwiftUI state so 60–120 Hz video never
/// triggers view-tree diffing or `updateNSView`.
final class FrameSink {
    private(set) var seq: UInt32 = 0
    private(set) var latest: VideoFrame?
    var onDirectFrame: ((VideoFrame?) -> Void)?

    func push(_ frame: VideoFrame) {
        latest = frame
        seq = frame.seq
        onDirectFrame?(frame)
    }

    func clear() {
        latest = nil
        seq = 0
        onDirectFrame?(nil)
    }

    static func desktopOrigin(for frame: VideoFrame, displays: [PeerDisplay], selectedDisplay: Int?) -> CGPoint? {
        guard frame.width > 0, frame.height > 0 else { return nil }
        if let display = displays.first(where: { $0.id == frame.display }),
           selectedDisplay == nil || selectedDisplay == frame.display {
            if frame.displayName.isEmpty || frame.displayName == display.name {
                return CGPoint(x: display.x, y: display.y)
            }
        }
        // SwiftDeskKit normalizes pointer events relative to the streamed frame bounds,
        // so fall back to (0, 0) if the display list was empty (e.g. waking from display sleep)
        // or after switching to an adaptive virtual display.
        return .zero
    }

    func desktopOrigin(displays: [PeerDisplay], selectedDisplay: Int?) -> CGPoint? {
        guard let frame = latest else { return nil }
        return Self.desktopOrigin(for: frame, displays: displays, selectedDisplay: selectedDisplay)
    }
}

private func storedSessionOption<T: RawRepresentable>(_ key: String, fallback: T) -> T where T.RawValue == String {
    guard let raw = UserDefaults.standard.string(forKey: key), let value = T(rawValue: raw) else { return fallback }
    return value
}

struct RemoteSessionView: View {
    @ObservedObject var session: RemoteSession
    @ObservedObject var windowChrome: WindowChromeState
    let request: RemoteConnectionRequest
    let onConnected: () -> Void
    let onDisconnect: () -> Void

    private enum DisplaySelection: Hashable {
        case adaptive
        case primary
        case physical(UInt32)
    }

    private struct FrameFormat: Equatable {
        let width: Int
        let height: Int
        let display: Int
    }

    private struct ViewportRequest: Equatable {
        let size: CGSize
        let hidpi: RetinaSharpness
        let scalePct: Int
        let physicalWidth: Int
        let physicalHeight: Int
    }

    @StateObject private var topBar = SessionTopBarController()
    @StateObject private var clipboard = ClipboardBridge()
    @State private var frames = FrameSink()
    @State private var cursors = CursorSink()
    @State private var frameFormat: FrameFormat?
    @State private var showsSessionControls = false
    @State private var sessionControlsHeight: CGFloat?
    @State private var localMicrophones: [MicrophoneDevice] = []
    @State private var localCameras: [CameraDevice] = []
    @State private var remoteViewSize: CGSize = .zero
    @State private var viewportTask: Task<Void, Never>?
    @State private var requestedViewport: ViewportRequest?
    // Follow General settings until the user overrides an option in this window.
    @AppStorage(AdaptiveResolution.storageKey) private var defaultResolution = AdaptiveResolution.defaultPreset
    @AppStorage(RetinaSharpness.storageKey) private var defaultSharpness = RetinaSharpness.auto
    @AppStorage(StreamImageQuality.storageKey) private var defaultQuality = StreamImageQuality.balanced
    @State private var resolutionOverride: AdaptiveResolution?
    @State private var sharpnessOverride: RetinaSharpness?
    @State private var qualityOverride: StreamImageQuality?
    private var adaptiveResolution: AdaptiveResolution { resolutionOverride ?? defaultResolution }
    private var retinaSharpness: RetinaSharpness { sharpnessOverride ?? defaultSharpness }
    private var imageQuality: StreamImageQuality { qualityOverride ?? defaultQuality }
    @State private var defaultRemoteAudioEnabled = UserDefaults.standard.object(forKey: RemoteAudioPreference.storageKey) as? Bool ?? RemoteAudioPreference.defaultValue
    @State private var defaultClipboardMode = storedSessionOption(ClipboardSyncMode.storageKey, fallback: ClipboardSyncMode.defaultValue)
    @State private var defaultClipboardFileSync = UserDefaults.standard.object(forKey: ClipboardFileSyncPreference.storageKey) as? Bool ?? ClipboardFileSyncPreference.defaultValue
    @State private var targetFrameRate = UserDefaults.standard.integer(forKey: "targetFrameRate")
    @State private var selfTestStarted = false
    @State private var started = false
    @State private var retryPassword = ""
    @State private var retryUsesSavedPassword = false
    @State private var password = ""
    @State private var passwordFocused = false
    @State private var passwordRevealed = false
    @State private var selectedDisplay: DisplaySelection = .adaptive
    @State private var systemShortcutsCaptured = SystemShortcutCaptureAccess.canAttemptEventTap
    @Environment(\.displayScale) private var displayScale
    @Environment(\.l10n) private var l10n

    private var showsDesktop: Bool { frameFormat != nil && session.sessionID != nil }

    private var sessionTitle: String {
        let host = session.peerHostname.isEmpty ? session.peerID : session.peerHostname
        guard let display = session.displays.first(where: { $0.id == session.remoteDisplayState?.current }),
              session.displays.count > 1 else { return host }
        let title = display.isVirtual ? l10n("Fit to window") : display.isPrimary ? l10n("Main physical display") : display.name
        return "\(host) · \(title)"
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showsDesktop, let sessionID = session.sessionID {
                    RemoteDesktopView(
                        frames: frames,
                        cursors: cursors,
                        displays: session.displays,
                        selectedDisplay: session.remoteDisplayState?.current,
                        acceptsKeyboardInput: session.sessionReady && session.remoteInputAllowed && !showsSessionControls,
                        isTopBarVisible: topBar.isVisible || session.microphoneSharing.isEnabled
                            || session.cameraSharing.isEnabled,
                        onTopTriggerZoneChange: { hovering in
                            topBar.setTriggerZoneHover(hovering)
                        },
                        onCanvasInteraction: {
                            topBar.dismissImmediatelyIfUnpinned()
                        },
                        onFocusChange: { focused in
                            clipboard.setWindowFocused(focused)
                        },
                        onWillPaste: {
                            clipboard.prepareForRemotePaste()
                        },
                        onDropFiles: { clipboard.dropFiles($0) },
                        onPasteAsKeystrokes: {
                            clipboard.pasteLocalTextAsKeystrokes()
                        },
                        onSystemShortcutCaptureChange: { captured in
                            systemShortcutsCaptured = captured
                        },
                        onInput: { event in
                            guard session.sessionID == sessionID, session.sessionReady else { return false }
                            return session.sendInput(event)
                        },
                        topBar: {
                            VStack(spacing: 6) {
                                SessionTopBar(
                                    controller: topBar,
                                    hostTitle: sessionTitle,
                                    availableWidth: geometry.size.width,
                                    connectionHelp: l10n.message(session.connectionMessage),
                                    isSessionReady: session.sessionReady,
                                    isFullScreen: windowChrome.isFullScreen,
                                    remoteInputAllowed: session.remoteInputAllowed,
                                    remoteAudioAllowed: session.remoteAudioAllowed,
                                    sessionAudioEnabled: session.sessionAudioEnabled,
                                    audioTitle: audioToolbarTitle,
                                    audioHelp: audioToolbarHelp,
                                    remoteMicrophoneAllowed: session.remoteMicrophoneAllowed,
                                    microphoneSharing: session.microphoneSharing,
                                    onSetMicrophoneEnabled: { session.setSessionMicrophoneEnabled($0) },
                                    remoteCameraAllowed: session.remoteCameraAllowed,
                                    cameraSharing: session.cameraSharing,
                                    onSetCameraEnabled: { session.setSessionCameraEnabled($0) },
                                    hasAlert: session.lastError != nil || session.displayError != nil
                                        || session.microphoneError != nil || session.cameraError != nil,
                                    showsSessionControls: $showsSessionControls,
                                    onToggleAudio: { session.setSessionAudioEnabled(!session.sessionAudioEnabled) },
                                    onCloseWindow: { windowChrome.closeWindow() },
                                    onMinimize: { windowChrome.minimize() },
                                    onToggleFullScreen: { windowChrome.toggleFullScreen() },
                                    onDisconnect: onDisconnect,
                                    popoverContent: { sessionControls }
                                )
                                clipboardHUD
                            }
                            .environment(\.l10n, l10n)
                            .tint(DeskStyle.accent)
                        },
                        leadingOverlay: {
                            if selectedDisplay == .adaptive, session.displayError != nil {
                                HStack(spacing: 10) {
                                    Label(l10n("Couldn’t fit the remote screen"), systemImage: "exclamationmark.circle")
                                    Button(l10n("Retry")) { retryViewport() }
                                        .disabled(session.remoteDisplayState?.screenLocked == true)
                                }
                                .font(DeskStyle.detail).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                                .padding(12)
                                .environment(\.l10n, l10n)
                            }
                        }
                    )
                    .id(sessionID)
                    .alert(l10n("Microphone"), isPresented: Binding(
                        get: { session.microphoneError != nil && !showsSessionControls },
                        set: { if !$0 { session.microphoneError = nil } }
                    )) {
                        Button(l10n("OK")) { session.microphoneError = nil }
                    } message: {
                        if let error = session.microphoneError { Text(l10n.message(error)) }
                    }
                    .alert(l10n("camera.title"), isPresented: Binding(
                        get: { session.cameraError != nil && !showsSessionControls },
                        set: { if !$0 { session.cameraError = nil } }
                    )) {
                        Button(l10n("OK")) { session.cameraError = nil }
                    } message: {
                        if let error = session.cameraError { Text(l10n.message(error)) }
                    }

                } else {
                    connectionPanel
                }
            }
            .onChange(of: geometry.size, initial: true) { _, size in
                remoteViewSize = size
                requestViewport()
            }
        }
        .frame(minWidth: 380, minHeight: 260)
        .ignoresSafeArea(.all, edges: showsDesktop ? .all : [])
        .toolbarBackground(showsDesktop ? .hidden : .automatic, for: .windowToolbar)
        .onChange(of: showsDesktop, initial: true) { _, connected in
            windowChrome.isImmersive = connected
            if connected { topBar.peek() } else { topBar.reset() }
        }
        .onAppear { installAndStart() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            session.setSessionCameraEnabled(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === windowChrome.window else { return }
            session.setSessionCameraEnabled(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === windowChrome.window else { return }
            refreshDisplaySettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeBackingPropertiesNotification)) { notification in
            guard let window = notification.object as? NSWindow, window === windowChrome.window else { return }
            refreshDisplaySettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            refreshDisplaySettings()
        }
        .onDisappear {
            session.setSessionCameraEnabled(false)
            session.setSessionMicrophoneEnabled(false)
            resetViewportRequest()
            clipboard.detach()
            retryPassword = ""
            password = ""
            session.onFrame = nil
            session.onCursorData = nil
            session.onCursorID = nil
            session.onConnected = nil
            session.onSessionClosed = nil
        }
        .onChange(of: adaptiveResolution) { _, _ in requestViewport(immediate: true) }
        .onChange(of: retinaSharpness) { _, _ in requestViewport(immediate: true) }
        .onChange(of: imageQuality) { _, quality in
            if session.sessionReady { session.setImageQuality(quality) }
        }
        .onChange(of: targetFrameRate) { _, value in
            UserDefaults.standard.set(value, forKey: "targetFrameRate")
            if session.sessionReady { session.setFPS(effectiveTargetFPS()) }
        }
        .onChange(of: session.peerSupportsAdaptiveDisplay) { _, supported in
            if supported { retryViewport() }
            else if selectedDisplay == .adaptive { selectedDisplay = .primary }
        }
        .onChange(of: session.displayError) { _, error in
            if error != nil { requestedViewport = nil }
        }
        .onChange(of: displayScale) { _, _ in refreshDisplaySettings() }
        .onChange(of: session.passwordRequested) { _, needed in
            if needed {
                retryPassword = ""
                password = ""
                passwordRevealed = false
                passwordFocused = true
            }
        }
        .alert(l10n("Couldn’t save the password to your keychain."), isPresented: $session.passwordSaveFailed) {
            Button(l10n("OK")) {}
        }
        .onChange(of: selectedDisplay) { _, selection in
            resetViewportRequest()
            guard session.sessionReady else { return }
            switch selection {
            case .adaptive: requestViewport(immediate: true)
            case .primary: session.useRemotePhysicalDisplay()
            case .physical(let id): session.useRemotePhysicalDisplay(id)
            }
        }
    }

    private var connectionPanel: some View {
        let failed = session.connectionState == "failed" || session.connectionState == "error"
            || session.connectionState == "closed" || (session.lastError != nil && !session.passwordRequested)
        return GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 14) {
                    ZStack {
                        Circle().fill(DeskStyle.accent.opacity(0.12)).frame(width: 60, height: 60)
                        Image(systemName: session.passwordRequested ? "lock.shield" : failed ? "exclamationmark.circle" : "display")
                            .font(.system(size: 25, weight: .medium))
                            .foregroundStyle(DeskStyle.accent)
                    }
                    VStack(spacing: 5) {
                        Text(session.passwordRequested ? l10n("Connection password")
                             : failed ? l10n("Connection Error")
                             : session.sessionReady ? l10n("Waiting for the remote screen…")
                             : l10n("Connecting to %@…", request.peer))
                            .font(.system(size: 21, weight: .semibold, design: .rounded))
                            .multilineTextAlignment(.center)
                        if session.passwordRequested || failed || session.sessionReady {
                            Text(request.peer)
                                .font(DeskStyle.body)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .multilineTextAlignment(.center)
                        }
                    }
                    if session.passwordRequested {
                        HStack(spacing: 8) {
                            ConnectionPasswordField(
                                prompt: l10n("Password"),
                                text: $password,
                                revealed: passwordRevealed,
                                isFocused: $passwordFocused,
                                onSubmit: { if !password.isEmpty { retryConnection() } }
                            )
                            Button {
                                passwordRevealed.toggle()
                            } label: {
                                Image(systemName: passwordRevealed ? "eye.slash" : "eye")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(l10n(passwordRevealed ? "Hide password" : "Show password"))
                            .accessibilityLabel(l10n(passwordRevealed ? "Hide password" : "Show password"))
                        }
                        .controlSize(.large)
                        if request.recordHost {
                            Toggle(l10n("Remember password"), isOn: $session.rememberPassword)
                                .toggleStyle(.checkbox)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if !failed {
                        ProgressView().controlSize(.small)
                    }
                    if let error = session.lastError, !error.isEmpty {
                        Text(l10n.message(error))
                            .font(DeskStyle.detail)
                            .foregroundStyle(session.passwordRequested ? Color.secondary : Color.orange)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    } else if session.sessionReady {
                        Text(l10n("If no picture appears, check Screen Recording permission on the remote Mac under Share This Mac."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        Button(l10n("Cancel"), action: onDisconnect)
                            .keyboardShortcut(.cancelAction)
                        if session.passwordRequested || failed {
                            Button(l10n(session.passwordRequested ? "Try Again" : "Retry"), action: retryConnection)
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                                .disabled(session.passwordRequested && password.isEmpty)
                        }
                    }
                    .controlSize(.large)
                    .padding(.top, 4)
                }
                .frame(maxWidth: 320)
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func installAndStart() {
        guard !started else { return }
        started = true
        session.rememberPassword = request.rememberPassword
        session.onFrame = { frame in
            frames.push(frame)
            let format = FrameFormat(width: frame.width, height: frame.height, display: frame.display)
            if format != frameFormat { frameFormat = format }
            session.noteFrame(width: frame.width, height: frame.height)
        }
        session.onCursorData = { data in
            cursors.apply(data: data)
        }
        session.onCursorID = { id in
            cursors.select(id: id)
        }

        session.onSessionClosed = {
            clipboard.detach()
            frames.clear()
            cursors.reset()
            frameFormat = nil
            showsSessionControls = false
            resetViewportRequest()
            selectedDisplay = .adaptive
            if session.lastError == nil && session.connectionState == "closed" {
                onDisconnect()
            }
        }
        session.onConnected = {
            // Resolve any alias before sending display changes to an already open Mac.
            onConnected()
            guard session.sessionReady else { return }
            retryUsesSavedPassword = retryUsesSavedPassword
                || (session.rememberPassword && !retryPassword.isEmpty && !session.passwordSaveFailed)
            retryPassword = ""
            resetViewportRequest()
            session.setFPS(effectiveTargetFPS())
            session.setImageQuality(imageQuality)
            clipboard.attach(to: session)
            if session.peerSupportsAdaptiveDisplay {
                selectedDisplay = .adaptive
                requestViewport(immediate: true)
            } else {
                selectedDisplay = .primary
            }
        }
        retryPassword = request.takePassword()
        retryUsesSavedPassword = request.useSavedPassword
        startConnection(password: retryPassword, useSavedPassword: retryUsesSavedPassword)
        #if DEBUG
        if CommandLine.arguments.contains("--local-test") { runLocalSelfTest() }
        #endif
    }

    private func startConnection(password: String, useSavedPassword: Bool) {
        session.startSession(
            peer: request.peer,
            password: password,
            rememberPassword: request.recordHost && session.rememberPassword,
            useSavedPassword: useSavedPassword,
            forceRelay: request.forceRelay,
            audioEnabled: defaultRemoteAudioEnabled,
            clipboardMode: defaultClipboardMode,
            fileCopyPaste: defaultClipboardFileSync,
            imageQuality: imageQuality,
            targetFPS: effectiveTargetFPS()
        )
    }

    private func retryConnection() {
        if session.passwordRequested {
            retryPassword = password
            retryUsesSavedPassword = false
        }
        password = ""
        passwordRevealed = false
        passwordFocused = false
        startConnection(password: retryPassword, useSavedPassword: retryUsesSavedPassword)
    }

    private var sessionControls: some View {
        // Device menus and translated status messages can make this popover
        // taller than a laptop's usable screen. Scroll only when needed.
        let screen = windowChrome.window?.screen ?? NSScreen.main
        let limit = max(280, (screen?.visibleFrame.height ?? 800) - 110)
        return ScrollView {
            sessionControlsForm
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: {
                    sessionControlsHeight = $0
                }
        }
        .frame(width: 332, height: min(sessionControlsHeight ?? limit, limit))
        .onAppear(perform: refreshLocalMediaDevices)
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
            .merge(with: NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification))
            .receive(on: DispatchQueue.main)) { _ in
                refreshLocalMediaDevices()
            }
    }

    private var sessionControlsForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Session Controls")).font(DeskStyle.sectionTitle)

            VStack(alignment: .leading, spacing: 8) {
                Picker(l10n("Remote display"), selection: $selectedDisplay) {
                    if session.peerSupportsAdaptiveDisplay {
                        Text(l10n("Fit to window")).tag(DisplaySelection.adaptive)
                    }
                    Text(l10n("Main physical display")).tag(DisplaySelection.primary)
                    if session.peerSupportsDisplaySwitching {
                        ForEach(session.displays) { display in
                            if !display.isVirtual && !display.isPrimary {
                                Text("\(display.name) · \(display.width) × \(display.height)")
                                    .tag(DisplaySelection.physical(display.displayID))
                            }
                        }
                    }
                }
                .disabled(!session.sessionReady || session.remoteDisplayState?.screenLocked == true)

                if !session.peerSupportsAdaptiveDisplay {
                    Label(l10n("Adaptive display is not supported by this host."), systemImage: "display")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let format = frameFormat {
                    let isRetina = session.displays.contains { $0.id == format.display && $0.scale > 1.5 }
                    let resolutionText = isRetina
                        ? l10n("%@ × %@ px · Retina", String(format.width), String(format.height))
                        : "\(format.width) × \(format.height) px"
                    LabeledContent(l10n("Resolution"), value: resolutionText)
                        .monospacedDigit()
                }
                if selectedDisplay == .adaptive, session.peerSupportsAdaptiveDisplay {
                    AdaptiveResolutionPicker(selection: Binding(get: { adaptiveResolution }, set: { resolutionOverride = $0 }))
                        .disabled(!session.sessionReady || !session.remoteInputAllowed)

                    if session.peerSupportsHiDPI {
                        Picker(l10n("Retina HiDPI"), selection: Binding(get: { retinaSharpness }, set: { sharpnessOverride = $0 })) {
                            ForEach(RetinaSharpness.allCases) { mode in
                                Text(l10n(mode.title)).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(!session.sessionReady || !session.remoteInputAllowed || session.remoteDisplayState?.screenLocked == true)
                        .help(l10n("Automatically uses crisp 2× Retina rendering on Retina screens when bandwidth and host load allow."))
                    }

                    Button(l10n("Fit to Window Again")) { retryViewport() }
                        .disabled(!session.sessionReady || session.remoteDisplayState?.screenLocked == true)
                }
                Picker(l10n("Image quality"), selection: Binding(get: { imageQuality }, set: { qualityOverride = $0 })) {
                    ForEach(StreamImageQuality.allCases) { quality in
                        Text(l10n(quality.title)).tag(quality)
                    }
                }
                .disabled(!session.sessionReady)

                Picker(l10n("Frame rate"), selection: $targetFrameRate) {
                    Text(l10n("Auto (%@ fps)", String(displayRefreshRate()))).tag(0)
                    Text(l10n("%@ fps", "120")).tag(120)
                    Text(l10n("%@ fps", "60")).tag(60)
                    Text(l10n("%@ fps", "30")).tag(30)
                }
                .disabled(!session.sessionReady)

                Toggle(
                    l10n("Remote audio"),
                    isOn: Binding(
                        get: { session.remoteAudioAllowed && session.sessionAudioEnabled },
                        set: { session.setSessionAudioEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .disabled(!session.sessionReady || !session.remoteAudioAllowed)
                if !session.remoteAudioAllowed {
                    Label(l10n("Audio is disabled by the remote Mac."), systemImage: "speaker.slash")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: Binding(
                    get: { session.microphoneSharing.isEnabled },
                    set: { session.setSessionMicrophoneEnabled($0) }
                )) {
                    Label(l10n("Share Microphone"), systemImage: session.microphoneSharing.isCapturing ? "mic.fill" : "mic")
                }
                .toggleStyle(.switch)
                .disabled(!session.sessionReady || !session.remoteMicrophoneAllowed)
                .accessibilityHint(l10n(session.microphoneSharing.statusKey(for: "microphone")))

                if session.remoteMicrophoneAllowed {
                    Picker(l10n("microphone.device"), selection: Binding(
                        get: { session.sessionMicrophoneID },
                        set: { session.selectSessionMicrophone(id: $0) }
                    )) {
                        Text(l10n("Default")).tag(nil as String?)
                        ForEach(localMicrophones) { device in
                            Text(verbatim: device.name).tag(Optional(device.id))
                        }
                        if let id = session.sessionMicrophoneID, !localMicrophones.contains(where: { $0.id == id }) {
                            Text(l10n("Unavailable")).tag(Optional(id))
                        }
                    }
                    .disabled(!session.sessionReady || session.microphoneSharing == .authorizing || session.isSelectingMicrophone)
                    .accessibilityIdentifier("session.microphone.device")
                }
                if let error = session.microphoneError {
                    Text(l10n.message(error))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(l10n(!session.remoteMicrophoneAllowed
                              ? "microphone.disabled"
                              : session.microphoneSharing.statusKey(for: "microphone")))
                        .font(DeskStyle.detail)
                        .foregroundStyle(session.microphoneSharing.isCapturing ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(isOn: Binding(
                    get: { session.cameraSharing.isEnabled },
                    set: { session.setSessionCameraEnabled($0) }
                )) {
                    Label(l10n("camera.share"), systemImage: session.cameraSharing.isCapturing ? "video.fill" : "video")
                }
                .toggleStyle(.switch)
                .disabled(!session.sessionReady || !session.remoteCameraAllowed)
                .accessibilityHint(l10n(session.cameraSharing.statusKey(for: "camera")))
                .accessibilityIdentifier("session.camera.share")

                if session.remoteCameraAllowed {
                    Picker(l10n("camera.device"), selection: Binding(
                        get: { session.sessionCameraID },
                        set: { session.selectSessionCamera(id: $0) }
                    )) {
                        Text(l10n("Default")).tag(nil as String?)
                        ForEach(localCameras) { device in
                            Text(verbatim: device.name).tag(Optional(device.id))
                        }
                        if let id = session.sessionCameraID, !localCameras.contains(where: { $0.id == id }) {
                            Text(l10n("Unavailable")).tag(Optional(id))
                        }
                    }
                    .disabled(!session.sessionReady || session.cameraSharing == .authorizing || session.isSelectingCamera)
                    .accessibilityIdentifier("session.camera.device")
                }
                Group {
                    if let error = session.cameraError {
                        Text(l10n.message(error)).foregroundStyle(.orange)
                    } else if !session.remoteCameraAllowed {
                        Text(l10n("camera.disabled"))
                    } else {
                        Text(l10n(session.cameraSharing.statusKey(for: "camera")))
                            .foregroundStyle(session.cameraSharing.isCapturing ? Color.red : Color.secondary)
                    }
                }
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Picker(
                    l10n("Clipboard"),
                    selection: Binding(
                        get: { session.remoteClipboardAllowed ? session.clipboardMode : .off },
                        set: { mode in
                            defaultClipboardMode = mode
                            UserDefaults.standard.set(mode.rawValue, forKey: ClipboardSyncMode.storageKey)
                            session.setSessionClipboard(mode: mode, fileSync: session.clipboardFileSyncEnabled)
                            clipboard.onClipboardModeChanged()
                        }
                    )
                ) {
                    ForEach(ClipboardSyncMode.allCases) { mode in
                        Text(l10n(mode.shortTitle)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!session.sessionReady || !session.remoteClipboardAllowed)
                .help(l10n("Auto syncs while this window is focused and skips password-manager secrets."))

                Toggle(
                    l10n("Sync copied files"),
                    isOn: Binding(
                        get: { session.clipboardMode.isEnabled && session.remoteFileTransferAllowed && session.clipboardFileSyncEnabled },
                        set: { enabled in
                            defaultClipboardFileSync = enabled
                            UserDefaults.standard.set(enabled, forKey: ClipboardFileSyncPreference.storageKey)
                            session.setSessionClipboard(mode: session.clipboardMode, fileSync: enabled)
                            clipboard.onClipboardModeChanged()
                        }
                    )
                )
                .toggleStyle(.switch)
                .disabled(!session.sessionReady || !session.clipboardMode.isEnabled || !session.remoteFileTransferAllowed)

                if !session.remoteClipboardAllowed {
                    Label(l10n("Clipboard is disabled by the remote Mac."), systemImage: "doc.on.clipboard")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if !session.remoteFileTransferAllowed {
                    Label(l10n("File transfer is disabled by the remote Mac."), systemImage: "folder.badge.minus")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Button {
                        showsSessionControls = false
                        clipboard.sendLocalClipboardNow(allowSensitive: true)
                    } label: {
                        Label(l10n("Send Clipboard"), systemImage: "arrow.up.doc")
                    }
                    .disabled(!session.sessionReady || !session.remoteInputAllowed || !session.remoteClipboardAllowed || !session.clipboardMode.isEnabled)
                    .help(l10n("Push your current local clipboard to the remote Mac immediately"))

                    Button {
                        showsSessionControls = false
                        clipboard.pasteLocalTextAsKeystrokes()
                    } label: {
                        Label(l10n("Type Clipboard"), systemImage: "keyboard")
                    }
                    .disabled(!session.sessionReady || !session.remoteInputAllowed)
                    .help(l10n("Type local clipboard text as keystrokes (⇧⌃⌘V). Works on lock screens and paste-blocked fields."))
                }
            }

            Divider()

            if !session.remoteInputAllowed {
                Label(
                    session.peerHostEdition == .basic
                        ? l10n("View-only session. The remote Mac only supports screen viewing.")
                        : l10n("View-only session. On the remote Mac, open Share This Mac and enable Accessibility & input, then reconnect."),
                    systemImage: "hand.raised"
                )
                    .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if session.sessionReady, session.supportsSystemShortcutEventTap, !systemShortcutsCaptured {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("System shortcuts like ⌃Space and ⌘Space currently stay on this Mac. Allow access to forward them to the remote Mac."))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(l10n("Allow Remote System Shortcuts…"), action: requestSystemShortcutAccess)
                        .help(l10n("Open Privacy & Security → %@.", l10n(HostAccess.inputSettingsName)))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(l10n.message(session.connectionMessage))
                    .fontWeight(.medium)
                if let format = frameFormat {
                    let quality = session.sessionQuality.description(for: format.display, l10n: l10n)
                    if !quality.isEmpty {
                        Text(quality)
                            .font(DeskStyle.detail.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .help(l10n("Codec, decoded frames per second, receive rate and session probe delay"))
                    }
                }
                if session.remoteDisplayState?.deferred == true {
                    Label(l10n("Display changes apply after the host unlocks."), systemImage: "lock")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if session.remoteDisplayState?.screenLocked == true {
                    Label(l10n("Host screen locked"), systemImage: "lock")
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                } else if session.remoteDisplayState?.physicalDisplaysDisabled == true {
                    Text(l10n("Physical displays are disabled on the host."))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.secondary)
                }
                if let error = session.lastError, !error.isEmpty {
                    Text(l10n.message(error))
                        .font(DeskStyle.detail)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if let error = session.displayError, !error.isEmpty {
                    Text(l10n.message(error)).font(DeskStyle.detail).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .frame(width: 332)
        .font(DeskStyle.body)
    }

    private func refreshLocalMediaDevices() {
        localMicrophones = SwiftDeskClient.availableMicrophones()
        localCameras = SwiftDeskClient.availableCameras()
    }

    @ViewBuilder
    private var clipboardHUD: some View {
        if let progress = clipboard.fileProgress, progress.active {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeskStyle.accent)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(progress.currentFile.isEmpty
                             ? l10n("Copying files from remote Mac…")
                             : progress.currentFile)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 180, alignment: .leading)
                        Text("\(Int((progress.percent * 100).rounded()))%")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress.percent, total: 1.0)
                        .progressViewStyle(.linear)
                        .frame(width: 210)
                }
                Button {
                    clipboard.cancelActiveFilePaste()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(l10n("Cancel file copy"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if let notice = clipboard.notice {
            HStack(spacing: 8) {
                switch notice {
                case .sensitiveBlocked:
                    Image(systemName: "lock.shield")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(l10n("Protected secret wasn’t synced"))
                        .font(.system(size: 12, weight: .medium))
                    Button(l10n("Send Once")) {
                        clipboard.sendLocalClipboardNow(allowSensitive: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    Button {
                        clipboard.dismissNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                case .oversized(let megabytes):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(l10n("Clipboard item too large (%@ MB · 16 MB limit)", String(megabytes)))
                        .font(.system(size: 12, weight: .medium))
                case .filesReady:
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(l10n("Files copied on remote Mac · Press ⌘V in Finder"))
                        .font(.system(size: 12, weight: .medium))
                case .filesSent(let count):
                    Image(systemName: "arrow.up.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(count == 1
                         ? l10n("File ready to paste on remote Mac")
                         : l10n("%@ files ready to paste on remote Mac", String(count)))
                        .font(.system(size: 12, weight: .medium))
                case .sentOnce:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.green)
                    Text(l10n("Sent to remote clipboard"))
                        .font(.system(size: 12, weight: .medium))
                case .pastedKeystrokes:
                    Image(systemName: "keyboard")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DeskStyle.accent)
                    Text(l10n("Typed clipboard text"))
                        .font(.system(size: 12, weight: .medium))
                case .filePasteFailed(let message):
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var audioToolbarTitle: String {
        if !session.remoteAudioAllowed { return "Audio Disabled" }
        return session.sessionAudioEnabled ? "Mute Audio" : "Unmute Audio"
    }

    private var audioToolbarHelp: String {
        if !session.remoteAudioAllowed {
            return "Audio is disabled by the remote Mac. Check its access settings under Share This Mac."
        }
        return session.sessionAudioEnabled
            ? "Mute remote audio for this session"
            : "Enable remote audio for this session"
    }

    private func requestSystemShortcutAccess() {
        showsSessionControls = false
        Task { @MainActor in
            let granted = await Task.detached(priority: .userInitiated) {
                SystemShortcutCaptureAccess.requestAccess()
            }.value
            if granted {
                systemShortcutsCaptured = SystemShortcutCaptureAccess.canAttemptEventTap
            } else if let url = URL(string: "x-apple.systempreferences:\(HostAccess.inputSettingsPane)") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    #if DEBUG
    private func runLocalSelfTest() {
        guard !selfTestStarted else { return }
        selfTestStarted = true
        Task { @MainActor in
            var waited = 0.0
            while frames.latest == nil && waited < 25 {
                try? await Task.sleep(for: .milliseconds(250))
                waited += 0.25
            }
            try? await Task.sleep(for: .milliseconds(800))

            let cursorBefore = CGEvent(source: nil)?.location ?? .zero
            session.sendInput([
                "type": "mouse_move",
                "x": Int(remoteOrigin.x) + 100,
                "y": Int(remoteOrigin.y) + 100,
            ])
            try? await Task.sleep(for: .milliseconds(600))
            let cursorAfter = CGEvent(source: nil)?.location ?? .zero

            let originX = Int(remoteOrigin.x)
            let originY = Int(remoteOrigin.y)
            session.sendInput([
                "type": "mouse_button", "button": "right", "down": true,
                "x": originX + 200, "y": originY + 200,
            ])
            session.sendInput([
                "type": "mouse_button", "button": "right", "down": false,
                "x": originX + 200, "y": originY + 200,
            ])
            session.sendInput([
                "type": "mouse_button", "button": "left", "down": true,
                "x": originX + 300, "y": originY + 300,
            ])
            session.sendInput([
                "type": "mouse_move", "button": "left", "down": true,
                "x": originX + 500, "y": originY + 300,
            ])
            session.sendInput([
                "type": "mouse_button", "button": "left", "down": false,
                "x": originX + 500, "y": originY + 300,
            ])
            try? await Task.sleep(for: .milliseconds(900))
            if let frame = frames.latest {
                writeFramePNG(frame, to: "/tmp/swiftdesk-selftest-after.png")
            }

            var report = "state=\(session.connectionState)\n"
            report += "cursorBefore=\(cursorBefore.x),\(cursorBefore.y)\n"
            report += "cursorAfter=\(cursorAfter.x),\(cursorAfter.y)\n"
            report += "displayOrigin=\(remoteOrigin.x),\(remoteOrigin.y)\n"
            report += "error=\(session.lastError ?? "nil")\n"
            if let frame = frames.latest {
                report += "frame=\(frame.width)x\(frame.height) stride=\(frame.stride) bytes=\(frame.data.count) seq=\(frame.seq)\n"
                writeFramePNG(frame, to: "/tmp/swiftdesk-selftest.png")
            } else {
                report += "frame=nil\n"
            }
            report += "\nlog:\n" + session.logLines.suffix(40).joined(separator: "\n")
            try? report.write(to: URL(fileURLWithPath: "/tmp/swiftdesk-selftest.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    private func writeFramePNG(_ frame: VideoFrame, to path: String) {
        guard let image = frame.makeImage(shouldInterpolate: false) else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
    #endif
    private var remoteOrigin: CGPoint {
        frames.desktopOrigin(displays: session.displays, selectedDisplay: session.remoteDisplayState?.current) ?? .zero
    }

    private func resetViewportRequest() {
        viewportTask?.cancel()
        viewportTask = nil
        requestedViewport = nil
    }

    private func retryViewport() {
        resetViewportRequest()
        requestViewport(immediate: true)
    }

    private func refreshDisplaySettings() {
        if targetFrameRate == 0 && session.sessionReady {
            session.setFPS(effectiveTargetFPS())
        }
        requestViewport()
    }

    private func displayRefreshRate() -> Int {
        let hz = windowChrome.window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond
            ?? 60
        return max(30, min(120, hz))
    }

    private func effectiveTargetFPS() -> Int {
        targetFrameRate > 0 ? max(1, min(120, targetFrameRate)) : displayRefreshRate()
    }

    /// Debounce window drags before asking the peer to change its virtual display's mode.
    /// Explicit switches (selecting Fit, Retry, resolution preset, initial connect) fire immediately.
    private func requestViewport(immediate: Bool = false) {
        guard selectedDisplay == .adaptive, session.peerSupportsAdaptiveDisplay, session.sessionReady, let id = session.sessionID,
              let target = adaptiveResolution.viewportSize(for: remoteViewSize) else { return }
        let scale = max(1, displayScale)
        let physSize = CGSize(
            width: (remoteViewSize.width * scale).rounded(),
            height: (remoteViewSize.height * scale).rounded()
        )
        let request = ViewportRequest(
            size: target,
            hidpi: retinaSharpness,
            scalePct: Int((scale * 100).rounded()),
            physicalWidth: Int(physSize.width),
            physicalHeight: Int(physSize.height)
        )
        guard request != requestedViewport else { return }
        requestedViewport = request
        viewportTask?.cancel()
        if immediate {
            viewportTask = nil
            session.sendViewport(
                session: id,
                width: Int(target.width),
                height: Int(target.height),
                hidpi: retinaSharpness,
                clientScale: scale,
                clientPhysicalSize: physSize
            )
            return
        }
        viewportTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, session.sessionID == id, selectedDisplay == .adaptive else { return }
            session.sendViewport(
                session: id,
                width: Int(target.width),
                height: Int(target.height),
                hidpi: retinaSharpness,
                clientScale: scale,
                clientPhysicalSize: physSize
            )
        }
    }
}
