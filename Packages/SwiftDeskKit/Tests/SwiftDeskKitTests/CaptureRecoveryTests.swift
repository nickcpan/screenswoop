// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore
@testable import SwiftDeskHostFull

final class CaptureRecoveryTests: XCTestCase {
    func testRecoveryAndManualChangesAcrossViewersUseOneGate() async {
        let gate = DisplayChangeGate()
        XCTAssertTrue(gate.tryAcquire())
        XCTAssertFalse(gate.tryAcquire())
        let queued = Task {
            await gate.acquire()
            defer { gate.release() }
            XCTAssertFalse(gate.tryAcquire())
        }
        gate.release()
        await queued.value
        XCTAssertTrue(gate.tryAcquire())
        gate.release()
    }

    func testDisplayRemovalStopSignalDoesNotTreatIdleOrBlankFramesAsFailures() {
        XCTAssertTrue(PublicScreenCaptureSource.isStopStatus(7))
        XCTAssertTrue(PublicScreenCaptureSource.isStopStatus(SCFrameStatus.stopped.rawValue))
        for status in [SCFrameStatus.complete, .idle, .blank, .suspended, .started] {
            XCTAssertFalse(PublicScreenCaptureSource.isStopStatus(status.rawValue))
        }
        XCTAssertFalse(PublicScreenCaptureSource.isStopStatus(99))
    }

    func testInitialFitRebindsRequestedLandscapeModeWhenWakeStopsThePhysicalStream() async throws {
        let mode = VirtualDisplayGeometry(displayID: 23, logicalWidth: 1844, logicalHeight: 1152,
                                          pixelWidth: 3688, pixelHeight: 2304, scaleFactor: 2)
        var usingPhysicalStream = true
        var bindCount = 0
        try await ScreenCaptureEngine.bindVirtualDisplay(mode, startStream: { id, waitForDisplay, expected in
            bindCount += 1
            XCTAssertEqual(id, mode.displayID)
            XCTAssertTrue(waitForDisplay)
            XCTAssertEqual(expected, mode)
            if usingPhysicalStream { throw SCStreamError(.noCaptureSource) }
        }, stopStream: {
            XCTAssertTrue(usingPhysicalStream)
            usingPhysicalStream = false
        })
        XCTAssertEqual(bindCount, 2)
    }

    func testLockFollowsMainButUnlockedSelectionSurvives() {
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 7, desiredDisplay: 1, online: false,
                                                      interrupted: false, modeChanged: false))
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 1, desiredDisplay: 2, online: true,
                                                      interrupted: false, modeChanged: false))
        XCTAssertFalse(ScreenCaptureEngine.needsRebind(active: 2, desiredDisplay: 2, online: true,
                                                       interrupted: false, modeChanged: false))
        XCTAssertFalse(ScreenCaptureEngine.needsRebind(active: 1, desiredDisplay: nil, online: true,
                                                       interrupted: false, modeChanged: false))
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 1, desiredDisplay: nil, online: true,
                                                      interrupted: true, modeChanged: false))
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 2, desiredDisplay: 2, online: true,
                                                      interrupted: false, modeChanged: true))
        XCTAssertEqual(ScreenCaptureEngine.captureTarget(locked: false, active: 1, online: true, main: 2), 1)
        XCTAssertEqual(ScreenCaptureEngine.captureTarget(locked: false, active: 1, online: false, main: 2), 2)
        XCTAssertEqual(ScreenCaptureEngine.captureTarget(locked: true, active: 1, online: true, main: 2), 2)
    }

    func testActivePhysicalStreamNeedsRecoveryWhileAFittedVirtualDisplayIsExpected() {
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 2, desiredDisplay: 25, online: true,
                                                     interrupted: false, modeChanged: false))
        XCTAssertTrue(ScreenCaptureEngine.needsRebind(active: 25, desiredDisplay: 25, online: false,
                                                     interrupted: false, modeChanged: false))
        XCTAssertFalse(ScreenCaptureEngine.needsRebind(active: 25, desiredDisplay: 25, online: true,
                                                      interrupted: false, modeChanged: false))
    }

    func testRecoveryResamplesMainDisplayAndStopsAtRetryLimit() async throws {
        var attempts = [UInt32]()
        var main: UInt32 = 7
        try await ScreenCaptureEngine.retryCapture(pause: { main = 2 }) {
            attempts.append(main)
            if main == 7 { throw ScreenCaptureError.noDisplayAvailable }
        }
        XCTAssertEqual(attempts, [7, 2])
        var retries = 0
        do {
            try await ScreenCaptureEngine.retryCapture(attempts: 3, pause: {}) {
                retries += 1
                throw ScreenCaptureError.noDisplayAvailable
            }
            XCTFail("A missing display cannot be reported as healthy")
        } catch ScreenCaptureError.noDisplayAvailable {
            XCTAssertEqual(retries, 3)
        }
    }

    func testRecoveryNeverOverridesUserStopOrPermissionDenial() async {
        let errors: [Error] = [SCStreamError(.userStopped), SCStreamError(.userDeclined),
                               SCStreamError(.missingEntitlements), ScreenCaptureError.permissionDenied,
                               CancellationError()]
        for error in errors {
            var calls = 0
            do {
                try await ScreenCaptureEngine.retryCapture(pause: {}) {
                    calls += 1
                    throw error
                }
                XCTFail("A stopped stream should terminate the session")
            } catch {
                XCTAssertEqual(calls, 1)
            }
        }
        XCTAssertTrue(PublicScreenCaptureSource.canRetry(SCStreamError(.noCaptureSource)))
    }

    func testDelayedUserStopTakesPrecedenceOverFrameStatus() throws {
        var reason = PublicScreenCaptureSource.StopReason()
        let now = ContinuousClock.now
        reason.stoppedFrame(at: now)
        reason.stoppedFrame(at: now.advanced(by: .milliseconds(350)))
        XCTAssertEqual(reason.deadline, now.advanced(by: .milliseconds(500)))
        reason.didStop(SCStreamError(.userStopped))
        reason.didStop(SCStreamError(.noCaptureSource))
        XCTAssertNil(reason.deadline)
        XCTAssertThrowsError(try reason.prepareForRestart()) { error in
            XCTAssertEqual((error as? SCStreamError)?.code, .userStopped)
        }
        var removal = PublicScreenCaptureSource.StopReason()
        removal.stoppedFrame()
        removal.didStop(SCStreamError(.noCaptureSource))
        try removal.prepareForRestart()
        XCTAssertNil(removal.error)
        XCTAssertNil(removal.deadline)
    }

    func testLockedSessionPublishesNewDisplayAndStaticFrameWithoutReconnecting() async throws {
        let runtime = WakingMac()
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Wake",
                                                      port: 0, runtime: runtime))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let portrait = expectation(description: "Temporary screen removed")
        let landscape = expectation(description: "Login window moved back to main")
        let frame = expectation(description: "Static main screen replayed with current scale")
        frame.assertForOverFulfill = false
        client.setCallbacks(onVideoFrame: { decoded in
            if decoded.width == 640 && decoded.height == 360 {
                XCTAssertEqual(decoded.scaleFactorPercent, 200)
                frame.fulfill()
            }
        }, onDisplayList: { list in
            XCTAssertEqual(list.first?.showsLockScreen, true)
            switch list.first?.id {
            case 1: portrait.fulfill()
            case 2: landscape.fulfill()
            default: XCTFail("Unexpected login display")
            }
        })
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(info.displays.first?.id, 7)
        XCTAssertEqual(info.displays.first?.showsLockScreen, true)
        runtime.moveLoginWindow(to: 1)
        await fulfillment(of: [portrait], timeout: 5)
        runtime.moveLoginWindow(to: 2)
        await fulfillment(of: [landscape, frame], timeout: 5)
        _ = try await client.ping()
        await client.disconnect()
    }
}

/// Only replays a static frame on request. No local display, permissions, or user session are touched.
private final class WakingMac: HostRuntime, HostFrameSource, @unchecked Sendable {
    let edition = HostEdition.full
    var frameSource: any HostFrameSource { self }
    private let lock = NSLock()
    private var active: UInt32 = 7
    private var main: UInt32 = 7
    private var lostDisplayDuringEnumeration = false
    private var video: (@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?

    func isScreenLocked() -> Bool { true }
    func currentCapabilities() -> HostCapabilities { .fullDefault }
    func permissionState() -> HostPermissionState {
        .init(screenRecording: true, accessibility: true, postEvents: true, supportsInputPermissions: true)
    }
    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState { permissionState() }
    func moveLoginWindow(to id: UInt32) { lock.withLock { main = id } }
    func reconcileCapture(locked: Bool, reportedDisplays: [DisplayDescriptor]) async throws -> Bool {
        lock.withLock {
            guard locked, active != main else { return false }
            XCTAssertEqual(reportedDisplays.first?.id, active)
            active = main
            return true
        }
    }
    func availableDisplays() async -> [DisplayDescriptor] {
        let id = lock.withLock { () -> UInt32? in
            // The first switch races another reconfiguration. The client must stay locked.
            if active == 1, !lostDisplayDuringEnumeration {
                lostDisplayDuringEnumeration = true
                return nil
            }
            return active
        }
        guard let id else { return [] }
        return [.init(id: id, name: "Login", width: id == 1 ? 360 : 640, height: id == 1 ? 640 : 360,
                      scaleFactor: id == 2 ? 2 : 1, isVirtual: false, isPrimary: true, isActive: true,
                      showsLockScreen: true)]
    }
    func start(displayID: UInt32?, targetFPS: Int, audioEnabled: Bool,
               onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
               onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void) async throws {
        lock.withLock { video = onVideoFrame }
    }
    func reemitLastFrame() {
        let (id, emit) = lock.withLock { (active, video) }
        guard id != 7, let buffer = SyntheticFrameSource.makeTestPatternBuffer(
            width: id == 1 ? 360 : 640, height: id == 1 ? 640 : 360, frameIndex: UInt64(id)
        ) else { return }
        emit?(buffer, CMTime(value: Int64(id), timescale: 1), id == 2 ? 200 : 100)
    }
    func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        await SyntheticFrameSource().resizeViewport(request)
    }
    func updateTargetFPS(_ fps: Int) async {}
    func stop() async { lock.withLock { video = nil } }
}
#endif
