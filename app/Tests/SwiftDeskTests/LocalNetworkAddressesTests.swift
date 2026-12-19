import Darwin
import SwiftDeskCore
import XCTest
@testable import SwiftDesk

final class LocalNetworkAddressesTests: XCTestCase {
    func testListsPrimaryInterfaceFirstAndDeduplicatesAcrossInterfaces() {
        let candidates = [
            address("utun4", "100.64.0.12", extraFlags: IFF_POINTOPOINT),
            address("en0", "10.0.0.8"),
            address("en1", "fd12::24"),
            address("en1", "192.168.1.24"),
            address("en0", "fd12::24"),
            address("en1", "192.168.1.24")
        ]

        XCTAssertEqual(
            LocalNetworkAddresses.sortedAddresses(candidates, primaryInterfaces: ["en1", "en0"]).map(\.address),
            ["192.168.1.24", "fd12::24", "10.0.0.8", "100.64.0.12"]
        )
        XCTAssertEqual(
            LocalNetworkAddresses.sortedAddresses(candidates, primaryInterfaces: ["utun4", "en1"]).map(\.address),
            ["100.64.0.12", "192.168.1.24", "fd12::24", "10.0.0.8"]
        )
    }

    func testExcludesUnusableAddressesAndInterfaces() {
        let candidates = [
            address("lo0", "127.0.0.1", extraFlags: IFF_LOOPBACK),
            address("en0", "::1"),
            address("en0", "::"),
            address("en0", "0.0.0.0"),
            address("en0", "127.0.0.2"),
            address("en0", "fe80::1"),
            address("en0", "fe80::1%en0"),
            address("en0", "224.0.0.251"),
            address("en0", "ff02::1"),
            address("en0", "::ffff:10.0.0.4"),
            address("en5", "192.168.2.2", flags: IFF_UP),
            address("en6", "192.168.3.2", flags: 0),
            address("en0", "2001:db8::2"),
            address("utun5", "fd12::5", extraFlags: IFF_POINTOPOINT)
        ]

        XCTAssertEqual(
            LocalNetworkAddresses.sortedAddresses(candidates, primaryInterfaces: []).map(\.address),
            ["2001:db8::2", "fd12::5"]
        )
    }

    func testVirtualAndDirectCableInterfacesRemainSelectable() {
        let candidates = [
            address("bridge100", "192.168.64.1"),
            address("utun2", "100.64.0.12", extraFlags: IFF_POINTOPOINT),
            address("ap1", "10.0.2.1"),
            address("en2", "169.254.1.2"),
            address("awdl0", "fd12::1"),
            address("llw0", "fd12::2")
        ]
        let options = LocalNetworkAddresses.sortedAddresses(candidates, primaryInterfaces: ["en2", "utun2"])
        XCTAssertEqual(Set(options.map(\.address)), Set(candidates.map(\.address)))
        XCTAssertEqual(options.first?.name, "utun2")
        XCTAssertEqual(options.last?.name, "en2")
    }

    func testActiveNetworkServiceNamesAndFallback() {
        let names = LocalNetworkAddresses.serviceNames([
            "State:/Network/Service/wifi/IPv4": ["InterfaceName": "en0"],
            "Setup:/Network/Service/wifi": ["UserDefinedName": "Wi-Fi"],
            "State:/Network/Service/tunnel/IPv6": ["InterfaceName": "utun5"],
            "Setup:/Network/Service/tunnel": ["UserDefinedName": "Work VPN"],
            "State:/Network/Service/unknown/IPv4": ["InterfaceName": "bridge100"]
        ])
        XCTAssertEqual(names, ["en0": "Wi-Fi", "utun5": "Work VPN"])
        var vpn = address("utun5", "fd12::1")
        XCTAssertEqual(vpn.displayName, "utun5")
        vpn.serviceName = names[vpn.name]
        XCTAssertEqual(vpn.displayName, "Work VPN (utun5)")
    }

    @MainActor
    func testSelectionSurvivesRefreshAndFallsBackIfAddressDisappears() {
        let network = LocalNetworkAddresses()
        let wifi = address("en0", "192.168.1.24")
        let vpn = address("utun2", "100.64.0.12")
        let ethernet = address("en4", "10.0.0.8")
        network.update([wifi, vpn])
        XCTAssertEqual(network.current, wifi)
        network.selectedIP = vpn.address
        network.update([ethernet, wifi, vpn])
        XCTAssertEqual(network.current, vpn)
        network.update([ethernet, wifi])
        XCTAssertEqual(network.current, ethernet)
        network.update([wifi, vpn])
        XCTAssertEqual(network.current, wifi)
        network.update([])
        XCTAssertNil(network.current)
    }

    func testFormatsEndpointWithDefaultOrCustomPort() {
        XCTAssertEqual(LocalNetworkAddresses.endpoint("192.168.1.24", port: SwiftDeskProtocol.defaultPort), "192.168.1.24")
        XCTAssertEqual(LocalNetworkAddresses.endpoint("fd12::24", port: SwiftDeskProtocol.defaultPort), "fd12::24")
        XCTAssertEqual(LocalNetworkAddresses.endpoint("192.168.1.24", port: 25000), "192.168.1.24:25000")
        XCTAssertEqual(LocalNetworkAddresses.endpoint("fd12::24", port: 25000), "[fd12::24]:25000")
    }

    private func address(
        _ name: String, _ address: String, flags: Int32 = IFF_UP | IFF_RUNNING, extraFlags: Int32 = 0
    ) -> LocalNetworkAddresses.InterfaceAddress {
        .init(name: name, address: address, flags: UInt32(flags | extraFlags))
    }
}
