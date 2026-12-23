// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import XCTest
@testable import SwiftDeskHostFull

final class VirtualDisplayModeTests: XCTestCase {
    private struct Mode {
        let id: Int
        let geometry: VirtualDisplayGeometry
    }

    private let retina = Mode(id: 4, geometry: VirtualDisplayGeometry(
        displayID: 42, logicalWidth: 836, logicalHeight: 1280,
        pixelWidth: 1672, pixelHeight: 2560, scaleFactor: 2
    ))
    private let standard = Mode(id: 11, geometry: VirtualDisplayGeometry(
        displayID: 42, logicalWidth: 1672, logicalHeight: 2560,
        pixelWidth: 1672, pixelHeight: 2560, scaleFactor: 1
    ))

    func testRestoresRetinaModeAfterWindowServerSwitchesToSamePixelSizeAt1x() async throws {
        try await assertCorrection(from: standard, to: retina)
    }

    func testRestores1xModeRatherThanAcceptingRetinaWithTheSamePixelSize() async throws {
        try await assertCorrection(from: retina, to: standard)
    }

    func testRejectsModeWithMatchingPointsAndDifferentPixels() async {
        let wrongPixels = Mode(id: 12, geometry: VirtualDisplayGeometry(
            displayID: 42, logicalWidth: 836, logicalHeight: 1280,
            pixelWidth: 836, pixelHeight: 1280, scaleFactor: 1
        ))
        var attempts = 0
        do {
            _ = try await VirtualDisplayManager.waitForMode(attempts: 3, pause: {}) {
                attempts += 1
                return try VirtualDisplayManager.readOrCorrectMode(
                    retina.geometry,
                    current: { wrongPixels },
                    available: { [wrongPixels, standard] },
                    geometry: \.geometry,
                    select: { _ in
                        XCTFail("Should only select an exact mode")
                        return false
                    }
                )
            }
            XCTFail("Expected mode verification to fail")
        } catch VirtualDisplayError.modeUnavailable {
            XCTAssertEqual(attempts, 3)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSetterSuccessRequiresReadingBackTheActiveMode() async {
        var selected = [Int]()
        do {
            _ = try await VirtualDisplayManager.waitForMode(attempts: 3, pause: {}) {
                try VirtualDisplayManager.readOrCorrectMode(
                    retina.geometry,
                    current: { standard },
                    available: { [standard, retina] },
                    geometry: \.geometry,
                    select: {
                        selected.append($0.id)
                        return true
                    }
                )
            }
            XCTFail("Expected verification to fail when the active mode never changes")
        } catch VirtualDisplayError.modeUnavailable {
            XCTAssertEqual(selected, [4, 4, 4])
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testCancellationStopsVerificationBeforeAnotherAttempt() async {
        var attempts = 0
        do {
            _ = try await VirtualDisplayManager.waitForMode(pause: { throw CancellationError() }) {
                attempts += 1
                return retina.geometry
            }
            XCTFail("Expected cancellation to stop verification")
        } catch is CancellationError {
            XCTAssertEqual(attempts, 1)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testSmallTextSupportsPortraitAndLandscapeRetina() {
        assertSize(1254, 1920, scale: 2, equals: (1254, 1920, 2))
        assertSize(1920, 1254, scale: 2, equals: (1920, 1254, 2))
        assertSize(1668, 2560, scale: 2, equals: (1668, 2560, 2))
        assertSize(2560, 1668, scale: 2, equals: (2560, 1668, 2))
    }

    func testNativeKeepsLogicalSizeWhenRetinaBackingWouldExceedDescriptor() {
        assertSize(2508, 3840, scale: 2, equals: (2508, 3840, 1))
        assertSize(3840, 2508, scale: 2, equals: (3840, 2508, 1))
        assertSize(2508, 3840, scale: 1, equals: (2508, 3840, 1))
        assertSize(3840, 2508, scale: 1, equals: (3840, 2508, 1))
    }

    func testOversizedModesAreReducedProportionallyInBothOrientations() {
        assertSize(3000, 6000, scale: 2, equals: (1920, 3840, 1))
        assertSize(6000, 3000, scale: 2, equals: (3840, 1920, 1))
    }

    private func assertCorrection(from original: Mode, to wanted: Mode) async throws {
        var active = wanted
        var reads = 0
        var selected = [Int]()
        let actual = try await VirtualDisplayManager.waitForMode(pause: {}) {
            try VirtualDisplayManager.readOrCorrectMode(
                wanted.geometry,
                current: {
                    reads += 1
                    if reads == 2 { active = original }
                    return active
                },
                available: { [original, wanted] },
                geometry: \.geometry,
                select: {
                    selected.append($0.id)
                    active = $0
                    return true
                }
            )
        }
        XCTAssertEqual(actual, wanted.geometry)
        XCTAssertEqual(selected, [wanted.id])
        XCTAssertEqual(reads, 4)
    }

    private func assertSize(
        _ width: Int, _ height: Int, scale: Double,
        equals expected: (Int, Int, Int), file: StaticString = #filePath, line: UInt = #line
    ) {
        let size = VirtualDisplayManager.requestedModeSize(widthPoints: width, heightPoints: height, scaleFactor: scale)
        XCTAssertEqual(size.width, expected.0, file: file, line: line)
        XCTAssertEqual(size.height, expected.1, file: file, line: line)
        XCTAssertEqual(size.scale, expected.2, file: file, line: line)
    }
}
#endif
