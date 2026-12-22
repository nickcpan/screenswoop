// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import SwiftDeskClient
import XCTest

@MainActor
final class MobileMicrophoneSelectionTests: XCTestCase {
    func testDeviceEnumerationAndSelectionDoNotActivateIdleCapture() async {
        let audioSession = AVAudioSession.sharedInstance()
        let initialCategory = audioSession.category
        let initialPreferredInput = audioSession.preferredInput?.uid
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Test"))

        XCTAssertTrue(SwiftDeskClient.availableMicrophones().isEmpty)

        do {
            try await client.selectMicrophone(id: "unavailable")
            XCTFail("Selection succeeded without a sharing grant")
        } catch is CancellationError {
            // No active microphone sharing grant.
        } catch {
            XCTFail("Unexpected selection error: \(error)")
        }

        XCTAssertFalse(client.isMicrophoneCapturing)
        XCTAssertEqual(audioSession.category, initialCategory)
        XCTAssertEqual(audioSession.preferredInput?.uid, initialPreferredInput)
    }
}
