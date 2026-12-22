// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import SwiftDeskClient
import XCTest
@testable import ScreenSwoop

@MainActor
final class MobileCameraSelectionTests: XCTestCase {
    func testFlipSelectsOppositeFacingCamera() {
        let front = CameraDevice(id: "front", name: "Front", position: .front)
        let back = CameraDevice(id: "back", name: "Back", position: .back)
        let devices = [back, front]

        XCTAssertEqual(MobileSession.otherCameraID(current: nil, devices: devices), back.id)
        XCTAssertEqual(MobileSession.otherCameraID(current: front.id, devices: devices), back.id)
        XCTAssertEqual(MobileSession.otherCameraID(current: back.id, devices: devices), front.id)
    }

    func testFlipRequiresBothCameraPositions() {
        let front = CameraDevice(id: "front", name: "Front", position: .front)
        let external = CameraDevice(id: "external", name: "External", position: .unspecified)

        XCTAssertNil(MobileSession.otherCameraID(current: front.id, devices: [front, external]))
        XCTAssertNil(MobileSession.otherCameraID(current: nil, devices: []))
    }
}
