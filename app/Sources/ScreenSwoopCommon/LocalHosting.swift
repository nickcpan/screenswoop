// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Combine
import Foundation
import SwiftDeskCore

public enum HostPasswordMode: String, CaseIterable, Sendable {
    case both, temporary, permanent

    public var title: String {
        switch self {
        case .both: "Temporary or permanent"
        case .temporary: "Temporary only"
        case .permanent: "Permanent only"
        }
    }
}

public enum IncomingPermission: String, CaseIterable, Sendable {
    case keyboard = "enable-keyboard"
    case clipboard = "enable-clipboard"
    case audio = "enable-audio"
    case microphone = "enable-microphone"
    case fileTransfer = "enable-file-transfer"
    // The former "enable-camera" placeholder was on by default and never granted video access.
    case camera = "enable-client-camera"
    case portForwarding = "enable-tunnel"

    public var isInputDevice: Bool { self == .microphone || self == .camera }
    public var defaultEnabled: Bool { !isInputDevice }

    public var title: String {
        switch self {
        case .keyboard: "Keyboard and mouse"
        case .clipboard: "Clipboard sync"
        case .audio: "Remote audio"
        case .microphone: "Client microphone"
        case .fileTransfer: "File transfer"
        case .camera: "Client camera"
        case .portForwarding: "Port forwarding"
        }
    }
}

public struct HostPreferences: Equatable, Sendable {
    public let incomingEnabled: Bool
    public let passwordMode: HostPasswordMode
    public let permissions: [String: Bool]

    public init(incomingEnabled: Bool, passwordMode: HostPasswordMode, permissions: [String: Bool]) {
        self.incomingEnabled = incomingEnabled
        self.passwordMode = passwordMode
        self.permissions = permissions
    }
}

public typealias HostFileHandlers = (@escaping @Sendable () -> Bool, @escaping @Sendable () -> Bool) -> FileTransferHandlers?
public typealias HostFactory = @MainActor (DeviceIdentity, NetworkSettings, UserDefaults, @escaping HostFileHandlers) -> any LocalHosting

public enum HostRelayStatus: Sendable {
    case offline, connecting, online
}

public enum HostInputStatus: Equatable, Sendable {
    case unavailable, needsInstallation, microphoneNeedsReload(installerAvailable: Bool), needsActivation, ready

    public var canOpenInstaller: Bool {
        switch self {
        case .needsInstallation, .microphoneNeedsReload(installerAvailable: true):
            return true
        default:
            return false
        }
    }
}

public enum CameraSetupState: Equatable, Sendable {
    case notInstalled, requiresUpgrade, checking, inactive, needsApproval, starting, disabled, deviceMissing
    case ready, updateAvailable, deactivating, needsRestart, failed(String)
}

public enum CameraSetupAction: Sendable {
    case check, poll, activate, update, deactivate, openSettings, cancelActivation
}

public enum HostInputUpdateStep: Equatable, Sendable {
    case waiting, finished
    case cameraNeedsAttention(CameraSetupState)
    case offerMicrophone(String)
}

public struct HostInputInstaller {
    public let hasExited: () -> Bool
    public let hasInstalledPackage: () -> Bool

    public init(hasExited: @escaping () -> Bool, hasInstalledPackage: @escaping () -> Bool) {
        self.hasExited = hasExited
        self.hasInstalledPackage = hasInstalledPackage
    }
}

/// Only the Direct executable links the implementation. Client code owns identity and networking.
@MainActor
public protocol LocalHosting: AnyObject {
    var objectWillChange: ObservableObjectPublisher { get }
    var isRunning: Bool { get }
    func inputStatus(_ permission: IncomingPermission) -> HostInputStatus
    var microphoneUpdateVersion: String? { get }
    var hasConnectedViewer: Bool { get }
    func checkInputUpdates(resuming: Bool, busy: Bool) -> HostInputUpdateStep
    func openInputInstaller(_ permission: IncomingPermission) async -> HostInputInstaller?
    func removeMicrophoneDriver() async -> Bool
    var cameraSetupState: CameraSetupState { get }
    @discardableResult func performCameraSetup(_ action: CameraSetupAction) -> Bool
    var relayStatus: HostRelayStatus { get }
    var isTransitioning: Bool { get }
    var serviceError: LocalizedMessage? { get }
    var preferences: HostPreferences { get }
    var temporaryPassword: String { get }
    var permanentPasswordSet: Bool { get }

    func startLifecycle()
    func stopLifecycle() async
    func waitForTransition() async
    func updateNetworkSettings(_ settings: NetworkSettings)
    func refreshPermissions() -> HostPermissionState
    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState
    func setIncomingEnabled(_ enabled: Bool)
    func setPasswordMode(_ mode: HostPasswordMode)
    func setPermanentPassword(_ password: String)
    func setPermission(_ permission: IncomingPermission, enabled: Bool)
    func makeDemoServer() -> any DemoServer
}

public protocol DemoServer: Sendable {
    func start() async throws -> UInt16
    func stop() async
}
