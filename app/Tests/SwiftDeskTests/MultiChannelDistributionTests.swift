// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskClient
import SwiftDeskHostCore
@testable import SwiftDesk

@MainActor
final class MultiChannelDistributionTests: XCTestCase {
    func testStoreCannotStartSharingEvenWithSavedOptIn() async throws {
        let name = "ScreenSwoopTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "native.host.incomingEnabled")
        defaults.set("not-a-client-setting", forKey: "native.host.permanentPassword")
        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        XCTAssertTrue(profile.product.isSandboxed)
        XCTAssertFalse(profile.product.hasEmbeddedHost)
        XCTAssertNil(profile.product.embeddedHostEdition)
        XCTAssertFalse(profile.product.supportsSystemShortcutEventTap)
        XCTAssertFalse(profile.product.supportsProcessRelaunch)
        XCTAssertNil(profile.relaunchApp)
        XCTAssertNil(profile.makeHost)
        XCTAssertEqual(profile.hostHelpURL.fragment, "screenswoop-host")

        let core = CoreClient(profile: profile, defaults: defaults)
        let access = HostAccess(core: core, defaults: defaults)
        XCTAssertTrue(access.supportedPermissions.isEmpty)
        XCTAssertFalse(access.isReadyForEmbeddedHost)
        XCTAssertFalse(access.canRelaunchAutomatically)
        core.connect()
        core.setIncomingEnabled(true)
        core.setDirectAccessEnabled(false)
        core.setPermanentPassword("ignored")
        let saved = expectation(description: "Client settings saved")
        core.saveNetworkSettings(NetworkSettings(directAccessEnabled: false, directAccessPort: "9999",
                                                  lanDiscoveryEnabled: true), changingFrom: NetworkSettings()) { result in
            if case .failure(let error) = result { XCTFail(error.localizedDescription) }
            saved.fulfill()
        }
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertTrue(core.isDiscoveringLocalHosts)
        XCTAssertNil(defaults.object(forKey: "native.network.directAccessEnabled"))
        XCTAssertNil(defaults.object(forKey: "native.network.directAccessPort"))
        XCTAssertEqual(defaults.string(forKey: "native.host.permanentPassword"), "not-a-client-setting")
        XCTAssertEqual(core.status?.hostRunning, false)
        XCTAssertEqual(core.status?.temporaryPassword, "")
        XCTAssertNil(core.status?.hostPreferences)
        await core.shutdownCore()
        XCTAssertFalse(core.isDiscoveringLocalHosts)
    }

    func testDirectProfileUsesFullHostAndRequiresBothPermissions() {
        let directProfile = AppDistributionProfile.syntheticFallback(channel: .direct)
        XCTAssertEqual(directProfile.product.channel, .direct)
        XCTAssertFalse(directProfile.product.isSandboxed)
        XCTAssertEqual(directProfile.product.embeddedHostEdition, .full)
        XCTAssertTrue(directProfile.product.supportsSystemShortcutEventTap)
        XCTAssertTrue(directProfile.product.supportsProcessRelaunch)

        let core = CoreClient(profile: directProfile)
        core.isPreview = true
        let access = HostAccess(core: core, defaults: nil)
        XCTAssertEqual(access.supportedPermissions, [.screenRecording, .accessibility])

        access.applySnapshot(HostPermissionSnapshot(screenRecording: true, accessibility: false, inputControl: false))
        XCTAssertFalse(access.isReadyForEmbeddedHost)

        access.applySnapshot(HostPermissionSnapshot(screenRecording: true, accessibility: true, inputControl: true))
        XCTAssertTrue(access.isReadyForEmbeddedHost)
    }

    func testStoreClientConnectingToFullHostEnablesRemoteAdaptiveDisplay() async throws {
        // Store client connecting to a Full Host MUST still receive full remote adaptive Retina capabilities.
        let fullHostRuntime = FrameSourceHostRuntime(
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            edition: .full,
            capabilities: .fullDefault,
            onInputEvent: { _ in }
        )
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Full Remote Mac",
            port: 0,
            runtime: fullHostRuntime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }

        let storeCore = CoreClient(profile: .syntheticFallback(channel: .appStore))
        storeCore.connect()
        try await Task.sleep(for: .milliseconds(150))

        let connected = expectation(description: "Store client connected to Full Host")
        storeCore.onConnected = { connected.fulfill() }
        storeCore.startSession(peer: "127.0.0.1:\(port)", password: "", forceRelay: false)
        await fulfillment(of: [connected], timeout: 5)

        XCTAssertTrue(storeCore.peerSupportsAdaptiveDisplay)
        XCTAssertTrue(storeCore.peerSupportsHiDPI)
        XCTAssertTrue(storeCore.remoteInputAllowed)
        XCTAssertEqual(storeCore.peerHostEdition, .full)

        storeCore.closeSession()
        await storeCore.shutdownCore()
        await host.stop()
    }

    func testClientConnectingToBasicHostDisablesAdaptiveDisplayAndInputInUIState() async throws {
        let basicHostRuntime = FrameSourceHostRuntime(
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            edition: .basic,
            capabilities: .basicDefault
        )
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "View-only Mac",
            port: 0,
            runtime: basicHostRuntime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }

        let clientCore = CoreClient(profile: .syntheticFallback(channel: .direct))
        clientCore.connect()
        try await Task.sleep(for: .milliseconds(150))

        let connected = expectation(description: "Client connected to Basic Host")
        clientCore.onConnected = { connected.fulfill() }
        clientCore.startSession(peer: "127.0.0.1:\(port)", password: "", forceRelay: false)
        await fulfillment(of: [connected], timeout: 5)

        XCTAssertFalse(clientCore.peerSupportsAdaptiveDisplay)
        XCTAssertFalse(clientCore.peerSupportsHiDPI)
        XCTAssertFalse(clientCore.remoteInputAllowed)
        XCTAssertFalse(clientCore.remoteFileTransferAllowed)
        XCTAssertEqual(clientCore.peerHostEdition, .basic)

        clientCore.closeSession()
        await clientCore.shutdownCore()
        await host.stop()
    }
}
