// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Darwin
import Foundation
import SwiftDeskCore
import Security

/// Only the client identity, device list, and network preferences cross distribution channels.
public enum ScreenSwoopAppGroup {
    public static func currentIdentifier() -> String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String]
        else { return nil }
        return groups.first { $0.hasSuffix(identifierSuffix) }
    }

    public static let identifierSuffix = ".screenswoop"

    public static func identifier(teamID: String?) -> String? {
        guard let teamID, !teamID.isEmpty else { return nil }
        return teamID + identifierSuffix
    }
}

/// Keep the defaults object and its synchronization domain together. An App Group's
/// UserDefaults.synchronize() can fail on the any-user search domain even when the
/// current user's preferences are writable.
public struct ClientPreferences {
    public let defaults: UserDefaults
    private let suiteName: String?

    public init(local defaults: UserDefaults) {
        self.defaults = defaults
        suiteName = nil
    }

    public init?(suiteName: String) {
        guard !suiteName.isEmpty, let defaults = UserDefaults(suiteName: suiteName) else { return nil }
        self.defaults = defaults
        self.suiteName = suiteName
    }

    public func synchronize() -> Bool {
        guard let suiteName else { return defaults.synchronize() }
        return CFPreferencesSynchronize(suiteName as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}

/// Stores the one Ed25519 device identity per Mac inside the shared App Group container.
/// The read-generate-write cycle is serialized with a cross-process file lock so two apps
/// launching for the first time at the same moment always converge on the same identity.
public enum SharedDeviceIdentityStore {
    public static let identityFileName = "device-identity.key"

    @discardableResult
    public static func loadOrCreate(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> DeviceIdentity {
        let url = directory.appendingPathComponent(identityFileName)
        // Atomic writes mean a complete, valid key is safe to read without taking the lock.
        if let identity = readIdentity(at: url) {
            return identity
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return DeviceIdentity()
        }

        guard let lock = SharedDirectoryLock(directory: directory) else {
            // Without a reliable inter-process lock, never write: writing a racing key would
            // leave this process and the on-disk identity permanently out of sync.
            return DeviceIdentity()
        }
        defer { lock.release() }

        // Another app may have generated the identity while this one waited for the lock.
        if let identity = readIdentity(at: url) {
            return identity
        }

        let identity = DeviceIdentity()
        writeIdentity(identity, to: url, fileManager: fileManager)
        return identity
    }

    private static func readIdentity(at url: URL) -> DeviceIdentity? {
        guard let raw = try? Data(contentsOf: url),
              let identity = try? DeviceIdentity(rawPrivateKey: raw) else {
            return nil
        }
        return identity
    }

    private static func writeIdentity(_ identity: DeviceIdentity, to url: URL, fileManager: FileManager) {
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try identity.rawPrivateKey.write(to: url, options: .atomic)
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // The in-memory identity still works for this launch if the shared container is unavailable.
        }
    }
}

/// Cross-process exclusive lock on an existing shared directory.
public struct SharedDirectoryLock {
    private let descriptor: Int32

    public init?(directory: URL) {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(fd)
                return nil
            }
        }
        descriptor = fd
    }

    public func release() {
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
