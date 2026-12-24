// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreVideo
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore

final class TestCamera: InputSource, SelectableInputSource, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (CameraInputFrame) -> Void)?
    private var started = false
    private var selectedID: String?
    private let authorizeOperation: @Sendable () async throws -> Void

    var didStart: Bool { lock.withLock { started } }
    var frameCallback: (@Sendable (CameraInputFrame) -> Void)? { lock.withLock { callback } }
    var isActive: Bool { lock.withLock { callback != nil } }
    var deviceID: String? { lock.withLock { selectedID } }

    init(authorize: @escaping @Sendable () async throws -> Void = {}) {
        authorizeOperation = authorize
    }

    func authorize() async throws { try await authorizeOperation() }

    func selectDevice(id: String?) async throws { lock.withLock { selectedID = id } }

    func start(onFrame: @escaping @Sendable (CameraInputFrame) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {
        lock.withLock {
            started = true
            callback = onFrame
        }
    }

    static func frame(index: Int64 = 0, deviceID: String = "test", fill: UInt32 = 0xffff0000) throws -> CameraInputFrame {
        var buffer: CVPixelBuffer?
        let width = CameraFrameCodec.width
        let height = CameraFrameCodec.height
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
        bytes.initializeMemory(as: UInt32.self, repeating: fill.littleEndian,
                               count: CVPixelBufferGetBytesPerRow(pixels) * height / MemoryLayout<UInt32>.stride)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return CameraInputFrame(pixels: pixels, time: CMTime(value: index, timescale: CameraFrameCodec.fps),
                                deviceID: deviceID)
    }

    static func keyframe() throws -> VideoPacket {
        let frame = try frame()
        return try XCTUnwrap(CameraVideoEncoder().encode(frame.pixels, at: frame.time))
    }

    func sendFrame() throws {
        let frame = try Self.frame()
        lock.withLock { callback }?(frame)
    }

    func stop() { lock.withLock { callback = nil } }
}

final class TestCameraSink: HostCameraSink, @unchecked Sendable {
    let frame = XCTestExpectation(description: "Camera delivered a decoded BGRA frame")
    let closed = XCTestExpectation(description: "Camera released its sink")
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

    private var count = 0
    private var closes = 0
    private var latest: CVPixelBuffer?

    var frameCount: Int { lock.withLock { count } }
    var latestFrame: CVPixelBuffer? { lock.withLock { latest } }
    var isOpen: Bool { lock.withLock { opened } }

    func open() throws -> any HostCameraSink {
        try lock.withLock {
            guard !opened else { throw CameraRedirectionError.busy }
            opened = true
            return self
        }
    }

    func write(_ buffer: CVPixelBuffer) throws {
        lock.withLock {
            XCTAssertTrue(opened)
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), 1280)
            XCTAssertEqual(CVPixelBufferGetHeight(buffer), 720)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
            latest = buffer
            count += 1
            if count == 1 { frame.fulfill() }
        }
    }

    func close() {
        lock.withLock {
            XCTAssertTrue(opened)
            opened = false
            latest = nil
            closes += 1
            if closes == 1 { closed.fulfill() }
        }
    }
}

final class CameraRedirectionTests: XCTestCase {
    func testCameraRequiresFullHostPolicyAndDevice() {
        func allowed(_ caps: HostCapabilities, policy: HostPolicy = .init(allowCamera: true)) -> Bool {
            caps.negotiated(policy: policy, clientRequested: .init(audioEnabled: false),
                            hasFileHandlers: false, hasClipboardHandler: false).camera
        }
        XCTAssertTrue(allowed(.init(camera: true)))
        XCTAssertFalse(allowed(.init(camera: true), policy: .init()))
        XCTAssertFalse(allowed(.init()))
        XCTAssertFalse(allowed(.init(edition: .basic, camera: true)))
    }

    func testHardwareH264RoundTripUsesFixedFormatAndBoundedWirePackets() throws {
        let packet = try TestCamera.keyframe()
        XCTAssertEqual(packet.codec, .h264)
        XCTAssertTrue(packet.isKeyframe)
        XCTAssertFalse(packet.parameterSets.isEmpty)
        let wire = try WireCodec.encodeCamera(packet, generation: 12)
        let decoded = try WireCodec.decodeCamera(wire)
        XCTAssertEqual(decoded.generation, 12)
        XCTAssertEqual(decoded.packet.payload, packet.payload)
        let buffer = try XCTUnwrap(CameraVideoDecoder().decode(decoded.packet))
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), 1280)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), 720)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 200)
        XCTAssertLessThan(bytes[0], 20)
        XCTAssertThrowsError(try WireCodec.encodeCamera(packet, generation: 0))
        XCTAssertThrowsError(try WireCodec.decodeCamera(Data(count: CameraFrameCodec.maxPacketBytes + 1)))
        XCTAssertThrowsError(try WireCodec.decodeCamera(wire.prefix(12)))
        let invalid = VideoPacket(codec: .h264, isKeyframe: true, width: 640, height: 480,
            scaleFactorPercent: 100, frameIndex: 0, presentationTimeMicros: 0,
            parameterSets: packet.parameterSets, payload: packet.payload)
        XCTAssertThrowsError(try WireCodec.encodeCamera(invalid, generation: 1))
    }

    func testPortraitNV12CaptureFitsInside720pWithoutStretching() throws {
        var source: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 720, 1280, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           attributes, &source), kCVReturnSuccess)
        let input = try XCTUnwrap(source)
        CVPixelBufferLockBaseAddress(input, [])
        for plane in 0..<2 {
            let address = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(input, plane))
            memset(address, plane == 0 ? 220 : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(input, plane) * CVPixelBufferGetHeightOfPlane(input, plane))
        }
        CVPixelBufferUnlockBaseAddress(input, [])
        let packet = try XCTUnwrap(CameraVideoEncoder().encode(input, at: .zero))
        let frame = try XCTUnwrap(CameraVideoDecoder().decode(packet))
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let row = 360 * CVPixelBufferGetBytesPerRow(frame)
        XCTAssertLessThan(bytes[row + 100 * 4], 20)
        XCTAssertGreaterThan(bytes[row + 640 * 4], 200)
        XCTAssertLessThan(bytes[row + 1180 * 4], 20)
    }

    func testGapsIgnoreDependentFramesAndCameraChangeEmitsKeyframe() throws {
        let encoder = try CameraInputEncoder()
        let decoder = CameraVideoDecoder()

        func encode(_ index: Int64, _ deviceID: String) throws -> VideoPacket {
            let frame = try TestCamera.frame(index: index, deviceID: deviceID, fill: 0xffff0000 + UInt32(index))
            return try WireCodec.decodeCamera(XCTUnwrap(encoder.encode(frame, generation: 1))).packet
        }

        let first = try encode(0, "front")
        XCTAssertTrue(first.isKeyframe)
        XCTAssertNotNil(decoder.decode(first))
        let dropped = try encode(1, "front")
        XCTAssertFalse(dropped.isKeyframe)
        let dependent = try encode(2, "front")
        XCTAssertFalse(dependent.isKeyframe)
        XCTAssertNil(decoder.decode(dependent))
        XCTAssertNil(decoder.decode(dropped), "Late media cannot restore a lost reference")
        let switched = try encode(3, "back")
        XCTAssertTrue(switched.isKeyframe)
        XCTAssertNotNil(decoder.decode(switched))
        XCTAssertNotNil(try decoder.decode(encode(4, "back")))
    }

    func testDecoderRecoversAtPeriodicKeyframeAfterReferenceLoss() throws {
        let encoder = try CameraVideoEncoder()
        let decoder = CameraVideoDecoder()
        let input = try TestCamera.frame()
        let first = try XCTUnwrap(encoder.encode(input.pixels, at: .zero))
        XCTAssertNotNil(decoder.decode(first))
        for index in 1...31 {
            let time = CMTime(value: Int64(index), timescale: CameraFrameCodec.fps)
            let packet = try XCTUnwrap(encoder.encode(input.pixels, at: time))
            if index == 1 { continue }
            if packet.isKeyframe {
                XCTAssertNotNil(decoder.decode(packet))
                return
            }
            XCTAssertNil(decoder.decode(packet))
        }
        XCTFail("No recovery keyframe within one second of encoding")
    }

    func testCameraBurstReachesLatestPictureWithoutAnotherKeyframe() async throws {
        let encoder = try CameraVideoEncoder()
        let red = try TestCamera.frame().pixels
        let blue = try TestCamera.frame(fill: 0xff0000ff).pixels
        // Pre-encode so delivery can outrun the serial decoder, as it does
        // when a stalled connection releases several packets together.
        let burst = try (0...15).map { index in
            let time = CMTime(value: Int64(index), timescale: CameraFrameCodec.fps)
            let packet = try XCTUnwrap(encoder.encode(index == 15 ? blue : red, at: time))
            XCTAssertEqual(packet.isKeyframe, index == 0)
            return try WireCodec.encodeCamera(packet, generation: 1)
        }
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let receiver = CameraReceiver()
        defer { receiver.close() }
        XCTAssertEqual(receiver.start(1, runtime: runtime) { _ in XCTFail("Camera revoked") }, .ready(mediaGeneration: 1))
        receiver.enqueue(burst[0])
        await fulfillment(of: [runtime.camera.frame], timeout: 3)
        for packet in burst.dropFirst() { receiver.enqueue(packet) }
        // A duplicate at the end produces no image. It must not suppress
        // the last successfully decoded picture while the queue drains.
        receiver.enqueue(burst[15])

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if let latest = runtime.camera.latestFrame {
                CVPixelBufferLockBaseAddress(latest, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(latest, .readOnly) }
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(latest)).assumingMemoryBound(to: UInt8.self)
                if bytes[0] > 200 && bytes[2] < 20 { return }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The final blue P-frame never reached the camera")
    }

    func testUnansweredPermissionLeavesHostCameraFreeAndCancellationNeverCaptures() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Camera", port: 0,
            runtime: runtime, policy: HostPolicy(allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Camera client"))
        _ = try await client.connect(host: "127.0.0.1", port: port)

        let permissionStarted = expectation(description: "Camera permission prompt is waiting for a response")
        let permission = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let camera = TestCamera {
            permissionStarted.fulfill()
            // Simulate an OS permission prompt that ignores Task cancellation.
            await Task.detached {
                var iterator = permission.stream.makeAsyncIterator()
                _ = await iterator.next()
            }.value
        }
        let startup = Task {
            try await client.startCamera(makeSource: { camera }) { _ in XCTFail("Unexpected callback") }
        }
        defer {
            startup.cancel()
            permission.continuation.finish()
        }
        await fulfillment(of: [permissionStarted], timeout: 3)
        _ = try await client.ping()
        let otherLease = try runtime.openCamera()
        otherLease.close()
        XCTAssertFalse(camera.didStart)

        startup.cancel()
        permission.continuation.yield(())
        do {
            try await startup.value
            XCTFail("Camera started after its pending permission request was cancelled")
        } catch is CancellationError {}
        XCTAssertFalse(camera.didStart)
        let finalLease = try runtime.openCamera()
        finalLease.close()
        await client.disconnect()
    }

    func testRequestedCameraWithoutMediaTimesOutAndCannotBeReused() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let receiver = CameraReceiver(initialMediaTimeout: .milliseconds(100))
        let revoked = expectation(description: "Host revoked the camera grant without a frame")
        XCTAssertEqual(receiver.start(1, runtime: runtime) { status in
            XCTAssertEqual(status, .unavailable)
            revoked.fulfill()
        }, .ready(mediaGeneration: 1))
        await fulfillment(of: [runtime.camera.closed, revoked], timeout: 3)
        XCTAssertEqual(receiver.start(1, runtime: runtime) { _ in XCTFail("Stale grant was reused") }, .unavailable)
        let otherLease = try runtime.openCamera()
        otherLease.close()
    }

    func testStopBeforeGrantAndStaleMediaCannotUseNewGrant() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let receiver = CameraReceiver()
        receiver.stop(1)
        XCTAssertEqual(receiver.start(1, runtime: runtime) { _ in }, .unavailable)
        XCTAssertEqual(receiver.start(2, runtime: runtime) { _ in }, .ready(mediaGeneration: 1))
        XCTAssertFalse(receiver.stop(1))
        XCTAssertEqual(CameraReceiver().start(1, runtime: runtime) { _ in }, .busy)
        let packet = try TestCamera.keyframe()
        receiver.enqueue(try WireCodec.encodeCamera(packet, generation: 99))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runtime.camera.frameCount, 0)
        receiver.enqueue(try WireCodec.encodeCamera(packet, generation: 1))
        await fulfillment(of: [runtime.camera.frame], timeout: 3)
        XCTAssertTrue(receiver.stop(2))
        receiver.close()
        XCTAssertEqual(receiver.start(3, runtime: runtime) { _ in }, .unavailable)
    }

    func testQUICCameraRequiresGrantAndLockRevokesIt() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Camera", port: 0,
            runtime: runtime, policy: HostPolicy(allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Camera client"))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertTrue(info.hostCapabilities.camera)
        let camera = TestCamera()
        XCTAssertFalse(camera.didStart)
        let revoked = expectation(description: "Screen lock revoked the camera grant")
        try await client.startCamera(makeSource: { camera }) { error in
            XCTAssertEqual(error as? CameraCaptureError, .locked)
            revoked.fulfill()
        }
        try camera.sendFrame()
        await fulfillment(of: [runtime.camera.frame], timeout: 3)

        runtime.lockDesktop()
        await fulfillment(of: [runtime.camera.closed, revoked], timeout: 3)
        XCTAssertFalse(camera.isActive)
        let deniedCamera = TestCamera()
        do {
            try await client.startCamera(makeSource: { deniedCamera }) { _ in XCTFail("Unexpected callback") }
            XCTFail("The host granted a camera while locked")
        } catch CameraCaptureError.locked {}
        XCTAssertFalse(deniedCamera.didStart)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testHostOptOutSuppressesCameraStart() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Opt out", port: 0,
            runtime: runtime))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Camera client"))
        let info = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertFalse(info.hostCapabilities.camera)
        let camera = TestCamera()
        do {
            try await client.startCamera(makeSource: { camera }) { _ in XCTFail("Unexpected callback") }
            XCTFail("Camera started without host policy")
        } catch CameraCaptureError.unavailable {}
        XCTAssertFalse(camera.didStart)
        await client.disconnect()
    }
}
