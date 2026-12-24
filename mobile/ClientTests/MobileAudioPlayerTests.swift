// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
@testable import ScreenSwoop

final class MobileAudioPlayerTests: XCTestCase {
    func testForegroundCanRecoverWithoutAnInterruptionEndNotification() {
        let now = ContinuousClock.now
        var recovery = MobilePlaybackRecovery()
        recovery.interrupt()
        recovery.routeChanged(at: now)
        XCTAssertFalse(recovery.beginAttempt(at: now + .seconds(2)))

        recovery.resume(at: now + .seconds(3))
        XCTAssertFalse(recovery.beginAttempt(at: now + .milliseconds(3100)))
        XCTAssertTrue(recovery.beginAttempt(at: now + .milliseconds(3150)))
        XCTAssertFalse(recovery.beginAttempt(at: now + .seconds(4)))
        XCTAssertTrue(recovery.beginAttempt(at: now + .seconds(5)))
    }

    func testPendingAudioLimitRecoversWhenQueueDrains() {
        let queue = DispatchQueue(label: "audio.pending.test")
        let pending = MobileAudioPendingWork(limit: 2)
        let expiresAt = ContinuousClock.now + .seconds(60)

        queue.suspend()
        XCTAssertTrue(pending.enqueue(on: queue, expiresAt: expiresAt) {})
        XCTAssertTrue(pending.enqueue(on: queue, expiresAt: expiresAt) {})
        XCTAssertFalse(pending.enqueue(on: queue, expiresAt: expiresAt) {})
        queue.resume()
        queue.sync {}

        let played = expectation(description: "Fresh audio reached playback")
        XCTAssertTrue(pending.enqueue(on: queue, expiresAt: expiresAt) { played.fulfill() })
        wait(for: [played], timeout: 1)
    }

    func testExpiredQueuedAudioIsSkippedAndReleasesCapacity() {
        let queue = DispatchQueue(label: "audio.expiry.test")
        let pending = MobileAudioPendingWork(limit: 1)
        let expired = ContinuousClock.now - .seconds(1)

        XCTAssertTrue(pending.enqueue(on: queue, expiresAt: expired) {
            XCTFail("Expired audio reached playback")
        })
        queue.sync {}

        let played = expectation(description: "Fresh audio reached playback")
        XCTAssertTrue(pending.enqueue(on: queue, expiresAt: .now + .seconds(60)) { played.fulfill() })
        wait(for: [played], timeout: 1)
    }
}
