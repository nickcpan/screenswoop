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

    static func openInstaller(_ permission: IncomingPermission) async -> HostInputInstaller? {
        guard let package = installer(permission),
              let installer = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.installer")
        else { return nil }
        let receiptName = permission == .microphone ? "xyz.pan1c.remote.microphone.pkg" : "xyz.pan1c.remote.camera.pkg"
        let receipt = URL(fileURLWithPath: "/var/db/receipts/\(receiptName).plist")
        func receiptDate() -> Date? {
            // Bypass URL resource caching across the installation.
            let attributes = try? FileManager.default.attributesOfItem(atPath: receipt.path)
            return attributes?[.modificationDate] as? Date
        }
        let previous = receiptDate()
        let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.installer")
            .map(\.processIdentifier))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        guard let application = try? await NSWorkspace.shared.open(
            [package], withApplicationAt: installer, configuration: configuration
        ), !existing.contains(application.processIdentifier) else { return nil }
        // Closing Installer also happens on cancellation and failure. Require a fresh
        // receipt from this attempt and separately verify the device before enabling.
        return HostInputInstaller(hasExited: { application.isTerminated }, hasInstalledPackage: {
            guard let current = receiptDate() else { return false }
            return previous == nil || current != previous
        })
    }
}
