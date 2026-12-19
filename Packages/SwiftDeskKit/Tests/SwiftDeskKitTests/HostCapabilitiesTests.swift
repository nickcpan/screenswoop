// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreVideo
import Foundation
import Network
import XCTest
@testable import SwiftDeskCore
@testable import SwiftDeskClient
@testable import SwiftDeskHostCore
@testable import SwiftDeskHostFull
@testable import SwiftDeskKit

final class HostCapabilitiesTests: XCTestCase {
    func testOnlyDirectIncludesAnEmbeddedHost() {
        XCTAssertEqual(DistributionChannel.allCases, [.direct, .appStore, .iosAppStore])
        XCTAssertTrue(ProductCapabilities.direct.hasClient)
        XCTAssertTrue(ProductCapabilities.direct.hasEmbeddedHost)
        XCTAssertEqual(ProductCapabilities.direct.embeddedHostEdition, .full)

        for store in [ProductCapabilities.appStore, .iosAppStore] {
            XCTAssertTrue(store.hasClient)
            XCTAssertTrue(store.isSandboxed)
            XCTAssertFalse(store.hasEmbeddedHost)
            XCTAssertNil(store.embeddedHostEdition)
        }
    }

    func testViewOnlyHostRejectsAdaptiveResizeAndInputOnServer() async throws {
        final class Box<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var value: T
            init(_ value: T) { self.value = value }
            func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
            func get() -> T { lock.withLock { value } }
        }
        let receivedInputs = Box<[RemoteInputEvent]>([])
        let receivedClipboard = Box<[ClipboardPayload]>([])

        let runtime = FakeRuntime(
            edition: .basic,
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            capabilities: HostCapabilities(
                edition: .basic,
                screenCapture: true,
                systemAudio: true,
                remoteInput: false,
                adaptiveDisplay: false,
                hiDPI: false,
                displaySwitching: true,
                clipboard: false,
                fileTransfer: false,
                lockScreenOnDisconnect: false,
                physicalDisplayManagement: false,
                cursorShapeSync: false
            ),
            onInput: { ev in receivedInputs.mutate { $0.append(ev) } },
            onClipboard: { cb in receivedClipboard.mutate { $0.append(cb) } }
        )

        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "View-Only Host",
            port: 0,
            runtime: runtime,
            policy: HostPolicy(
                allowAudio: true,
                allowInput: true, // Policy asks for true, but Basic runtime MUST still enforce false
                allowAdaptiveDisplay: true,
                allowDisplaySwitching: true,
                allowClipboard: true,
                allowFileTransfer: true,
                lockScreenOnDisconnect: false
            )
        ))

        let port = try await host.start()
        defer { Task { await host.stop() } }

        let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(),
            clientName: "Viewer",
            preferences: SessionPreferences(
                preferredCodec: .hevc,
                targetFPS: 30,
                initialBitrateBps: 4_000_000,
                audioEnabled: true,
                clipboardEnabled: true,
                adaptiveDisplay: true
            )
        ))
        client.setCallbacks(onVideoFrame: { _ in })

        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.hostCapabilities.edition, .basic)
        XCTAssertFalse(info.hostCapabilities.adaptiveDisplay)
        XCTAssertFalse(info.hostCapabilities.hiDPI)
        XCTAssertFalse(info.hostCapabilities.remoteInput)
        XCTAssertFalse(info.hostCapabilities.clipboard)
        XCTAssertFalse(info.hostCapabilities.fileTransfer)
        XCTAssertEqual(info.negotiated.adaptiveDisplay, false)
        XCTAssertEqual(info.negotiated.inputAllowed, false)
        XCTAssertEqual(info.negotiated.clipboardEnabled, false)
        XCTAssertEqual(info.negotiated.fileTransferAccepted, false)

        // Even if a client forcibly sends viewportResize, input, or clipboard, server must reject/drop them.
        let ack = try await client.requestViewportResize(widthPoints: 1200, heightPoints: 800, scaleFactor: 2.0)
        XCTAssertFalse(ack.accepted)
        XCTAssertNotNil(ack.errorMessage)

        try await client.sendInput(.mouseDown(button: .left, x: 0.5, y: 0.5, clickCount: 1))
        try await client.sendInput(.textInput(text: "blocked"))
        try await client.sendClipboard(ClipboardPayload(kind: .plainText, data: Data("nope".utf8), sequence: 1))
        _ = try await client.ping()

        XCTAssertTrue(receivedInputs.get().isEmpty, "Basic read-only host must reject all remote input events")
        XCTAssertTrue(receivedClipboard.get().isEmpty, "Host must reject clipboard payloads when capability is disabled")

        await client.disconnect()
        await host.stop()
    }

    func testFullHostCapabilitiesNegotiatedAndSessionTrackedAndDisconnectedByHost() async throws {
        let runtime = FakeRuntime(
            edition: .full,
            frameSource: SyntheticFrameSource(width: 640, height: 360),
            capabilities: .fullDefault
        )
        let sessionsLock = NSLock()
        let connectedExp = expectation(description: "Host tracked active session")
        let fulfilled = LockedBool()
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(),
            hostName: "Full Host Mac",
            port: 0,
            runtime: runtime,
            policy: HostPolicy(
                allowAudio: true,
                allowInput: true,
                allowAdaptiveDisplay: true,
                allowDisplaySwitching: true,
                allowClipboard: true,
                allowFileTransfer: false,
                lockScreenOnDisconnect: false
            ),
            onActiveSessionsChanged: { list in
                if list.count == 1, sessionsLock.withLock({ fulfilled.markOnce() }) {
                    connectedExp.fulfill()
                }
            }
        ))

        let port = try await host.start()
        defer { Task { await host.stop() } }

        let disconnectedExp = expectation(description: "Client disconnected by host")
        let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(),
            clientName: "Store Viewer"
        ))
        client.setCallbacks(onVideoFrame: { _ in }, onDisconnect: { _ in
            disconnectedExp.fulfill()
        })

        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.hostCapabilities.edition, .full)
        XCTAssertTrue(info.hostCapabilities.adaptiveDisplay)
        XCTAssertTrue(info.hostCapabilities.hiDPI)
        XCTAssertTrue(info.hostCapabilities.remoteInput)
        XCTAssertTrue(info.hostCapabilities.displaySwitching)
        XCTAssertFalse(info.hostCapabilities.fileTransfer)

        await fulfillment(of: [connectedExp], timeout: 5)
        XCTAssertEqual(host.activeSessionCount, 1)
        XCTAssertEqual(host.currentSessions().first?.clientName, "Store Viewer")
        XCTAssertFalse(host.reserveIdleShutdownForHandoff(), "A viewer must prevent automatic listener shutdown")
        _ = try await client.ping()

        await host.disconnectAllSessions(reason: "Host stopped sharing")
        await fulfillment(of: [disconnectedExp], timeout: 5)
        XCTAssertEqual(host.activeSessionCount, 0)
        await host.stop()
    }

    func testLastViewerLocksAfterMissedRequestDespitePendingHandshake() async throws {
        let runtime = FakeRuntime(edition: .full,
                                  frameSource: SyntheticFrameSource(width: 640, height: 360),
                                  capabilities: .fullDefault, lockOnAttempt: 2)
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Lock Test", port: 0,
            lockScreenOnDisconnect: true, runtime: runtime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertTrue(info.hostCapabilities.lockScreenOnDisconnect)

        // A second tunnel has reached the challenge but is not a viewer.
        let pending = try await QUICPeerTunnel.connect(to: .hostPort(
            host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))))
        defer { pending.close() }
        let peer = DeviceIdentity()
        let hello = ClientHello(clientDeviceID: peer.deviceID, clientPublicKey: peer.publicKeyData,
                                clientName: "Pending", clientNonce: Data(repeating: 1, count: 32),
                                preferences: SessionPreferences())
        try await pending.send(kind: .control, payload: WireCodec.encodeControl(.clientHello(hello)))
        let (_, challenge) = try await pending.receive()
        guard case .serverChallenge = try WireCodec.decodeControl(challenge) else {
            return XCTFail("Expected a pending challenge")
        }
        XCTAssertEqual(host.activeSessionCount, 1)
        await client.disconnect()
        for _ in 0..<80 where !runtime.isScreenLocked() {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(host.activeSessionCount, 0)
        XCTAssertTrue(runtime.isScreenLocked())
        XCTAssertEqual(runtime.lockAttempts, 2)
        await host.stop()
    }

    func testReconnectCancelsDisconnectLockRetriesAndHostShutdownDoesNotLock() async throws {
        let runtime = FakeRuntime(edition: .full,
                                  frameSource: SyntheticFrameSource(width: 640, height: 360),
                                  capabilities: .fullDefault, lockOnAttempt: 2)
        let host = SwiftDeskHost(configuration: .init(
            identity: DeviceIdentity(), hostName: "Reconnect Test", port: 0,
            lockScreenOnDisconnect: true, runtime: runtime
        ))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "First"))
        _ = try await client.connect(host: "127.0.0.1", port: port)
        await client.disconnect()
        for _ in 0..<80 where runtime.lockAttempts == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(runtime.lockAttempts, 1)
        let next = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Second"))
        _ = try await next.connect(host: "127.0.0.1", port: port)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(host.activeSessionCount, 1)
        await host.stop()
        XCTAssertEqual(runtime.lockAttempts, 1)
        XCTAssertFalse(runtime.isScreenLocked())
    }

    func testLegacyHostCapabilitiesInference() {
        var prefs = SessionPreferences(audioEnabled: true, clipboardEnabled: false, adaptiveDisplay: false)
        prefs.inputAllowed = false
        prefs.fileTransferAccepted = false
        let inferred = HostCapabilities.inferredFromLegacy(prefs)
        XCTAssertFalse(inferred.adaptiveDisplay)
        XCTAssertFalse(inferred.hiDPI)
        XCTAssertFalse(inferred.remoteInput)
        XCTAssertFalse(inferred.clipboard)
        XCTAssertFalse(inferred.fileTransfer)
        XCTAssertTrue(inferred.systemAudio)
    }

    #if os(macOS)
    func testRollbackRestoresDesktopBeforeRebindingAndFallsBackOnUnplug() async {
        var order: [String] = []
        let resumed = await ScreenCaptureEngine.recoverCapture(
            stopStream: { order.append("stop") },
            restoreDesktop: { order.append("restore") },
            candidates: { [7, 7, 0, 42] },
            bind: { id in
                order.append("bind \(id)")
                if id == 7 { throw ScreenCaptureError.noDisplayAvailable }
            })
        XCTAssertTrue(resumed)
        XCTAssertEqual(order, ["stop", "restore", "bind 7", "bind 42"])
    }

    func testExclusiveFullHostLeaseReleasesAfterShutdown() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try withExtendedLifetime(FullHostLease(directory: directory)) {
            XCTAssertThrowsError(try FullHostLease(directory: directory))
        }
        XCTAssertNoThrow(try FullHostLease(directory: directory))
    }

    #endif
}

private final class LockedBool: @unchecked Sendable {
    private var done = false
    func markOnce() -> Bool {
        if done { return false }
        done = true
        return true
    }
}

private final class FakeRuntime: HostRuntime, @unchecked Sendable {
    let edition: HostEdition
    let frameSource: any HostFrameSource
    private let caps: HostCapabilities
    private let lockOnAttempt: Int?
    private let stateLock = NSLock()
    private var attempts = 0
    var lockAttempts: Int { stateLock.withLock { attempts } }

    func lockScreenOnDisconnect() {
        stateLock.withLock { attempts += 1 }
    }

    func isScreenLocked() -> Bool {
        guard let lockOnAttempt else { return false }
        return lockAttempts >= lockOnAttempt
    }
    private let onInput: (@Sendable (RemoteInputEvent) -> Void)?
    private let onClipboard: (@Sendable (ClipboardPayload) -> Void)?

    init(
        edition: HostEdition,
        frameSource: any HostFrameSource,
        capabilities: HostCapabilities,
        lockOnAttempt: Int? = nil,
        onInput: (@Sendable (RemoteInputEvent) -> Void)? = nil,
        onClipboard: (@Sendable (ClipboardPayload) -> Void)? = nil
    ) {
        self.edition = edition
        self.frameSource = frameSource
        self.caps = capabilities
        self.lockOnAttempt = lockOnAttempt
        self.onInput = onInput
        self.onClipboard = onClipboard
    }

    func currentCapabilities() -> HostCapabilities { caps }

    func permissionState() -> HostPermissionState {
        HostPermissionState(
            screenRecording: true,
            accessibility: caps.remoteInput,
            postEvents: caps.remoteInput,
            supportsInputPermissions: edition == .full
        )
    }

    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState {
        permissionState()
    }

    func injectInput(_ event: RemoteInputEvent) {
        onInput?(event)
    }

    func applyRemoteClipboard(_ payload: ClipboardPayload) {
        onClipboard?(payload)
    }
}
