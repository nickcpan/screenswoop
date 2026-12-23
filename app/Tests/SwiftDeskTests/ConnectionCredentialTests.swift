import XCTest
import SwiftDeskClient
import SwiftDeskCore
import SwiftDeskHostCore
@testable import SwiftDesk

final class ConnectionCredentialTests: XCTestCase {
    func testSaveLoadUpdateAndRemoveRoundTripWithNormalizedPeerID() throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let groupedPeer = "160 634 991"
        let normalizedPeer = "160634991"
        defer { try? ConnectionCredential.remove(for: normalizedPeer, service: service) }

        XCTAssertNil(try ConnectionCredential.load(for: groupedPeer, service: service))

        let initial = ConnectionCredential(password: "first!pass", hostDeviceID: "160634991")
        try initial.save(for: groupedPeer, service: service)
        XCTAssertEqual(try ConnectionCredential.load(for: normalizedPeer, service: service), initial)

        let updated = ConnectionCredential(password: "second@pass", hostDeviceID: "160634991")
        try updated.save(for: normalizedPeer, service: service)
        XCTAssertEqual(try ConnectionCredential.load(for: groupedPeer, service: service), updated)

        try ConnectionCredential.remove(for: groupedPeer, service: service)
        XCTAssertNil(try ConnectionCredential.load(for: normalizedPeer, service: service))
        // Removing an already-absent credential succeeds silently.
        try ConnectionCredential.remove(for: normalizedPeer, service: service)
    }

    func testBlankPeerIsIgnored() throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let credential = ConnectionCredential(password: "secret", hostDeviceID: "123456789")
        try credential.save(for: "  \n ", service: service)
        XCTAssertNil(try ConnectionCredential.load(for: "  ", service: service))
        try ConnectionCredential.remove(for: "", service: service)
    }

    func testCredentialIndicatorsFollowCanonicalIDAndService() throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let id = "A4F9-2B1C-8E3D-7F01"
        let compact = "a4f92b1c8e3d7f01"
        defer { try? ConnectionCredential.remove(for: id, service: service) }

        XCTAssertEqual(try ConnectionCredential.savedAccounts(service: service), [])
        XCTAssertFalse(try ConnectionCredential.exists(for: id, service: service))
        let saved = ConnectionCredential(password: "one", hostDeviceID: id)
        try saved.save(for: compact, service: service)
        XCTAssertEqual(try ConnectionCredential.savedAccounts(service: service), [id])
        XCTAssertTrue(try ConnectionCredential.exists(for: id, service: service))
        XCTAssertEqual(try ConnectionCredential.load(for: "  a4f9 2b1c 8e3d 7f01 ", service: service), saved)
        XCTAssertFalse(try ConnectionCredential.exists(for: id, service: service + ".other"))
        XCTAssertNil(try ConnectionCredential.load(for: "192.168.1.1", service: service))
        XCTAssertThrowsError(try ConnectionCredential(password: "two", hostDeviceID: "").save(for: id, service: service))
        XCTAssertEqual(try ConnectionCredential.load(for: id, service: service), saved)
        try ConnectionCredential.remove(for: id, service: service)
        XCTAssertFalse(try ConnectionCredential.exists(for: compact, service: service))
        XCTAssertTrue(try ConnectionCredential.savedAccounts(service: service).isEmpty)
    }

    @MainActor
    func testConnectionOnlySavesAfterSuccessAndReusesPinnedPassword() async throws {
        let service = "com.swiftdesk.tests.credential.\(UUID().uuidString)"
        let profile = AppDistributionProfile(product: .appStore, appDisplayName: "Test",
                                            identityRelativePath: "ScreenSwoop/device-identity.key",
                                            logRelativePath: "ScreenSwoop/screenswoop.log",
                                            keychainService: service, appGroupIdentifier: nil)
        let core = CoreClient(profile: profile)
        let client = RemoteSession(core: core)
        let identity = DeviceIdentity()
        let host = SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: identity, hostName: "Test Mac", port: 0, password: "current",
            frameSource: SyntheticFrameSource(width: 640, height: 360)
        ))
        let port = try await host.start()
        let peer = "127.0.0.1:\(port)"
        defer {
            client.closeSession()
            try? ConnectionCredential.remove(for: peer, service: service)
            Task { await host.stop() }
        }
        core.connect()

        func attempt(_ password: String, save: Bool, succeeds: Bool) async throws {
            client.startSession(peer: peer, password: password, rememberPassword: save,
                                useSavedPassword: true, forceRelay: false)
            let deadline = ContinuousClock.now + .seconds(5)
            while client.connectionState == "connecting", ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(client.sessionReady, succeeds, client.connectionState)
            XCTAssertEqual(client.passwordRequested, !succeeds, client.connectionState)
            client.closeSession()
        }

        try await attempt("current", save: false, succeeds: true)
        XCTAssertFalse(try ConnectionCredential.exists(for: peer, service: service))
        let old = ConnectionCredential(password: "old", hostDeviceID: identity.deviceID)
        try old.save(for: peer, service: service)
        try await attempt("", save: true, succeeds: false)
        try await attempt("wrong", save: true, succeeds: false)
        XCTAssertEqual(try ConnectionCredential.load(for: peer, service: service), old)
        try await attempt("current", save: false, succeeds: true)
        XCTAssertEqual(try ConnectionCredential.load(for: peer, service: service), old)
        try await attempt("current", save: true, succeeds: true)
        XCTAssertEqual(try ConnectionCredential.load(for: peer, service: service),
                       ConnectionCredential(password: "current", hostDeviceID: identity.deviceID))
        XCTAssertTrue(core.savedPasswordAccounts.contains(peer))
        let reopened = CoreClient(profile: profile)
        reopened.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !reopened.savedPasswordAccounts.contains(peer), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(reopened.savedPasswordAccounts.contains(peer))
        await reopened.shutdownCore()
        try await attempt("", save: false, succeeds: true)
        try ConnectionCredential(password: "current", hostDeviceID: DeviceIdentity().deviceID)
            .save(for: peer, service: service)
        try await attempt("", save: false, succeeds: false)
        try core.forgetPassword(for: peer)
        XCTAssertFalse(core.savedPasswordAccounts.contains(peer))
        XCTAssertNil(try ConnectionCredential.load(for: peer, service: service))
        await core.shutdownCore()
    }
}
