// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import XCTest
@testable import SwiftDeskHostFull

final class WindowRelocatorTests: XCTestCase {
    private let usable = CGRect(x: 72, y: 32, width: 952, height: 736)

    func testLeftOverflowWithCenterStillOnScreen() throws {
        let frame = CGRect(x: -200, y: 88, width: 600, height: 450)
        let result = try XCTUnwrap(WindowRelocator.fittedFrame(frame, usable: usable))
        XCTAssertEqual(result, CGRect(x: 72, y: 88, width: 600, height: 450))
        XCTAssertNil(WindowRelocator.fittedFrame(result, usable: usable))
    }

    func testSideDockAndMenuBarUseDisplayLocalInsets() {
        let display = CGRect(x: -1024, y: 120, width: 1024, height: 768)
        let screen = CGRect(x: -1024, y: 192, width: 1024, height: 768)
        let visible = CGRect(x: -952, y: 192, width: 952, height: 736)
        let area = WindowRelocator.usableBounds(display: display, screen: screen, visible: visible)
        XCTAssertEqual(area, CGRect(x: -952, y: 152, width: 952, height: 736))
        let behindDock = CGRect(x: -1024, y: 152, width: 600, height: 450)
        XCTAssertEqual(WindowRelocator.fittedFrame(behindDock, usable: area)?.minX, area.minX)
    }

    func testInitialFitUsesOriginalPositionsWhenOnlyRightEdgesRemainVisible() throws {
        let source = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let stacked = CGRect(x: -400, y: 80, width: 500, height: 400)
        let results = try [-1800, -1020].map { x in
            try XCTUnwrap(WindowRelocator.fittedFrame(
                stacked, usable: usable, source: source,
                original: CGRect(x: x, y: 100, width: 800, height: 700)
            ))
        }
        XCTAssertLessThan(results[0].minX, results[1].minX)
        for frame in results {
            XCTAssertTrue(usable.contains(frame))
            XCTAssertEqual(frame.size, stacked.size)
            XCTAssertNil(WindowRelocator.fittedFrame(frame, usable: usable, source: source))
        }
    }

    func testWideWindowsKeepRelativePlacementWhenWindowServerChangesSize() throws {
        let source = CGRect(x: 0, y: 0, width: 2000, height: 1200)
        let current = CGRect(x: -720, y: 40, width: 900, height: 600)
        let original = CGRect(x: 400, y: 100, width: 1200, height: 800)
        let result = try XCTUnwrap(WindowRelocator.fittedFrame(
            current, usable: usable, source: source, original: original
        ))
        XCTAssertEqual(result.midX, usable.midX)
        XCTAssertEqual(result.size, current.size)
    }

    func testResizeClampsEveryEdgeAndKeepsUnchangedAxis() {
        let frame = CGRect(x: 800, y: 500, width: 500, height: 400)
        XCTAssertEqual(WindowRelocator.fittedFrame(frame, usable: usable),
                       CGRect(x: 524, y: 368, width: 500, height: 400))
        let tooTall = CGRect(x: 180, y: -100, width: 500, height: 1200)
        XCTAssertEqual(WindowRelocator.fittedFrame(tooTall, usable: usable),
                       CGRect(x: 180, y: 32, width: 500, height: 736))
    }

    func testActualMinimumSizeCanExceedRequestedSize() {
        let origin = CGPoint(x: 500, y: 240)
        XCTAssertEqual(WindowRelocator.fittedOrigin(origin, size: CGSize(width: 800, height: 600), usable: usable),
                       CGPoint(x: 224, y: 168))
        XCTAssertEqual(WindowRelocator.fittedOrigin(origin, size: CGSize(width: 1200, height: 800), usable: usable),
                       usable.origin)
    }

    func testDisconnectRestoresWindowOnPortraitMonitorAfterMainMonitorWakes() {
        let portrait = CGRect(x: 0, y: 0, width: 1152, height: 2048)
        let frame = CGRect(x: 120, y: 420, width: 800, height: 700)
        let secondary = CGRect(x: 3008, y: -372, width: 1440, height: 2560)
        XCTAssertEqual(WindowRelocator.restoredFrame(frame, from: portrait, to: secondary),
                       CGRect(x: 3128, y: 48, width: 800, height: 700))
        XCTAssertEqual(WindowRelocator.restoredFrame(frame, from: portrait, to: portrait), frame)
    }

    func testWindowPlacementWaitsForMainDisplayHandoverAndHonorsCancellation() async {
        let main = CGRect(x: 0, y: 0, width: 1844, height: 1152)
        var polls = 0
        let ready = await WindowRelocator.waitForPromotion(sample: {
            polls += 1
            return polls == 5 ? main : nil
        }, pause: {})
        XCTAssertEqual(ready, main)
        XCTAssertEqual(polls, 5)

        let cancelled = await WindowRelocator.waitForPromotion(sample: { nil }, pause: { throw CancellationError() })
        XCTAssertNil(cancelled)
    }
}
#endif
