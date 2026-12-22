// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import XCTest
@testable import SwiftDeskClient

final class MicrophoneCaptureTests: XCTestCase {
    func testStopInvalidatesPendingPermissionGrant() async throws {
        let permissionRequested = expectation(description: "Permission requested")
        let (permissions, response) = AsyncStream<Bool>.makeStream()
        let capture = MicrophoneCapture {
            permissionRequested.fulfill()
            var iterator = permissions.makeAsyncIterator()
            return await iterator.next() == true
        }
        let start = Task {
            try await capture.start(onPCM: { _ in XCTFail("Capture started after stop") },
                                    onFailure: { _ in XCTFail("An explicit stop reported a failure") })
        }
        await fulfillment(of: [permissionRequested], timeout: 2)
        capture.stop()
        response.yield(true)
        response.finish()

        do {
            try await start.value
            XCTFail("A stale permission grant completed startup")
        } catch is CancellationError {
            // The grant was discarded before creating an audio engine.
        }
    }

    #if os(macOS)
    func testHeadsetNegotiates24KHzWhileStarting() throws {
        var hardware = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let headset = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        var attempts = [Double]()
        let input = try MacMicrophoneInput(readFormat: { hardware }) { tap in
            attempts.append(tap.sampleRate)
            if tap != headset {
                hardware = headset
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            }
        }
        XCTAssertEqual(attempts, [48_000, 24_000])
        XCTAssertEqual(input.format, headset)

        let converter = try MicrophonePCMConverter(inputFormat: input.format, capacity: 2400)
        let buffer = try makeBuffer(input.format, frames: 2400) { _, _ in 0.25 }
        var packets = [[Float]]()
        try converter.consume(buffer) { packets.append($0) }
        XCTAssertEqual(packets.count, 9)
        let packet = try XCTUnwrap(packets.last)
        XCTAssertEqual(packet.count, 1024)
        XCTAssertEqual(packet[512], 0.25, accuracy: 0.005)
        XCTAssertEqual(packet[512], packet[513])
    }

    func testConfigurationNotificationKeepsOnlyRunningVerifiedInput() throws {
        let initial = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let input = try MacMicrophoneInput(readFormat: { initial }, startTap: { _ in })
        let same = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let changed = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        XCTAssertTrue(input.isValid(isRunning: true, verifiedFormat: same))
        XCTAssertFalse(input.isValid(isRunning: false, verifiedFormat: same))
        XCTAssertFalse(input.isValid(isRunning: true, verifiedFormat: changed))
        XCTAssertFalse(input.isValid(isRunning: true, verifiedFormat: nil))
    }

    func testFormatRetryRequiresOriginalDevice() throws {
        let original = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var attempts = 0
        XCTAssertThrowsError(try MacMicrophoneInput(readFormat: {
            guard attempts == 0 else { throw MicrophoneCaptureError.routeChanged }
            return original
        }) { _ in
            attempts += 1
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        }) { error in
            XCTAssertEqual(error as? MicrophoneCaptureError, .routeChanged)
        }
        XCTAssertEqual(attempts, 1)
    }

    func testFormatRetryIsBoundedAndSkipsUnchangedFormats() throws {
        let original = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let updated = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        for (second, expectedAttempts) in [(original, 1), (updated, 2)] {
            var attempts = 0
            XCTAssertThrowsError(try MacMicrophoneInput(readFormat: {
                attempts == 0 ? original : second
            }) { _ in
                attempts += 1
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
            })
            XCTAssertEqual(attempts, expectedAttempts)
        }
    }
    #endif

    func testPacketizesMonoAcrossInputBuffers() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let converter = try MicrophonePCMConverter(inputFormat: format, capacity: 640)
        let first = try makeBuffer(format, frames: 128) { frame, _ in Float(frame) }
        let second = try makeBuffer(format, frames: 640) { frame, _ in Float(128 + frame) }
        let third = try makeBuffer(format, frames: 256) { frame, _ in Float(768 + frame) }
        var packets: [[Float]] = []
        try converter.consume(first) { packets.append($0) }
        XCTAssertTrue(packets.isEmpty)
        try converter.consume(second) { packets.append($0) }
        XCTAssertEqual(packets.count, 1)
        try converter.consume(third) { packets.append($0) }
        XCTAssertEqual(packets.count, 2)
        let expected = (0..<1024).flatMap { [Float($0), Float($0)] }
        XCTAssertEqual(packets.flatMap { $0 }, expected)
    }

    func testPreservesStereoChannelsAt48KHz() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let converter = try MicrophonePCMConverter(inputFormat: format, capacity: 512)
        let buffer = try makeBuffer(format, frames: 512) { frame, channel in
            Float(channel == 0 ? frame : -frame)
        }
        var packets: [[Float]] = []
        try converter.consume(buffer) { packets.append($0) }
        XCTAssertEqual(packets, [(0..<512).flatMap { [Float($0), Float(-$0)] }])
    }

    func testResamples44100HzMonoTo48KHzStereo() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let converter = try MicrophonePCMConverter(inputFormat: format, capacity: 441)
        let buffer = try makeBuffer(format, frames: 441) { _, _ in 0.25 }
        var packets: [[Float]] = []
        for _ in 0..<10 {
            try converter.consume(buffer) { packets.append($0) }
        }
        // 100 ms at 48 kHz contains 9 complete packets. This also allows for
        // the small amount of audio the converter retains between calls.
        XCTAssertEqual(packets.count, 9)
        for packet in packets {
            XCTAssertEqual(packet.count, 1024)
            for frame in 0..<512 {
                XCTAssertEqual(packet[frame * 2], packet[frame * 2 + 1])
            }
        }
        if let packet = packets.last {
            XCTAssertEqual(packet[512], 0.25, accuracy: 0.005)
        }
    }

    private func makeBuffer(
        _ format: AVAudioFormat,
        frames: AVAudioFrameCount,
        sample: (Int, Int) -> Float
    ) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                channels[channel][frame] = sample(frame, channel)
            }
        }
        return buffer
    }
}
