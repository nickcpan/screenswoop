// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import Combine
import OSLog
import SwiftDeskCore

public struct NetworkSettings: Equatable, Sendable {
    public static let defaultDirectAccessPort = Int(SwiftDeskProtocol.defaultPort)

    public var relay = ""
    public var relayToken = ""
    public var directAccessEnabled = true
    public var directAccessPort = ""
    public var lanDiscoveryEnabled = false

    public init(
        relay: String = "",
        relayToken: String = "",
        directAccessEnabled: Bool = true,
        directAccessPort: String = "",
        lanDiscoveryEnabled: Bool = false
    ) {
        self.relay = relay
        self.relayToken = relayToken
        self.directAccessEnabled = directAccessEnabled
        self.directAccessPort = directAccessPort
        self.lanDiscoveryEnabled = lanDiscoveryEnabled
    }

    public var relayConfiguration: RelayServerConfiguration? {
        let config = SelfHostedRelayProvider(serverInput: relay, authToken: relayToken).resolveRelayConfiguration()
        return config?.baseURL.host?.isEmpty == false ? config : nil
    }

    public var trimmedDirectAccessPort: String {
        directAccessPort.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var directAccessPortIsValid: Bool {
        let port = trimmedDirectAccessPort
        return port.isEmpty || (UInt16(port) ?? 0) > 0
    }
}

public enum NetworkSettingsSaveOutcome: Equatable, Sendable {
    case applied
    /// Another app changed the Relay address/token pair since this form's baseline.
    case conflict
    case unavailable

    public var error: NetworkSettingsSaveError? {
        switch self {
        case .applied: nil
        case .conflict: .conflict
        case .unavailable: .unavailable
        }
    }
}

public enum NetworkSettingsSaveError: LocalizedError, Sendable {
    case conflict
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .conflict:
            "Network settings were changed by another ScreenSwoop app. Review the latest values and apply again."
        case .unavailable:
            "Could not save network settings. Please try again."
        }
    }
}

private extension UserDefaults {
    // A single KVO-compatible key lets a background Direct instance notice
    // updates from the other edition without a control channel or polling.
    @objc dynamic var screenSwoopRelayCredentials: [String: String]? {
        dictionary(forKey: #keyPath(UserDefaults.screenSwoopRelayCredentials)) as? [String: String]
    }
}

/// Writers compare the form's original Relay credentials with a fresh snapshot under the
/// same directory lock. Readers always get the address and token from a single defaults value.
public struct NetworkSettingsStore {
    public init(preferences: ClientPreferences, directory: URL, localDefaults: UserDefaults) {
        self.preferences = preferences
        self.localDefaults = localDefaults
        self.directory = directory
    }

    public var relayChanges: AnyPublisher<Void, Never> {
        preferences.defaults.publisher(for: \.screenSwoopRelayCredentials, options: [.new])
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private let localDefaults: UserDefaults
    private static let logger = Logger(subsystem: "xyz.pan1c.remote", category: "NetworkSettings")
    private let preferences: ClientPreferences
    let directory: URL

    private enum Keys {
        static let credentials = #keyPath(UserDefaults.screenSwoopRelayCredentials)
        static let directAccessEnabled = "native.network.directAccessEnabled"
        static let directAccessPort = "native.network.directAccessPort"
        static let lanDiscovery = "native.network.lanDiscovery"
    }

    public func read() -> NetworkSettings {
        let pair = preferences.defaults.screenSwoopRelayCredentials
        return NetworkSettings(
            relay: pair?["server"] ?? "",
            relayToken: pair?["token"] ?? "",
            directAccessEnabled: localDefaults.object(forKey: Keys.directAccessEnabled) as? Bool ?? true,
            directAccessPort: localDefaults.string(forKey: Keys.directAccessPort) ?? "",
            lanDiscoveryEnabled: localDefaults.object(forKey: Keys.lanDiscovery) as? Bool ?? false
        )
    }

    public func setDirectAccessEnabled(_ enabled: Bool) {
        localDefaults.set(enabled, forKey: Keys.directAccessEnabled)
    }

    public func save(_ draft: NetworkSettings, changingFrom baseline: NetworkSettings) -> NetworkSettingsSaveOutcome {
        let credentials = draft.relayCredentials
        let original = baseline.relayCredentials
        let relayEdited = credentials != original
        // UserDefaults caches values across processes. Refresh after acquiring the lock and
        // flush before releasing it so the next editor compares against this commit.
        if relayEdited {
            guard let lock = SharedDirectoryLock(directory: directory) else {
                Self.logger.error("Could not lock the relay settings directory")
                return .unavailable
            }
            defer { lock.release() }
            guard preferences.synchronize() else {
                Self.logger.error("Could not refresh relay preferences before saving")
                return .unavailable
            }
            let latest = read().relayCredentials
            guard latest == original || latest == credentials else { return .conflict }
            if latest != credentials {
                preferences.defaults.set(credentials, forKey: Keys.credentials)
                guard preferences.synchronize() else {
                    Self.logger.error("Could not flush relay preferences after saving")
                    return .unavailable
                }
            }
        }
        if draft.directAccessEnabled != baseline.directAccessEnabled {
            setDirectAccessEnabled(draft.directAccessEnabled)
        }
        if draft.trimmedDirectAccessPort != baseline.trimmedDirectAccessPort {
            localDefaults.set(draft.trimmedDirectAccessPort, forKey: Keys.directAccessPort)
        }
        if draft.lanDiscoveryEnabled != baseline.lanDiscoveryEnabled {
            localDefaults.set(draft.lanDiscoveryEnabled, forKey: Keys.lanDiscovery)
        }
        return .applied
    }
}

private extension NetworkSettings {
    var relayCredentials: [String: String] {
        [
            "server": relay.trimmingCharacters(in: .whitespacesAndNewlines),
            "token": relayToken.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
    }
}
