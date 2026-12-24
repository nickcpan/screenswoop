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

    static func microphoneUpdateVersion() -> String? {
        microphoneUpdateVersion(
            application: Bundle.main.bundleURL,
            installedDriver: URL(fileURLWithPath: microphonePath),
            installer: installer(.microphone)
        )
    }

    static func microphoneUpdateVersion(application: URL, installedDriver: URL, installer: URL?) -> String? {
        var isDirectory: ObjCBool = false
        guard let installer,
              FileManager.default.fileExists(atPath: installer.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              let bundled = bundleInfo(at: application)?["ScreenSwoopMicrophoneDriverVersion"] as? String,
              let bundledBuild = InputComponentBuild(bundled),
              let installedBuild = installedMicrophoneBuild(at: installedDriver),
              installedBuild < bundledBuild
        else { return nil }
        return bundled
    }

    static func installedMicrophoneBuild(at driver: URL) -> InputComponentBuild? {
        guard let info = bundleInfo(at: driver),
              info["CFBundleIdentifier"] as? String == "xyz.pan1c.remote.microphone.driver",
              let version = info["CFBundleVersion"] as? String else { return nil }
        return InputComponentBuild(version)
    }

    private static func bundleInfo(at bundle: URL) -> [String: Any]? {
        // Read from disk so a package installation can replace metadata within this process's lifetime.
        guard let data = try? Data(contentsOf: bundle.appending(path: "Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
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
              let version = bundleInfo(at: Bundle.main.bundleURL)?["ScreenSwoopMicrophoneDriverVersion"] as? String,
              let expectedBuild = InputComponentBuild(version),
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
            guard let current = receiptDate(), current != previous else { return false }
            return installedMicrophoneBuild(at: URL(fileURLWithPath: microphonePath)) == expectedBuild
        })
    }
}
