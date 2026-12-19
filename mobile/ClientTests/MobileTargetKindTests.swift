import XCTest
@testable import ScreenSwoop

final class MobileTargetKindTests: XCTestCase {
    func testDirectAddressesAndDeviceIDs() {
        XCTAssertEqual(MobileTargetKind.classify("studio"), .hostname)
        XCTAssertEqual(MobileTargetKind.classify("192.168.1.20:30001"), .directIP)
        XCTAssertEqual(MobileTargetKind.classify("[fd00::1]:30001"), .directIP)
        XCTAssertEqual(MobileTargetKind.directHostAndPort("[fd00::1]:30001").port.rawValue, 30001)
        XCTAssertEqual(MobileTargetKind.classify("A4F9-2B1C-8E3D-7F01"), .peerID)
        XCTAssertEqual(MobileTargetKind.normalize(" a4f92b1c8e3d7f01 "), "A4F9-2B1C-8E3D-7F01")
    }

    func testRelayRequiresAnEnabledValidServer() {
        var server = MobileServerConfig()
        server.relayServer = "relay.example.com"
        XCTAssertNil(server.relayConfiguration)
        server.useCustomServer = true
        XCTAssertNotNil(server.relayConfiguration)
        server.relayServer = "invalid server"
        XCTAssertNil(server.relayConfiguration)
    }
}
