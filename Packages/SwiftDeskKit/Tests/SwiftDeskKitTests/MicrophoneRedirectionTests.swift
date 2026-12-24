// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore

/// Substitute only the hardware at each end. Capture consent, the actual
/// encoder, authenticated tunnel, request/response and decoder stay in the path.
final class TestMicrophone: InputSource, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable ([Float]) -> Void)?
    private var started = false
    var didStart: Bool { lock.withLock { started } }
    var pcmCallback: (@Sendable ([Float]) -> Void)? { lock.withLock { callback } }
    var isActive: Bool { lock.withLock { callback != nil } }

    func authorize() async throws {}

    func start(onFrame: @escaping @Sendable ([Float]) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {
        lock.withLock {
            started = true
            callback = onFrame
        }
    }

    func sendTone() async throws {
        for i in 0..<12 {
            let samples: [Float] = (0..<512).flatMap { j -> [Float] in
                let value = Float(sin(Double(i * 512 + j) * 2 * Double.pi * 440 / 48_000)) * 0.4
                return [value, value]
            }
            let deliver = lock.withLock { callback }
            deliver?(samples)
            try await Task.sleep(for: .milliseconds(11))
        }
    }

    func stop() { lock.withLock { callback = nil } }
}

final class TestMicrophoneHost: HostRuntime, HostMicrophoneSink, @unchecked Sendable {
    let edition = HostEdition.full
    let camera = TestCameraSink()
    private var cameraEnabled: Bool
    private var microphoneEnabled: Bool
    let frameSource: any HostFrameSource = SyntheticFrameSource(width: 640, height: 360)
    let heard = XCTestExpectation(description: "Decoded non-silent 48 kHz mono audio")
    let flushed = XCTestExpectation(description: "Flushed virtual microphone")
    private let lock = NSLock()
    private var opened = false
    private var readers: Bool? = true

    func setReaders(_ value: Bool?) { lock.withLock { readers = value } }

    func hasReaders() throws -> Bool {
        try lock.withLock {
            guard let readers else { throw TestError.readFailed }
            return readers
        }
    }

    private enum TestError: Error { case readFailed }

    private var failing = false
    private var locked = false
    private var received = 0
    var packetCount: Int { lock.withLock { received } }

    private let beforeProbe: @Sendable () -> Void

    init(cameraEnabled: Bool = false, microphoneEnabled: Bool = true, beforeProbe: @escaping @Sendable () -> Void = {}) {
        self.beforeProbe = beforeProbe
        self.cameraEnabled = cameraEnabled
        self.microphoneEnabled = microphoneEnabled
    }

    func inputAvailability(checkMicrophone: Bool, checkCamera: Bool) -> HostInputAvailability {
        let caps = currentCapabilities()
        beforeProbe()
        return .init(microphone: checkMicrophone && caps.microphone, camera: checkCamera && caps.camera)
    }

    func setAvailability(_ availability: HostInputAvailability) {
        lock.withLock {
            microphoneEnabled = availability.microphone
            cameraEnabled = availability.camera
        }
    }

    func currentCapabilities() -> HostCapabilities {
        lock.withLock { HostCapabilities(microphone: microphoneEnabled, camera: cameraEnabled) }
    }
    func openCamera() throws -> any HostCameraSink { try camera.open() }
    func permissionState() -> HostPermissionState {
        .init(screenRecording: true, accessibility: true, postEvents: true)
    }
    func requestPermission(_ kind: HostPermissionKind) -> HostPermissionState { permissionState() }

    func openMicrophone() throws -> any HostMicrophoneSink {
        try lock.withLock {
            guard !opened else { throw MicrophoneRedirectionError.busy }
            opened = true
            return self
        }
    }

    func isScreenLocked() -> Bool { lock.withLock { locked } }
    func lockDesktop() { lock.withLock { locked = true } }
    func failWrites() { lock.withLock { failing = true } }

    func write(_ samples: [Float]) throws {
        try lock.withLock {
            XCTAssertTrue(opened)
            if failing { throw MicrophoneRedirectionError.unavailable }
            XCTAssertEqual(samples.count, 512)
            XCTAssertTrue(samples.allSatisfy { (-1...1).contains($0) })
            if samples.contains(where: { abs($0) > 0.1 }) {
                received += 1
                if received == 3 { heard.fulfill() }
            }
        }
    }

    func close() {
        lock.withLock {
            XCTAssertTrue(opened)
            opened = false
            flushed.fulfill()
        }
    }
}

final class MicrophoneRedirectionTests: XCTestCase {
    func testMicrophoneIsIndependentOfPlaybackAndRequiresPermissionAndDevice() {
        func allowed(_ caps: HostCapabilities, _ policy: HostPolicy = .init(allowMicrophone: true)) -> Bool {
            caps.negotiated(policy: policy, clientRequested: .init(audioEnabled: false),
                            hasFileHandlers: false, hasClipboardHandler: false).microphone
        }
        let full = HostCapabilities(microphone: true)
        XCTAssertTrue(allowed(full, .init(allowAudio: false, allowMicrophone: true)))
        XCTAssertFalse(allowed(full, .init()))
        XCTAssertFalse(allowed(.init()))
        XCTAssertFalse(allowed(.init(edition: .basic, microphone: true)))
        XCTAssertFalse(allowed(.init(edition: .synthetic, microphone: true)))
    }

    func testMalformedMicrophonePacketIsRejectedBeforeDecoding() throws {
        let packet = AudioPacket(codec: .aacELD, channels: 2, sampleRate: 48000, frameCount: 512,
                                 presentationTimeMicros: 123, sequence: 7, payload: Data([1, 2]))
        let encoded = WireCodec.encodeMicrophone(packet, generation: 42)
        let result = try WireCodec.decodeMicrophone(encoded)
        XCTAssertEqual(result.packet, packet)
        XCTAssertEqual(result.generation, 42)
        XCTAssertThrowsError(try WireCodec.decodeMicrophone(encoded.dropLast(2)))
        XCTAssertThrowsError(try WireCodec.decodeMicrophone(encoded + Data(count: 2048)))
        for offset in [8, 9, 10, 14] {
            var corrupt = encoded
            corrupt[offset] = 99
            XCTAssertThrowsError(try WireCodec.decodeMicrophone(corrupt))
        }
    }

    func testRequestedMicrophoneWithoutMediaReleasesDevice() async throws {
        let receiver = MicrophoneReceiver(initialMediaTimeout: .milliseconds(100))
        let host = TestMicrophoneHost()
        let revoked = expectation(description: "Idle microphone grant revoked")
        host.flushed.assertForOverFulfill = false
        XCTAssertEqual(receiver.start(1, runtime: host) { status in
            XCTAssertEqual(status, .unavailable)
            revoked.fulfill()
        }, .ready(mediaGeneration: 1))
        await fulfillment(of: [host.flushed, revoked], timeout: 3)
        XCTAssertEqual(receiver.start(1, runtime: host) { _ in XCTFail("Stale grant reopened") }, .unavailable)
        let secondReceiver = MicrophoneReceiver()
        XCTAssertEqual(secondReceiver.start(1, runtime: host) { _ in }, .ready(mediaGeneration: 1))
        secondReceiver.close()
    }

    func testMutedAndStaleGenerationsCannotWriteOrReopen() throws {
        let receiver = MicrophoneReceiver()
        let host = TestMicrophoneHost()
        receiver.stop(1)
        XCTAssertEqual(receiver.start(1, runtime: host) { _ in }, .unavailable)
        XCTAssertEqual(receiver.start(2, runtime: host) { _ in }, .ready(mediaGeneration: 1))
        XCTAssertFalse(receiver.stop(1))
        XCTAssertEqual(MicrophoneReceiver().start(1, runtime: host) { _ in }, .busy)
        XCTAssertTrue(receiver.stop(2))
        receiver.close()
        XCTAssertEqual(receiver.start(3, runtime: host) { _ in }, .unavailable)
    }

    func testQUICMicrophoneWithPlaybackDisabledAndDeviceFailure() async throws {
        let runtime = TestMicrophoneHost()
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Mic", port: 0,
            runtime: runtime, policy: HostPolicy(allowAudio: false, allowMicrophone: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Mic client",
                                                           preferences: SessionPreferences(audioEnabled: false)))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertFalse(info.hostCapabilities.systemAudio)
        XCTAssertTrue(info.hostCapabilities.microphone)
        let mic = TestMicrophone()
        XCTAssertFalse(mic.didStart)
        try await client.startMicrophone(makeSource: { mic }) { error in XCTFail("Unexpected error: \(error)") }
        try await mic.sendTone()
        await fulfillment(of: [runtime.heard], timeout: 3)
        client.stopMicrophone()
        XCTAssertFalse(mic.isActive)
        await fulfillment(of: [runtime.flushed], timeout: 3)
        let count = runtime.packetCount
        try await mic.sendTone()
        XCTAssertEqual(runtime.packetCount, count)

        runtime.failWrites()
        let stopped = expectation(description: "Failure reported to client")
        try await client.startMicrophone(makeSource: { mic }) { error in
            XCTAssertEqual(error as? MicrophoneRedirectionError, .unavailable)
            stopped.fulfill()
        }
        try await mic.sendTone()
        await fulfillment(of: [stopped], timeout: 3)
        XCTAssertFalse(mic.isActive)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testHostLockRevokesCaptureAndFlushesWithoutDisconnecting() async throws {
        let runtime = TestMicrophoneHost()
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Lock", port: 0,
            runtime: runtime, policy: HostPolicy(allowMicrophone: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Lock client"))
        _ = try await client.connect(host: "127.0.0.1", port: port)
        let mic = TestMicrophone()
        let revoked = expectation(description: "Host revoked a live grant")
        try await client.startMicrophone(makeSource: { mic }) { error in
            XCTAssertEqual(error as? MicrophoneRedirectionError, .locked)
            revoked.fulfill()
        }
        runtime.lockDesktop()
        await fulfillment(of: [runtime.flushed, revoked], timeout: 3)
        XCTAssertFalse(mic.isActive)
        do {
            try await client.startMicrophone(makeSource: { mic }) { _ in XCTFail("Unexpected callback") }
            XCTFail("The host accepted a new microphone while locked")
        } catch MicrophoneRedirectionError.locked {}
        XCTAssertFalse(mic.isActive)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testPolicyRejectionNeverRequestsLocalCapture() async throws {
        let runtime = TestMicrophoneHost()
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Denied", port: 0,
                                                      runtime: runtime))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Denied client"))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertFalse(info.hostCapabilities.microphone)
        let mic = TestMicrophone()
        do {
            try await client.startMicrophone(makeSource: { mic }) { _ in XCTFail("Unexpected callback") }
            XCTFail("Client started capture without permission")
        } catch MicrophoneRedirectionError.unavailable {}
        XCTAssertFalse(mic.didStart)
        await client.disconnect()
    }
}
