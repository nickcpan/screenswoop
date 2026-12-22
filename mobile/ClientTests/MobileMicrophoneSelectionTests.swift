// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import XCTest
@testable import SwiftDeskClient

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

    func testExplicitStopReturnsWhileCaptureControlQueueIsBlocked() async throws {
        try await verifyCancellationWhileControlQueueIsBlocked { capture, _ in capture.stop() }
    }

    func testTaskCancellationReturnsWhileCaptureControlQueueIsBlocked() async throws {
        try await verifyCancellationWhileControlQueueIsBlocked { _, start in start.cancel() }
    }

    func testRouteRecoveryDiscardsPartialMicrophonePacket() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        func buffer(frames: AVAudioFrameCount, value: Float) throws -> AVAudioPCMBuffer {
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            pcm.frameLength = frames
            pcm.floatChannelData![0].update(repeating: value, count: Int(frames))
            return pcm
        }

        let first = expectation(description: "Previous route left half a packet in the converter")
        let reset = expectation(description: "Previous route drained")
        let fresh = expectation(description: "Only the settled route was delivered")
        let pipeline = try MicrophonePipeline(nativeFormat: format, onPCM: { samples in
            if samples.allSatisfy({ $0 == -0.5 }) {
                first.fulfill()
            } else {
                XCTAssertTrue(samples.allSatisfy { $0 == 0.25 })
                fresh.fulfill()
            }
        }, onFailure: { XCTFail("Unexpected conversion failure: \($0)") })
        defer { pipeline.stop() }
        pipeline.enable()
        pipeline.receive(try buffer(frames: 768, value: -0.5))
        await fulfillment(of: [first], timeout: 2)
        pipeline.discardBufferedAudio { reset.fulfill() }
        await fulfillment(of: [reset], timeout: 2)
        pipeline.receive(try buffer(frames: 512, value: 0.25))
        await fulfillment(of: [fresh], timeout: 2)
    }

    func testSystemRouteRecoversButPinnedInputDoesNotFollowTheDefault() {
        let airPods = MobileMicrophoneRoute(inputs: ["headset"], outputs: ["headset"])
        let speaker = MobileMicrophoneRoute(inputs: ["built-in"], outputs: ["speaker"])
        let outputOnlyChange = MobileMicrophoneRoute(inputs: ["headset"], outputs: ["speaker"])

        XCTAssertEqual(airPods.action(for: airPods, engineUsable: true, pinned: false), .keep)
        XCTAssertEqual(airPods.action(for: airPods, engineUsable: false, pinned: false), .reopen)
        XCTAssertEqual(airPods.action(for: speaker, engineUsable: true, pinned: false), .reopen)
        XCTAssertEqual(airPods.action(for: speaker, engineUsable: true, pinned: true), .stop)
        XCTAssertEqual(airPods.action(for: outputOnlyChange, engineUsable: true, pinned: true), .keep)
        XCTAssertEqual(airPods.action(for: airPods, engineUsable: false, pinned: true), .stop)
    }

    private func verifyCancellationWhileControlQueueIsBlocked(
        cancel: @escaping @Sendable (MicrophoneCapture, Task<Void, Error>) -> Void
    ) async throws {
        let queue = DispatchQueue(label: "test.microphone.control")
        let unblock = DispatchSemaphore(value: 0)
        queue.async { unblock.wait() }

        let permissionRequested = expectation(description: "Capture reserved before waiting for permission")
        let (permissions, response) = AsyncStream<Bool>.makeStream()
        let capture = MicrophoneCapture(controlQueue: queue) {
            permissionRequested.fulfill()
            var iterator = permissions.makeAsyncIterator()
            return await iterator.next() == true
        }
        let start = Task {
            try await capture.start(onPCM: { _ in XCTFail("Canceled capture delivered PCM") },
                                    onFailure: { _ in XCTFail("Canceled capture reported a failure") })
        }
        await fulfillment(of: [permissionRequested], timeout: 2)
        let cancelReturned = expectation(description: "Cancellation returned before the control queue was released")
        DispatchQueue.global().async {
            cancel(capture, start)
            cancelReturned.fulfill()
        }
        await fulfillment(of: [cancelReturned], timeout: 2)
        // Release only after the expectation. A synchronous teardown fails
        // that expectation but the test can still safely finish.
        unblock.signal()
        response.yield(true)
        response.finish()

        do {
            try await start.value
            XCTFail("Canceled capture accepted a stale permission grant")
        } catch is CancellationError {}
    }
}
