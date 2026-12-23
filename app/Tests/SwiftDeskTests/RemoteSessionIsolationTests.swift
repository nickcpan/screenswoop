// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import SwiftDeskCore
import SwiftDeskHostCore
import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteSessionIsolationTests: XCTestCase {
    func testTwoLoopbackSessionsConnectAndDisconnectIndependently() async throws {
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore))
        core.connect()
        let leftHost = makeHost(named: "Left test host")
        let rightHost = makeHost(named: "Right test host")
        defer { Task { await leftHost.stop(); await rightHost.stop() } }
        let leftPort = try await leftHost.start()
        let rightPort = try await rightHost.start()
        let left = RemoteSession(core: core)
        let right = RemoteSession(core: core)
        let leftConnected = expectation(description: "Left session connected")
        let rightConnected = expectation(description: "Right session connected")
        left.onConnected = { leftConnected.fulfill() }
        right.onConnected = { rightConnected.fulfill() }
        let leftClosed = expectation(description: "Left session closed by host")
        left.onSessionClosed = { leftClosed.fulfill() }
        var rightCloseCount = 0
        right.onSessionClosed = { rightCloseCount += 1 }

        left.startSession(peer: "127.0.0.1:\(leftPort)", password: "", forceRelay: false)
        right.startSession(peer: "127.0.0.1:\(rightPort)", password: "", forceRelay: false)
        XCTAssertTrue(core.hasRemoteSession)
        await fulfillment(of: [leftConnected, rightConnected], timeout: 5)

        XCTAssertTrue(left.sessionReady)
        XCTAssertTrue(right.sessionReady)
        XCTAssertEqual(left.peerHostname, "Left test host")
        XCTAssertEqual(right.peerHostname, "Right test host")
        XCTAssertNotEqual(left.sessionID, right.sessionID)
        let rightID = try XCTUnwrap(right.sessionID)
        left.setSessionAudioEnabled(false)
        XCTAssertFalse(left.sessionAudioEnabled)
        XCTAssertTrue(right.sessionAudioEnabled)

        await leftHost.disconnectAllSessions()
        await fulfillment(of: [leftClosed], timeout: 5)
        XCTAssertFalse(left.sessionReady)
        XCTAssertNil(left.sessionID)
        XCTAssertEqual(left.connectionState, "closed")
        XCTAssertTrue(right.sessionReady)
        XCTAssertEqual(right.sessionID, rightID)
        XCTAssertEqual(rightCloseCount, 0)
        XCTAssertTrue(core.hasRemoteSession)

        await core.shutdownCore()
        XCTAssertEqual(rightCloseCount, 1)
        XCTAssertNil(right.sessionID)
        XCTAssertFalse(core.hasRemoteSession)
        await leftHost.stop()
        await rightHost.stop()
    }

    private func makeHost(named name: String) -> SwiftDeskHost {
        SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: name,
            port: 0,
            frameSource: SyntheticFrameSource(width: 640, height: 360)
        ))
    }
}
