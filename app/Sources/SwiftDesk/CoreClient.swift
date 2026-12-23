// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import Combine
import CoreGraphics
import CoreVideo
import Foundation
import Network
@_exported import ScreenSwoopCommon
import SwiftDeskClient
import SwiftDeskCore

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
}

enum CoreError: LocalizedError, LocalizedMessageConvertible {
    case notConnected
    case requestFailed(String)

    var message: LocalizedMessage {
        switch self {
        case .notConnected:
            return "ScreenSwoop engine is not running."
        case .requestFailed(let detail):
            return LocalizedMessage(detail)
        }
    }

    var localizedMessage: LocalizedMessage { message }

    var errorDescription: String? {
        message.description
    }
}

struct CoreStatus: Equatable {
    var app: String
    var version: String
    var id: String
    var platform: String
    var hostRunning: Bool
    var screenLocked: Bool
    var singleDisplay: Bool
    var virtualDisplayID: String
    var temporaryPassword: String
    var permanentPasswordSet: Bool
    var approveMode: String
    var hostPreferences: HostPreferences? = nil

    var hostingPaused: Bool { hostPreferences?.incomingEnabled == false }

    var hostStatusTitle: String {
        if hostingPaused { return "Hosting paused" }
        return hostRunning ? "Host running" : "Host stopped"
    }
}

enum RemoteAudioPreference {
    static let storageKey = "defaultRemoteAudioEnabled"
    static let defaultValue = true
}

struct PeerDisplay: Equatable, Identifiable {
    var id: Int { Int(displayID) }
    var displayID: UInt32
    var width: Int
    var height: Int
    var x: Int
    var y: Int
    var scale: Double
    var name: String
    var isPrimary = false
    var isVirtual = false
}

extension PeerDisplay {
    init(_ descriptor: DisplayDescriptor) {
        self.init(displayID: descriptor.id, width: descriptor.width, height: descriptor.height,
                  x: 0, y: 0, scale: descriptor.scaleFactor, name: descriptor.name,
                  isPrimary: descriptor.isPrimary, isVirtual: descriptor.isVirtual)
    }
}

struct RemoteDisplayState: Equatable {
    let current: Int
    let virtualDisplayID: String
    let screenLocked: Bool
    let physicalDisplaysDisabled: Bool
    let deferred: Bool
}

struct SessionQuality: Equatable {
    var fps: [String: Int] = [:]
    var speed: String?
    var delay: Int?
    var codec: String?

    func description(for display: Int, l10n: Localization) -> String {
        [codec, fps[String(display)].map { l10n("%@ fps", String($0)) }, speed, delay.map { "\($0) ms" }]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

struct VideoFrame {
    var session: UUID?
    var display: Int
    var displayName: String
    var width: Int
    var height: Int
    var stride: Int
    var seq: UInt32
    /// Raw BGRA pixel bytes (empty when backed by zero-copy `pixelBuffer`).
    var data: Data
    /// Zero-copy `IOSurface`-backed `CVPixelBuffer` produced by `VideoToolbox`.
    var pixelBuffer: CVPixelBuffer? = nil

    var byteCount: Int {
        stride * height
    }

    func makeImage(shouldInterpolate: Bool = true) -> CGImage? {
        if let pixelBuffer {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            let copied = Data(bytes: base, count: rowBytes * h)
            guard let provider = CGDataProvider(data: copied as CFData),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            else { return nil }
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
            )
            return CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: rowBytes, space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: shouldInterpolate,
                intent: .defaultIntent
            )
        }

        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        )
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: stride, space: colorSpace, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: shouldInterpolate,
            intent: .defaultIntent
        )
    }
}

/// Native in-process engine coordinator powered by `SwiftDeskKit` (QUIC + CryptoKit + VideoToolbox + ScreenCaptureKit).
@MainActor
public final class CoreClient: ObservableObject {
    public static let shared = CoreClient()

    public var virtualDisplayStatusForMover: (virtualDisplayID: String, singleDisplay: Bool)? {
        guard let status else { return nil }
        return (status.virtualDisplayID, status.singleDisplay)
    }

    public func requestStatusRefresh() {
        refreshStatus()
    }

    @Published private(set) var connected = false
    @Published private(set) var status: CoreStatus?
    @Published private(set) var savedPasswordAccounts = Set<String>()
    private var passwordLookup: Task<Void, Never>?
    var connectingToCore: Bool { host?.isTransitioning ?? false }
    func hostInputStatus(_ permission: IncomingPermission) -> HostInputStatus {
        host?.inputStatus(permission) ?? .unavailable
    }
    private lazy var inputSetup = HostInputPermissionSetup(
        status: { [weak self] in self?.hostInputStatus($0) ?? .unavailable },
        cameraState: { [weak self] in self?.cameraSetupState ?? .notInstalled },
        cameraAction: { [weak self] in self?.performCameraSetup($0) == true },
        openInstaller: { [weak self] in await self?.host?.openInputInstaller($0) },
        enable: { [weak self] in self?.setHostPreference($0.rawValue, value: true) },
        onChange: { [weak self] in self?.objectWillChange.send() }
    )

    func hostInputSetupPhase(_ permission: IncomingPermission) -> HostInputPermissionSetup.Phase? {
        inputSetup.phases[permission]
    }

    func setHostInputPermission(_ permission: IncomingPermission, enabled: Bool) {
        guard connected, status?.hostPreferences != nil, permission.isInputDevice else { return }
        if enabled {
            inputSetup.begin(permission)
        } else {
            inputSetup.cancel(permission)
            setHostPreference(permission.rawValue, value: false)
        }
    }

    func confirmHostMicrophoneSetup() { inputSetup.confirmMicrophone() }

    var microphoneUpdateVersion: String? { host?.microphoneUpdateVersion }

    func checkHostInputUpdates(resuming: Bool) -> HostInputUpdateStep {
        guard let host, connected, !isPreview else { return .finished }
        let busy = hasRemoteSession || inputSetup.phases.values.contains(where: \.isPending)
        return host.checkInputUpdates(resuming: resuming, busy: busy)
    }

    @discardableResult
    func updateMicrophoneDriver(to version: String) -> Bool {
        inputSetup.updateMicrophone(to: version, busy: { [weak self] in
            self?.hasRemoteSession == true || self?.host?.hasConnectedViewer == true
        }) { [weak self] in
            guard let self, let host, self.connected, !self.isPreview,
                  host.preferences.permissions[IncomingPermission.microphone.rawValue] == true
            else { return nil }
            return host.microphoneUpdateVersion
        }
    }

    func cancelHostInputSetup(_ permission: IncomingPermission) { inputSetup.cancel(permission) }

    func openHostInputInstaller(_ permission: IncomingPermission) async -> Bool {
        await inputSetup.launchInstaller(permission) != nil
    }
    func removeHostMicrophone() {
        guard let host, connected, !isPreview else { return }
        inputSetup.removeMicrophone(disable: { setHostPreference(IncomingPermission.microphone.rawValue, value: false) },
                                    remove: { await host.removeMicrophoneDriver() })
    }

    var cameraSetupState: CameraSetupState { host?.cameraSetupState ?? .notInstalled }
    @discardableResult
    func performCameraSetup(_ action: CameraSetupAction) -> Bool {
        host?.performCameraSetup(action) == true
    }
    var hostServiceError: LocalizedMessage? { host?.serviceError }
    @Published private(set) var savingHostPreference = false
    @Published private(set) var hostPreferenceError: LocalizedMessage?
    @Published private(set) var hasRelay = false
    private var previewRelayStatus: HostRelayStatus = .offline
    var hostRelayStatus: HostRelayStatus { isPreview ? previewRelayStatus : host?.relayStatus ?? .offline }
    @Published private(set) var directAccessEnabled: Bool?
    @Published private(set) var directAccessPort: String = ""
    @Published private(set) var savingDirectAccess = false
    @Published private(set) var directAccessError: LocalizedMessage?
    @Published private(set) var logLines: [String] = []
    @Published private(set) var discoveredHosts: [DiscoveredHost] = []
    private let host: (any LocalHosting)?
    private var hostChanges: AnyCancellable?
    private let networkStore: NetworkSettingsStore
    private var relayObserver: AnyCancellable?
    var isPreview = false

    let profile: AppDistributionProfile
    var isDiscoveringLocalHosts: Bool { bonjourBrowser != nil }

    let identity: DeviceIdentity
    private var browserGeneration = UUID()
    private var bonjourBrowser: BonjourHostBrowser?

    @Published public private(set) var hasRemoteSession = false
    private var activeSessions: [ObjectIdentifier: RemoteSession] = [:]
    weak var focusedClipboardSession: RemoteSession?

    var relayConfiguration: RelayServerConfiguration? { networkStore.read().relayConfiguration }
    func makeDemoServer() -> (any DemoServer)? { host?.makeDemoServer() }

    func registerRemoteSession(_ session: RemoteSession) {
        activeSessions[ObjectIdentifier(session)] = session
        if !hasRemoteSession { hasRemoteSession = true }
    }

    func unregisterRemoteSession(_ session: RemoteSession) {
        activeSessions[ObjectIdentifier(session)] = nil
        if activeSessions.isEmpty, hasRemoteSession { hasRemoteSession = false }
    }

    func closeRemoteSessions() {
        for session in Array(activeSessions.values) {
            session.closeSession()
        }
    }

    private static let logTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    init(profile: AppDistributionProfile = AppDistribution.current, defaults: UserDefaults = .standard) {
        self.profile = profile
        let directory = profile.sharedIdentityDirectoryURL ?? profile.fallbackIdentityFileURL.deletingLastPathComponent()
        identity = profile.loadIdentity()
        networkStore = NetworkSettingsStore(
            preferences: profile.sharedPreferences ?? ClientPreferences(local: defaults),
            directory: directory, localDefaults: defaults
        )
        host = profile.makeHost?(identity, networkStore.read(), defaults, Self.hostFiles)
        hostChanges = host?.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            Task { @MainActor [weak self] in self?.refreshStatus() }
        }
        relayObserver = networkStore.relayChanges
            .sink { [weak self] _ in self?.syncNetworkState() }
    }

    private static func hostFiles(
        allowFiles: @escaping @Sendable () -> Bool,
        allowKeyboard: @escaping @Sendable () -> Bool
    ) -> FileTransferHandlers? {
        FileTransferHandlers(
            allowed: allowFiles,
            receive: { ClipboardPolicy.writeFiles($0, to: .general) },
            copiedFiles: {
                guard allowKeyboard() else { return Task { [] } }
                let before = NSPasteboard.general.changeCount
                return Task { @MainActor in
                    for _ in 0..<15 {
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !Task.isCancelled else { return [] }
                        if NSPasteboard.general.changeCount != before {
                            if case .files(let paths) = ClipboardPolicy.inspect(pasteboard: .general) {
                                return paths.map { URL(fileURLWithPath: $0) }
                            }
                            break
                        }
                    }
                    return []
                }
            }
        )
    }

    // MARK: - Logging

    func log(_ message: String) {
        let line = "\(Self.logTime.string(from: Date()))  \(message)"
        Self.appendToLogFile(line)
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 300 {
                self.logLines.removeFirst(self.logLines.count - 300)
            }
        }
    }

    private static let logFileQueue = DispatchQueue(label: "com.swiftdesk.logfile", qos: .utility)

    private static func appendToLogFile(_ line: String) {
        let url = coreLogURL
        logFileQueue.async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = Data((line + "\n").utf8)
            if FileManager.default.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    static var coreLogURL: URL {
        AppDistribution.current.logFileURL
    }

    func copyCoreLogToPasteboard() {
        let text = logLines.suffix(240).joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        log("copied last \(min(240, logLines.count)) log lines to clipboard")
    }

    func usePreviewLog(_ lines: [String]) {
        logLines = lines
    }

    func clearLog() {
        logLines.removeAll()
    }

    func connect() {
        guard !isPreview else { return }
        guard !connected else { return }
        connected = true
        refreshSavedPasswords()
        syncNetworkState()
        refreshStatus()
        host?.startLifecycle()
    }

    private func syncNetworkState() {
        guard connected, !isPreview else { return }
        let settings = networkStore.read()
        hasRelay = settings.relayConfiguration != nil
        host?.updateNetworkSettings(settings)
        if directAccessEnabled != settings.directAccessEnabled {
            directAccessEnabled = settings.directAccessEnabled
        }
        let port = settings.trimmedDirectAccessPort
        if directAccessPort != port {
            directAccessPort = port
        }
        if settings.lanDiscoveryEnabled {
            if bonjourBrowser == nil { startBonjourBrowser() }
        } else if bonjourBrowser != nil {
            bonjourBrowser?.stop()
            bonjourBrowser = nil
            discoveredHosts = []
        }
    }

    func shutdownCore() async {
        connected = false
        closeRemoteSessions()
        guard !isPreview else { return }
        passwordLookup?.cancel()
        passwordLookup = nil
        inputSetup.cancel(.microphone)
        inputSetup.cancel(.camera)
        bonjourBrowser?.stop()
        bonjourBrowser = nil
        discoveredHosts = []
        await host?.stopLifecycle()
    }

    private func startBonjourBrowser() {
        bonjourBrowser?.stop()
        let generation = UUID()
        browserGeneration = generation
        let browser = BonjourHostBrowser { [weak self] hosts in
            Task { @MainActor in
                guard let self, self.bonjourBrowser != nil, self.browserGeneration == generation else { return }
                // Filter out our own Mac's advertisement.
                self.discoveredHosts = hosts.filter { $0.deviceID != self.identity.deviceID }
            }
        }
        browser.start()
        bonjourBrowser = browser
    }

    func connectionTarget(_ address: String, forceRelay: Bool) -> ConnectionTarget {
        ConnectionTarget(address, forceRelay: forceRelay, discoveredHosts: discoveredHosts)
    }

    func refreshStatus() {
        guard connected, !isPreview else { return }
        let prefs = host?.preferences
        let updated = CoreStatus(
            app: "ScreenSwoop",
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0",
            id: identity.deviceID,
            platform: "macOS",
            hostRunning: host?.isRunning == true && prefs?.incomingEnabled == true,
            screenLocked: false,
            singleDisplay: false,
            virtualDisplayID: "",
            temporaryPassword: host?.temporaryPassword ?? "",
            permanentPasswordSet: host?.permanentPasswordSet ?? false,
            approveMode: prefs?.passwordMode.rawValue ?? "",
            hostPreferences: prefs
        )
        if updated != status { status = updated }
    }

    // MARK: - Host Settings & Permissions

    func setPermanentPassword(_ password: String, completion: ((Bool) -> Void)? = nil) {
        guard let host else { completion?(false); return }
        host.setPermanentPassword(password)
        Task {
            await host.waitForTransition()
            completion?(true)
        }
    }

    func usePasswordApproval(completion: @escaping (Bool) -> Void) {
        guard let host else { completion(false); return }
        host.setPasswordMode(.both)
        completion(true)
    }

    func hostPermissions(
        requesting permission: HostPermission? = nil,
        completion: @escaping (Result<HostPermissionSnapshot, Error>) -> Void
    ) {
        guard let host else { completion(.failure(CoreError.notConnected)); return }
        let state: HostPermissionState
        if let permission {
            switch permission {
            case .screenRecording:
                state = host.requestPermission(.screenRecording)
            case .accessibility:
                let current = HostPermissionSnapshot(host.refreshPermissions())
                switch current.nextInputRequest {
                case .postEvents:
                    state = host.requestPermission(.postEvents)
                case .appControl:
                    state = host.requestPermission(.accessibility)
                case nil:
                    state = host.refreshPermissions()
                }
            }
        } else {
            state = host.refreshPermissions()
        }
        completion(.success(HostPermissionSnapshot(state)))
    }

    func setHostPreference(_ name: String, value: Any) {
        guard let host, connected, !isPreview else { return }
        savingHostPreference = true
        hostPreferenceError = nil
        if name == "incoming_enabled", let enabled = value as? Bool {
            host.setIncomingEnabled(enabled)
        } else if name == "password_mode", let raw = value as? String, let mode = HostPasswordMode(rawValue: raw) {
            host.setPasswordMode(mode)
        } else if let permission = IncomingPermission(rawValue: name), let enabled = value as? Bool {
            host.setPermission(permission, enabled: enabled)
        }
        refreshStatus()
        Task {
            await host.waitForTransition()
            savingHostPreference = false
        }
    }

    func setIncomingEnabled(_ enabled: Bool) {
        if isPreview {
            if var current = status, let prefs = current.hostPreferences {
                current.hostPreferences = HostPreferences(
                    incomingEnabled: enabled,
                    passwordMode: prefs.passwordMode,
                    permissions: prefs.permissions
                )
                current.hostRunning = enabled
                status = current
            }
            return
        }
        setHostPreference("incoming_enabled", value: enabled)
    }

    func refreshDirectAccessState() {
        syncNetworkState()
    }

    func setDirectAccessEnabled(_ enabled: Bool) {
        guard profile.product.hasEmbeddedHost else { return }
        directAccessEnabled = enabled
        guard !isPreview else { return }
        networkStore.setDirectAccessEnabled(enabled)
        syncNetworkState()
        directAccessError = nil
    }

    func usePreviewStatus(
        incomingEnabled: Bool = true,
        permanentPasswordSet: Bool = true,
        directAccessEnabled: Bool = true,
        relayStatus: HostRelayStatus? = nil,
        savedPasswordAccounts: Set<String> = []
    ) {
        self.savedPasswordAccounts = savedPasswordAccounts
        connected = true
        hasRelay = relayStatus != nil
        previewRelayStatus = incomingEnabled && directAccessEnabled ? relayStatus ?? .offline : .offline
        self.directAccessEnabled = directAccessEnabled
        self.directAccessPort = ""
        status = CoreStatus(
            app: "ScreenSwoop",
            version: "0.1.0",
            id: "A4F9-2B1C-8E3D-7F01",
            platform: "macOS",
            hostRunning: incomingEnabled && directAccessEnabled,
            screenLocked: false,
            singleDisplay: false,
            virtualDisplayID: "",
            temporaryPassword: "••••••",
            permanentPasswordSet: permanentPasswordSet,
            approveMode: "both",
            hostPreferences: HostPreferences(
                incomingEnabled: incomingEnabled,
                passwordMode: .both,
                permissions: Dictionary(uniqueKeysWithValues: IncomingPermission.allCases.map { ($0.rawValue, $0.defaultEnabled) })
            )
        )
    }

    func loadNetworkSettings(completion: @escaping (Result<NetworkSettings, Error>) -> Void) {
        let settings = networkStore.read()
        directAccessEnabled = settings.directAccessEnabled
        directAccessPort = settings.trimmedDirectAccessPort
        directAccessError = nil
        completion(.success(settings))
    }

    func saveNetworkSettings(
        _ network: NetworkSettings,
        changingFrom baseline: NetworkSettings,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        var draft = network
        if !profile.product.hasEmbeddedHost {
            draft.directAccessEnabled = baseline.directAccessEnabled
            draft.directAccessPort = baseline.directAccessPort
        }
        let outcome = networkStore.save(draft, changingFrom: baseline)
        syncNetworkState()
        directAccessError = nil

        if let error = outcome.error {
            completion(.failure(error))
            return
        }

        Task { @MainActor in
            await host?.waitForTransition()
            log("network settings saved")
            completion(.success(()))
        }
    }

    func refreshSavedPasswords() {
        guard connected, !isPreview else { return }
        passwordLookup?.cancel()
        let service = profile.keychainService
        passwordLookup = Task { [weak self] in
            do {
                let accounts = try await Task.detached {
                    try ConnectionCredential.savedAccounts(service: service)
                }.value
                guard !Task.isCancelled else { return }
                self?.savedPasswordAccounts = accounts
            } catch {
                guard !Task.isCancelled else { return }
                self?.log("Could not check saved passwords: \(error.localizedDescription)")
            }
        }
    }

    func forgetPassword(for peer: String) throws {
        let account = SavedHosts.normalize(peer)
        if !isPreview {
            try ConnectionCredential.remove(for: account, service: profile.keychainService)
        }
        savedPasswordAccounts.remove(account)
        refreshSavedPasswords()
    }

    func loadPassword(for peer: String) async throws -> ConnectionCredential? {
        let service = profile.keychainService
        return try await Task.detached {
            try ConnectionCredential.load(for: peer, service: service)
        }.value
    }

    func removeMissingPasswordAccount(_ peer: String) {
        savedPasswordAccounts.remove(peer)
    }

    func savePassword(_ credential: ConnectionCredential, for peer: String) throws {
        try credential.save(for: peer, service: profile.keychainService)
        savedPasswordAccounts.insert(peer)
        refreshSavedPasswords()
    }
}
