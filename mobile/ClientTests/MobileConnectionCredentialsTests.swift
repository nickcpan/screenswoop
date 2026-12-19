import XCTest
import SwiftDeskClient
@testable import ScreenSwoop

final class MobileConnectionCredentialsTests: XCTestCase {
    func testCredentialIsScopedToAddressAndKeepsVerifiedIdentity() async throws {
        let credentials = MobileConnectionCredentials(service: "xyz.pan1c.remote.tests.\(UUID().uuidString)")
        let address = "Studio.local:30001"
        let first = ConnectionCredential(password: "initial", hostDeviceID: "A4F92B1C8E3D7F01")
        let updated = ConnectionCredential(password: "updated", hostDeviceID: first.hostDeviceID)

        try await credentials.save(first, for: address)
        let isSaved = try await credentials.exists(for: " studio.local:30001 ")
        let loaded = try await credentials.load(for: address)
        let otherPort = try await credentials.load(for: "studio.local:30002")
        XCTAssertTrue(isSaved)
        XCTAssertEqual(loaded, first)
        XCTAssertNil(otherPort)

        try await credentials.save(updated, for: address)
        let replacement = try await credentials.load(for: address)
        XCTAssertEqual(replacement, updated)

        try await credentials.remove(for: address)
        let existsAfterRemoval = try await credentials.exists(for: address)
        XCTAssertFalse(existsAfterRemoval)
    }

    @MainActor
    func testTurningOffDeviceMemoryOnlyBlocksNewAddresses() throws {
        let domain = "xyz.pan1c.remote.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = MobilePreferences(defaults: defaults)
        preferences.recordConnection(address: "studio.local", hostname: "Studio", forceRelay: false)
        preferences.rememberHosts = false
        preferences.recordConnection(address: "STUDIO.local", hostname: "Renamed Studio", forceRelay: false)
        preferences.recordConnection(address: "macbook.local", hostname: "MacBook", forceRelay: false)

        let reopened = MobilePreferences(defaults: defaults)
        XCTAssertEqual(reopened.host(for: "studio.local")?.hostname, "Renamed Studio")
        XCTAssertNil(reopened.host(for: "macbook.local"))
    }
}
