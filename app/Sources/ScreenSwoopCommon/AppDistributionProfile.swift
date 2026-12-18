// Copyright 2026 SwiftDesk Contributors
// Licensed under the Apache License, Version 2.0

import AppKit
import Foundation
import SwiftDeskCore

/// Only Direct supplies the factory for a local sharing service.
public final class AppDistributionProfile: @unchecked Sendable {
    public let product: ProductCapabilities
    public let appDisplayName: String
    public let identityRelativePath: String
    public let logRelativePath: String
    public let keychainService: String
    public let appGroupIdentifier: String?
    public let entitlements: any PurchaseEntitlements
    public let hostHelpURL: URL
    public let makeHost: HostFactory?
    /// Optional non-sandboxed relaunch action (nil in App Store Sandbox builds so `/bin/sh` is never spawned).
    public let relaunchApp: (@MainActor () -> Bool)?

    public init(
        product: ProductCapabilities,
        appDisplayName: String,
        identityRelativePath: String,
        logRelativePath: String,
        keychainService: String,
        appGroupIdentifier: String? = ScreenSwoopAppGroup.currentIdentifier(),
        entitlements: any PurchaseEntitlements = DefaultPurchaseEntitlements.freeAndSelfHosted,
        hostHelpURL: URL = URL(string: "https://github.com/nickcpan/screenswoop#screenswoop-host")!,
        makeHost: HostFactory? = nil,
        relaunchApp: (@MainActor () -> Bool)? = nil
    ) {
        self.product = product
        self.appDisplayName = appDisplayName
        self.identityRelativePath = identityRelativePath
        self.logRelativePath = logRelativePath
        self.keychainService = keychainService
        self.appGroupIdentifier = appGroupIdentifier
        self.entitlements = entitlements
        self.hostHelpURL = hostHelpURL
        self.makeHost = product.hasEmbeddedHost ? makeHost : nil
        self.relaunchApp = relaunchApp
    }

    /// Team-scoped App Group container URL (`<TeamID>.screenswoop`) shared by Store and Direct.
    /// `nil` for ad-hoc builds without the App Group entitlement.
    public var sharedIdentityDirectoryURL: URL? {
        guard let appGroupIdentifier, !appGroupIdentifier.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// Client preferences only. Local sharing credentials stay in Direct.
    public var sharedDefaults: UserDefaults? {
        guard let appGroupIdentifier, !appGroupIdentifier.isEmpty else { return nil }
        return UserDefaults(suiteName: appGroupIdentifier)
    }

    /// Fallback identity location for ad-hoc builds without the App Group entitlement.
    public var fallbackIdentityFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(identityRelativePath)
    }

    public var logFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs")
            .appendingPathComponent(logRelativePath)
    }

    public func loadIdentity() -> DeviceIdentity {
        if let directory = sharedIdentityDirectoryURL {
            return SharedDeviceIdentityStore.loadOrCreate(in: directory)
        }
        return (try? DeviceIdentity.loadOrCreate(at: fallbackIdentityFileURL)) ?? DeviceIdentity()
    }

    /// Fallback profile used in unit tests and previews when no executable entry point has configured a runtime.
    public static func syntheticFallback(
        channel: DistributionChannel = .direct
    ) -> AppDistributionProfile {
        let product: ProductCapabilities
        switch channel {
        case .direct: product = .direct
        case .appStore: product = .appStore
        case .iosAppStore: product = .iosAppStore
        }
        return AppDistributionProfile(
            product: product,
            appDisplayName: "ScreenSwoop",
            identityRelativePath: "ScreenSwoop/device-identity.key",
            logRelativePath: "ScreenSwoop/screenswoop.log",
            keychainService: channel == .appStore ? "xyz.pan1c.remote.store.connection" : "xyz.pan1c.remote.connection",
            appGroupIdentifier: nil
        )
    }
}

/// Process-wide active distribution profile, configured once by each executable's `@main` entry point.
public enum AppDistribution {
    private static let lock = NSLock()
    private static var _current: AppDistributionProfile = .syntheticFallback(channel: .direct)

    public static var current: AppDistributionProfile {
        lock.withLock { _current }
    }

    public static func configure(_ profile: AppDistributionProfile) {
        lock.withLock { _current = profile }
    }
}
