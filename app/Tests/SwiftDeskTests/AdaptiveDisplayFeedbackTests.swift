import XCTest
@testable import SwiftDesk

@MainActor
final class AdaptiveDisplayFeedbackTests: XCTestCase {
    func testFirstFrameTimeoutOnlyClosesTheWaitingSession() async throws {
        let core = CoreClient()
        core.isPreview = true
        let viewer = RemoteSession(core: core)
        let first = UUID()
        viewer.simulatePreviewSessionConnected(session: first)
        viewer.watchFirstFrame(for: first, retryAfter: .milliseconds(1), timeout: .milliseconds(10))
        let second = UUID()
        viewer.simulatePreviewSessionConnected(session: second)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(viewer.sessionID, second)

        viewer.watchFirstFrame(for: second, retryAfter: .milliseconds(1), timeout: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(viewer.sessionID)
        XCTAssertFalse(viewer.sessionReady)
        XCTAssertEqual(viewer.connectionState, "failed")
        XCTAssertEqual(viewer.lastError, "Timed out waiting for the remote screen. Please reconnect.")
    }

    func testResizeFailureSurvivesVideoProgressAndStaleRepliesCannotReplaceRetryResult() async throws {
        let core = CoreClient()
        core.isPreview = true
        let viewer = RemoteSession(core: core)
        core.usePreviewStatus()
        let session = UUID()
        viewer.simulatePreviewSessionConnected(session: session)

        viewer.sendViewport(session: session, width: 1400, height: 800)
        viewer.applyResizeOutcome(session: session, requestID: 1, error: "The virtual display could not resize")
        XCTAssertEqual(viewer.displayError, "The virtual display could not resize")

        viewer.sendViewport(session: session, width: 800, height: 1200)
        viewer.applyResizeOutcome(session: session, requestID: 2, error: nil)
        XCTAssertNil(viewer.displayError)

        // Late failure from request 1 must not overwrite successful request 2.
        viewer.applyResizeOutcome(session: session, requestID: 1, error: "Older resize failed")
        XCTAssertNil(viewer.displayError, "A late error must not replace the newer successful resize")

        viewer.closeSession()
        XCTAssertNil(viewer.displayError)
    }
}
