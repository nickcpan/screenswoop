// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import ScreenSwoopCommon
import Combine
import Foundation
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftDeskHostFull

extension SwiftDeskHost: DemoServer {}

/// Direct's in-process sharing service. Its local policy and credentials never enter the App Group.
@MainActor
public final class HostServiceController: ObservableObject, LocalHosting {
    @Published public private(set) var isRunning = false
    @Published public private(set) var relayStatus: HostRelayStatus = .offline
    public func inputStatus(_ permission: IncomingPermission) -> HostInputStatus {
        let devices = hostRuntime.inputAvailability(checkMicrophone: permission == .microphone,
                                                    checkCamera: permission == .camera)
        return HostInputSetup.status(permission, microphone: devices.microphone, camera: devices.camera)
    }

    public func openInputInstaller(_ permission: IncomingPermission) async -> HostInputInstaller? {
        await HostInputSetup.openInstaller(permission)
    }

    private lazy var cameraSetup = CameraSetupController { [weak self] in
        self?.objectWillChange.send()
    }

    private var inputUpdates: HostInputUpdates?
    public var microphoneUpdateVersion: String? { HostInputSetup.microphoneUpdateVersion() }

    public func checkInputUpdates(resuming: Bool, busy: Bool) -> HostInputUpdateStep {
        guard lifecycleActive, let inputUpdates else { return .finished }
        return inputUpdates.advance(preferences: preferences, busy: busy || hasConnectedViewer, resuming: resuming)
    }

    public func removeMicrophoneDriver() async -> Bool {
        await MicrophoneRemoval.run()
    }

    public var cameraSetupState: CameraSetupState { cameraSetup.state }

    @discardableResult
    public func performCameraSetup(_ action: CameraSetupAction) -> Bool {
        cameraSetup.perform(action)
    }

    public var hasConnectedViewer: Bool { (hostServer?.activeSessionCount ?? 0) > 0 }
    @Published public private(set) var isTransitioning = false
    @Published public private(set) var boundPort: UInt16?
    @Published public private(set) var serviceError: LocalizedMessage?
    @Published public private(set) var preferences: HostPreferences
    @Published public private(set) var temporaryPassword: String
    @Published public private(set) var permanentPasswordSet: Bool

    private let identity: DeviceIdentity
    private let defaults: UserDefaults
    private let fileHandlersBuilder: HostFileHandlers?
    private let makeRuntime: () -> any HostRuntime
    private let leaseDirectory: URL
    private var networkSettings: NetworkSettings
    private var hostRuntime: any HostRuntime
    private var hostServer: SwiftDeskHost?
    private var lifecycleActive = false
    private var transition: Task<Void, Never>?
    private var revision: UInt64 = 0
    private var displayLease: FullHostLease?

    private enum Keys {
        static let incomingEnabled = "native.host.incomingEnabled"
        static let passwordMode = "native.host.passwordMode"
        static let permanentPassword = "native.host.permanentPassword"
        static let permissionPrefix = "native.host.perm."
    }

    public init(
        identity: DeviceIdentity,
        settings: NetworkSettings,
        defaults: UserDefaults = .standard,
        fileHandlersBuilder: HostFileHandlers? = nil,
        leaseDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScreenSwoop", isDirectory: true),
        makeRuntime: @escaping () -> any HostRuntime = { FullHostRuntime() }
    ) {
        self.identity = identity
        self.defaults = defaults
        self.fileHandlersBuilder = fileHandlersBuilder
        self.leaseDirectory = leaseDirectory
        self.makeRuntime = makeRuntime
        self.hostRuntime = makeRuntime()
        self.networkSettings = settings
        self.temporaryPassword = Self.generateTemporaryPassword()
        self.permanentPasswordSet = !(defaults.string(forKey: Keys.permanentPassword) ?? "").isEmpty
        self.preferences = Self.readHostPreferences(defaults)
    }

    public func makeDemoServer() -> any DemoServer {
        SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(), hostName: "Mock Mac (QUIC Loopback)", port: 0,
            password: "", advertiseBonjour: false,
            frameSource: SyntheticFrameSource(width: 1280, height: 720, scaleFactor: 2.0)
        ))
    }

    public static func generateTemporaryPassword() -> String {
        let chars = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        let bytes = AuthHandshake.randomBytes(6)
        return String(bytes.map { chars[Int($0) % chars.count] })
    }

    public func refreshPermissions() -> HostPermissionState {
        hostRuntime.permissionState()
    }

    public func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        hostRuntime.requestPermission(kind)
    }

    public func updateNetworkSettings(_ settings: NetworkSettings) {
        guard networkSettings != settings else { return }
        networkSettings = settings
        if lifecycleActive { reconcile() }
    }

    public func startLifecycle() {
        guard !lifecycleActive else { return }
        lifecycleActive = true
        inputUpdates = HostInputUpdates(defaults: defaults, preferences: preferences, camera: cameraSetup,
                                        microphoneUpdate: HostInputSetup.microphoneUpdateVersion)
        reconcile()
    }

    public func stopLifecycle() async {
        inputUpdates = nil
        cameraSetup.cancel()
        lifecycleActive = false
        reconcile()
        await waitForTransition()
    }

    public func waitForTransition() async {
        await transition?.value
    }

    // MainActor methods can interleave at every await. Serialize the entire stop/start
    // operation and discard stale requests, including starts racing a pause or quit.
    private func reconcile() {
        revision &+= 1
        let requested = revision
        isTransitioning = true
        let previous = transition
        transition = Task { [weak self] in
            await previous?.value
            guard let self, requested == self.revision else { return }
            defer { if requested == self.revision { self.isTransitioning = false } }
            await self.stopHost()
            guard self.lifecycleActive, requested == self.revision else { return }
            guard self.preferences.incomingEnabled, self.networkSettings.directAccessEnabled else { return }
            await self.startHost(revision: requested)
        }
    }

    private func startHost(revision requested: UInt64) async {
        let desiredPort = UInt16(networkSettings.trimmedDirectAccessPort) ?? SwiftDeskProtocol.defaultPort
        let runtime = makeRuntime()
        do {
            displayLease = try FullHostLease(directory: leaseDirectory)
        } catch {
            serviceError = LocalizedMessage(error: error)
            return
        }
        hostRuntime = runtime

        let perms = preferences.permissions
        let allowKeyboard = perms[IncomingPermission.keyboard.rawValue] == true
        let allowClipboard = perms[IncomingPermission.clipboard.rawValue] == true
        let allowAudio = perms[IncomingPermission.audio.rawValue] == true
        let allowFiles = allowClipboard && perms[IncomingPermission.fileTransfer.rawValue] == true

        let policy = HostPolicy(
            allowAudio: allowAudio,
            allowMicrophone: perms[IncomingPermission.microphone.rawValue] == true,
            allowCamera: perms[IncomingPermission.camera.rawValue] == true,
            allowInput: allowKeyboard,
            allowAdaptiveDisplay: true,
            allowDisplaySwitching: true,
            allowClipboard: allowClipboard,
            allowFileTransfer: allowFiles,
            lockScreenOnDisconnect: true
        )

        let files: FileTransferHandlers? = allowFiles
            ? fileHandlersBuilder?(
                { allowClipboard && allowFiles },
                { allowKeyboard }
            )
            : nil

        let relayConfig = networkSettings.relayConfiguration
        if relayConfig != nil { relayStatus = .connecting }
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

        let permanentPassword = defaults.string(forKey: Keys.permanentPassword) ?? ""
        let useTemporaryPassword = preferences.passwordMode == .temporary || permanentPassword.isEmpty
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            files: files,
            identity: identity,
            hostName: hostName,
            port: desiredPort,
            password: useTemporaryPassword ? temporaryPassword : permanentPassword,
            advertiseBonjour: networkSettings.lanDiscoveryEnabled,
            lockScreenOnDisconnect: true,
            relay: relayConfig,
            onRelayStatusChange: { [weak self] online, _ in
                Task { @MainActor in
                    guard let self, self.revision == requested else { return }
                    self.relayStatus = online ? .online : .offline
                }
            },
            runtime: runtime,
            policy: policy
        ))

        // The main actor can receive input edits while the listener starts.
        hostServer = host
        do {
            let actualPort = try await host.start()
            guard requested == revision else {
                await stopHost()
                return
            }
            isRunning = true
            boundPort = actualPort
            serviceError = nil
        } catch {
            await stopHost()
            serviceError = LocalizedMessage(error: error)
        }
    }

    private func stopHost() async {
        relayStatus = .offline
        serviceError = nil
        let current = hostServer
        hostServer = nil
        if let current { await current.stop() }
        isRunning = false
        boundPort = nil
        displayLease = nil
    }

    public func setIncomingEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.incomingEnabled)
        reloadPolicy()
    }

    private func reloadPolicy() {
        preferences = Self.readHostPreferences(defaults)
        reconcile()
    }

    public func setPasswordMode(_ mode: HostPasswordMode) {
        defaults.set(mode.rawValue, forKey: Keys.passwordMode)
        reloadPolicy()
    }

    public func setPermanentPassword(_ password: String) {
        defaults.set(password, forKey: Keys.permanentPassword)
        permanentPasswordSet = !password.isEmpty
        reconcile()
    }

    public func setPermission(_ permission: IncomingPermission, enabled: Bool) {
        defaults.set(enabled, forKey: Keys.permissionPrefix + permission.rawValue)
        guard permission.isInputDevice else {
            reloadPolicy()
            return
        }
        if !enabled { inputUpdates?.cancel(permission) }
        preferences = Self.readHostPreferences(defaults)
        hostServer?.updateInputPolicy(
            allowMicrophone: preferences.permissions[IncomingPermission.microphone.rawValue] == true,
            allowCamera: preferences.permissions[IncomingPermission.camera.rawValue] == true
        )
    }

    private static func readHostPreferences(_ defaults: UserDefaults) -> HostPreferences {
        let incoming = defaults.object(forKey: Keys.incomingEnabled) as? Bool ?? true
        let mode = HostPasswordMode(rawValue: defaults.string(forKey: Keys.passwordMode) ?? "") ?? .both
        var perms: [String: Bool] = [:]
        for perm in IncomingPermission.allCases {
            perms[perm.rawValue] = defaults.object(forKey: Keys.permissionPrefix + perm.rawValue) as? Bool
                ?? perm.defaultEnabled
        }
        return HostPreferences(incomingEnabled: incoming, passwordMode: mode, permissions: perms)
    }
}
