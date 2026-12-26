// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreGraphics
import XCTest
@testable import SwiftDeskHostFull

final class DisplayIsolationTests: XCTestCase {
    private struct Desktop {
        var isolation = PhysicalDisplayIsolation()
        var disableRequests: [[CGDirectDisplayID]] = []
        var extendRequests = 0
        let start = ContinuousClock.now

        mutating func sample(_ seconds: Int, main: CGDirectDisplayID, peers: [CGDirectDisplayID],
                             width: Int = 1844, periodic: Bool = true, canDisable: Bool = true,
                             canExtend: Bool = true) -> PhysicalDisplayIsolation.Outcome {
            isolation.update(
                main: main, virtual: 25, peers: peers, width: width, disablePhysical: true,
                periodic: periodic, now: start.advanced(by: .seconds(seconds)),
                describe: { id in
                    SavedPhysicalDisplay(displayID: id, origin: .zero, pixelWidth: 1920,
                                         pixelHeight: 1080, scaleFactor: 1, isPrimary: id == main)
                },
                disable: { disableRequests.append($0); return canDisable },
                extend: { _ in extendRequests += 1; return canExtend }
            )
        }
    }

    func testReclaimsDesktopFromLateWakingMainAndRefitsAfterReadback() {
        var desktop = Desktop()
        XCTAssertEqual(desktop.sample(0, main: 1, peers: [1], periodic: false), .submitted)
        XCTAssertEqual(desktop.sample(1, main: 25, peers: []), .confirmed)
        XCTAssertTrue(desktop.isolation.hasNewPeers([2], now: desktop.start.advanced(by: .seconds(4))))
        XCTAssertEqual(desktop.sample(4, main: 2, peers: [2]), .submitted)
        XCTAssertFalse(desktop.isolation.hasNewPeers([2], now: desktop.start.advanced(by: .seconds(4))))
        XCTAssertEqual(desktop.sample(5, main: 2, peers: [2]), .waiting)
        XCTAssertEqual(desktop.sample(5, main: 25, peers: [], periodic: false), .unchanged)
        XCTAssertEqual(desktop.sample(5, main: 25, peers: []), .confirmed)
        XCTAssertEqual(desktop.sample(8, main: 25, peers: []), .unchanged)
        XCTAssertEqual(desktop.disableRequests, [[1], [2]])
        XCTAssertEqual(desktop.isolation.original?.map(\.displayID), [1])
        XCTAssertEqual(desktop.isolation.disabled.map(\.displayID), [1, 2])
        XCTAssertEqual(desktop.isolation.mainID, 2)
        XCTAssertTrue(desktop.isolation.topologyChanged)
    }

    func testAlreadyKnownPhysicalDisplayWakingAgainIsRestoredOnlyOnce() {
        var desktop = Desktop()
        XCTAssertEqual(desktop.sample(0, main: 1, peers: [1, 2]), .submitted)
        XCTAssertEqual(desktop.sample(1, main: 25, peers: []), .confirmed)
        XCTAssertEqual(desktop.sample(4, main: 25, peers: [2]), .submitted)
        XCTAssertEqual(desktop.sample(5, main: 25, peers: []), .confirmed)
        XCTAssertEqual(desktop.disableRequests, [[1, 2], [2]])
        XCTAssertEqual(desktop.isolation.disabled.map(\.displayID), [1, 2])
        XCTAssertFalse(desktop.isolation.topologyChanged)
        XCTAssertEqual(desktop.isolation.mainID, 1)
    }

    func testExtendedLayoutIsStableUntilWidthOrAttachedDisplaysChange() {
        var desktop = Desktop()
        XCTAssertEqual(desktop.sample(0, main: 1, peers: [1], canDisable: false), .submitted)
        XCTAssertEqual(desktop.sample(1, main: 25, peers: [1]), .confirmed)
        XCTAssertEqual(desktop.sample(4, main: 25, peers: [1]), .unchanged)
        XCTAssertEqual(desktop.sample(5, main: 25, peers: [1], width: 1400, periodic: false), .submitted)
        XCTAssertEqual(desktop.sample(6, main: 25, peers: [1], width: 1400), .confirmed)
        XCTAssertEqual(desktop.sample(8, main: 2, peers: [1, 2], width: 1400), .submitted)
        XCTAssertEqual(desktop.sample(9, main: 25, peers: [1, 2], width: 1400), .confirmed)
        XCTAssertEqual(desktop.disableRequests, [[1]])
        XCTAssertEqual(desktop.extendRequests, 3)
        XCTAssertTrue(desktop.isolation.disabled.isEmpty)
    }

    func testResizeDuringRejectedWakeRepairKeepsAnEstablishedFit() {
        var desktop = Desktop()
        XCTAssertEqual(desktop.sample(0, main: 1, peers: [1]), .submitted)
        XCTAssertEqual(desktop.sample(1, main: 25, peers: []), .confirmed)
        XCTAssertEqual(desktop.sample(4, main: 2, peers: [2], canDisable: false, canExtend: false), .waiting)
        XCTAssertEqual(desktop.sample(5, main: 2, peers: [2], width: 1400, periodic: false), .waiting)
        XCTAssertEqual(desktop.sample(7, main: 2, peers: [2], width: 1400), .submitted)
        XCTAssertEqual(desktop.sample(8, main: 25, peers: [], width: 1400), .confirmed)
    }

    func testRejectedConfigurationIsRetriedWithoutAcknowledgingSuccess() {
        var desktop = Desktop()
        XCTAssertEqual(desktop.sample(0, main: 1, peers: [1], canDisable: false, canExtend: false), .failed)
        XCTAssertEqual(desktop.sample(1, main: 1, peers: [1], periodic: false), .failed)
        XCTAssertTrue(desktop.isolation.disabled.isEmpty)
        XCTAssertEqual(desktop.sample(4, main: 1, peers: [1]), .submitted)
        XCTAssertEqual(desktop.sample(5, main: 25, peers: []), .confirmed)
    }
}
#endif
