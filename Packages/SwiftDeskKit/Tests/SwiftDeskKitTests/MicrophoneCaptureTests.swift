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
    func testMacExplicitSelectionRejectsVirtualMicrophoneWithoutStartingCapture() async throws {
        let capture = MicrophoneCapture {
            XCTFail("Selecting a device must not request permission")
            return false
        }

        do {
            try await capture.selectDevice(id: "xyz.pan1c.remote.microphone")
            XCTFail("Selection accepted ScreenSwoop’s virtual microphone")
        } catch {
            XCTAssertEqual(error as? MicrophoneCaptureError, .virtualMicrophone)
        }
    }

    func testMacReopenDiscardsLateSamplesAndPreservesStereo() throws {
        let format = MacMicrophoneSamples.format
        let input = try makeSample(format, frames: 512)
        let old = try MicrophonePipeline(nativeFormat: format, onPCM: { _ in
            XCTFail("A stopped capture delivered audio")
        }, onFailure: { XCTFail("\($0)") })
        let previous = try MacMicrophoneSamples(receive: old.receive, onFailure: { XCTFail("\($0)") })
        old.enable()
        old.stop()

        let delivered = expectation(description: "New capture delivered one 512-frame packet")
        let current = try MicrophonePipeline(nativeFormat: format, onPCM: { packet in
            XCTAssertEqual(packet.count, 1024)
            XCTAssertEqual(packet[0], 0.25)
            XCTAssertEqual(packet[1], -0.25)
            delivered.fulfill()
        }, onFailure: { XCTFail("\($0)") })
        defer { current.stop() }
        let next = try MacMicrophoneSamples(receive: current.receive, onFailure: { XCTFail("\($0)") })
        next.consume(input) // Before the input device has been verified.
        current.enable()
        previous.consume(input)
        next.consume(input)
        wait(for: [delivered], timeout: 2)
    }

    func testMacOutputCanBeReconfiguredWithoutOpeningHardware() throws {
        for _ in 0..<5 {
            let session = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            guard session.canAddOutput(output) else { return XCTFail("Cannot add audio output") }
            session.addOutput(output)
            output.audioSettings = MacMicrophoneSamples.format.settings
            let samples = try MacMicrophoneSamples(receive: { _ in XCTFail() }, onFailure: { _ in XCTFail() })
            output.setSampleBufferDelegate(samples, queue: samples.queue)
            XCTAssertTrue(output.sampleBufferDelegate === samples)
            output.setSampleBufferDelegate(nil, queue: nil)
            XCTAssertNil(output.sampleBufferDelegate)
            session.removeOutput(output)
        }
    }

    func testUnexpectedDeliveryFormatFailsOnceWithoutReusingOldSamples() throws {
        let staleFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let stale = try makeSample(staleFormat, frames: 256)
        var failures = 0
        let samples = try MacMicrophoneSamples(receive: { _ in XCTFail("Unexpected PCM") }) { error in
            XCTAssertEqual(error as? MicrophoneCaptureError, .conversionFailed)
            failures += 1
        }
        samples.consume(stale)
        samples.consume(stale)
        samples.consume(try makeSample(MacMicrophoneSamples.format, frames: 512))
        XCTAssertEqual(failures, 1)
    }

    private func makeSample(_ format: AVAudioFormat, frames: AVAudioFrameCount) throws -> CMSampleBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(format.channelCount) {
            for frame in 0..<Int(frames) {
                data[channel][frame * buffer.stride] = channel == 0 ? 0.25 : -0.25
            }
        }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: Int(frames), presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample
        )
        XCTAssertEqual(status, noErr)
        let result = try XCTUnwrap(sample)
        try result.setDataBuffer(fromAudioBufferList: buffer.audioBufferList)
        return result
    }
    #endif

    func testResamples24KHzHeadsetTo48KHzStereo() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let converter = try MicrophonePCMConverter(inputFormat: format, capacity: 2400)
        let buffer = try makeBuffer(format, frames: 2400) { _, _ in 0.25 }
        var packets = [[Float]]()
        try converter.consume(buffer) { packets.append($0) }
        XCTAssertEqual(packets.count, 9)
        let packet = try XCTUnwrap(packets.last)
        XCTAssertEqual(packet.count, 1024)
        XCTAssertEqual(packet[512], 0.25, accuracy: 0.005)
        XCTAssertEqual(packet[512], packet[513])
    }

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
