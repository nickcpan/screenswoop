// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon

/// Nothing here runs an installer, requests privileges or activates a device on launch.
@MainActor
enum HostInputSetup {
    static let microphonePath = "/Library/Audio/Plug-Ins/HAL/ScreenSwoopMicrophone.driver"

    static func installer(_ permission: IncomingPermission) -> URL? {
        guard permission == .microphone else { return nil }
        return Bundle.main.url(forResource: "ScreenSwoopMicrophone", withExtension: "pkg")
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
            return camera ? .ready : .needsActivation
        default:
            return .unavailable
        }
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
        let receipt = URL(fileURLWithPath: "/var/db/receipts/xyz.pan1c.remote.microphone.pkg.plist")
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
