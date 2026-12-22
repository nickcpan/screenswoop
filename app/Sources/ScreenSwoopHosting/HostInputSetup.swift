// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon

/// Nothing here runs an installer, requests privileges or activates a device on launch.
@MainActor
enum HostInputSetup {
    static let manager = URL(fileURLWithPath: "/Applications/ScreenSwoop Camera.app")
    static let microphonePath = "/Library/Audio/Plug-Ins/HAL/ScreenSwoopMicrophone.driver"

    static func installer(_ permission: IncomingPermission) -> URL? {
        guard permission.isInputDevice else { return nil }
        let name = permission == .camera ? "ScreenSwoopCamera" : "ScreenSwoopMicrophone"
        return Bundle.main.url(forResource: name, withExtension: "pkg")
    }

    static func status(_ permission: IncomingPermission, microphone: Bool, camera: Bool) -> HostInputStatus {
        switch permission {
        case .microphone:
            return microphoneStatus(
                deviceAvailable: microphone,
                driverInstalled: FileManager.default.fileExists(atPath: microphonePath),
                installerAvailable: installer(.microphone) != nil
            )
        case .camera:
            if camera { return .ready }
            if FileManager.default.fileExists(atPath: manager.path) { return .needsActivation }
        default:
            return .unavailable
        }
        return installer(permission) == nil ? .unavailable : .needsInstallation
    }

    nonisolated static func microphoneStatus(
        deviceAvailable: Bool, driverInstalled: Bool, installerAvailable: Bool
    ) -> HostInputStatus {
        if deviceAvailable { return .ready }
        if driverInstalled { return .microphoneNeedsReload(installerAvailable: installerAvailable) }
        return installerAvailable ? .needsInstallation : .unavailable
    }

    static func openInstaller(_ permission: IncomingPermission) -> Bool {
        guard let url = installer(permission) else { return false }
        return NSWorkspace.shared.open(url)
    }
}
