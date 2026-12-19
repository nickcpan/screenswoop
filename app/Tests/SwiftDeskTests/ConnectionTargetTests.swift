import Network
import SwiftDeskCore
import XCTest
@testable import SwiftDesk

final class ConnectionTargetTests: XCTestCase {
    private let id = "A4F9-2B1C-8E3D-7F01"

    func testIPAndHostnameIgnorePreviousRelayPreference() {
        for peer in ["192.168.1.20:30001", "[fd00::1]:30001", "test-mac.local", "studio"] {
            XCTAssertEqual(ConnectionTarget(peer, forceRelay: true, discoveredHosts: []), .direct)
        }
    }

    func testOnlyMatchingDiscoveryCanConnectByIDWithoutRelay() {
        let host = DiscoveredHost(id: id, name: "Test Mac", deviceID: id,
                                  endpoint: .hostPort(host: "192.168.1.20", port: 24800))
        XCTAssertEqual(ConnectionTarget(" a4f92b1c8e3d7f01 ", forceRelay: false, discoveredHosts: [host]), .nearby(host))
        XCTAssertEqual(ConnectionTarget(id, forceRelay: true, discoveredHosts: [host]), .deviceID)
        XCTAssertEqual(ConnectionTarget(id, forceRelay: false, discoveredHosts: []), .deviceID)
        XCTAssertEqual(ConnectionTarget("FFFF-FFFF-FFFF-FFFF", forceRelay: false, discoveredHosts: [host]), .deviceID)
    }

    func testOnlyParseableServerEnablesDeviceIDs() {
        XCTAssertNil(NetworkSettings().relayConfiguration)
        XCTAssertNil(NetworkSettings(relay: "not a hostname").relayConfiguration)
        XCTAssertNotNil(NetworkSettings(relay: "relay.example.com").relayConfiguration)
    }
}
