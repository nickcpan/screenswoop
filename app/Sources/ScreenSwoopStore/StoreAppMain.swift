// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import Foundation
import ScreenSwoopCommon
import SwiftDesk
import SwiftDeskCore
import SwiftUI

/// Sandboxed remote desktop client.
@main
struct ScreenSwoopStoreApp: App {
    @NSApplicationDelegateAdaptor(ScreenSwoopAppDelegate.self) private var appDelegate
    @StateObject private var appState: ScreenSwoopAppState

    init() {
        AppDistribution.configure(AppDistributionProfile(
            product: .appStore,
            appDisplayName: "ScreenSwoop",
            identityRelativePath: "ScreenSwoop/device-identity.key",
            logRelativePath: "ScreenSwoop/screenswoop.log",
            keychainService: "xyz.pan1c.remote.store.connection",
            relaunchApp: nil
        ))
        ScreenSwoopAppDelegate.onLaunchHook = nil
        _appState = StateObject(wrappedValue: ScreenSwoopAppState())
    }

    var body: some Scene {
        ScreenSwoopMainScenes(
            appDelegate: appDelegate,
            core: appState.core,
            windowChrome: appState.windowChrome,
            hosts: appState.hosts,
            access: appState.access
        )
    }
}
