// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreImage
import CoreVideo
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore

final class TestCamera: InputSource, @unchecked Sendable {
    private let lock = NSLock()
    private var callback: (@Sendable (Data) -> Void)?
    private var started = false
    private let authorizeOperation: @Sendable () async throws -> Void

    var didStart: Bool { lock.withLock { started } }
    var frameCallback: (@Sendable (Data) -> Void)? { lock.withLock { callback } }
    var isActive: Bool { lock.withLock { callback != nil } }

    init(authorize: @escaping @Sendable () async throws -> Void = {}) {
        authorizeOperation = authorize
    }

    func authorize() async throws { try await authorizeOperation() }

    func start(onFrame: @escaping @Sendable (Data) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {
        lock.withLock {
            started = true
            callback = onFrame
        }
    }

    static func jpeg() throws -> Data {
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 480, height: 640))
        return try XCTUnwrap(CameraFrameCodec().encode(image))
    }

    func sendFrame() throws {
        let jpeg = try Self.jpeg()
        lock.withLock { callback }?(jpeg)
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

    var frameCount: Int { lock.withLock { count } }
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
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), 640)
            XCTAssertEqual(CVPixelBufferGetHeight(buffer), 480)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
            XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
            count += 1
            if count == 1 { frame.fulfill() }
        }
    }

    func close() {
        lock.withLock {
            XCTAssertTrue(opened)
            opened = false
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

    func testDecodeRequiresBoundedJPEGWithExactDimensions() throws {
        let codec = CameraFrameCodec()
        let jpeg = try TestCamera.jpeg()
        let packet = try WireCodec.encodeCamera(jpeg, generation: 12)
        let decoded = try WireCodec.decodeCamera(packet)
        XCTAssertEqual(decoded.generation, 12)
        XCTAssertEqual(decoded.jpeg, jpeg)
        let buffer = try codec.decode(decoded.jpeg)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(bytes[2], 200)
        XCTAssertLessThan(bytes[0], 20)
        XCTAssertThrowsError(try WireCodec.encodeCamera(jpeg, generation: 0))
        XCTAssertThrowsError(try WireCodec.decodeCamera(Data(count: CameraFrameCodec.maxPacketBytes + 1)))
        XCTAssertThrowsError(try codec.decode(Data(jpeg.prefix(100))))
        let small = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        let wrongSize = try XCTUnwrap(CIContext().jpegRepresentation(
            of: small, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [:]
        ))
        XCTAssertThrowsError(try codec.decode(wrongSize))
    }

    func testNoisyFrameFitsWireBudget() throws {
        let width = CameraFrameCodec.width
        let height = CameraFrameCodec.height
        var state: UInt32 = 1
        var pixels = Data(count: width * height * 4)
        for index in pixels.indices {
            if index % 4 == 3 {
                pixels[index] = 255
            } else {
                state = 1_664_525 &* state &+ 1_013_904_223
                pixels[index] = UInt8(state >> 24)
            }
        }
        let image = CIImage(bitmapData: pixels, bytesPerRow: width * 4, size: CGSize(width: width, height: height),
                            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let jpeg = try XCTUnwrap(CameraFrameCodec().encode(image))
        XCTAssertLessThanOrEqual(jpeg.count, CameraFrameCodec.maxJPEGBytes)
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
        let jpeg = try TestCamera.jpeg()
        receiver.enqueue(try WireCodec.encodeCamera(jpeg, generation: 99))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runtime.camera.frameCount, 0)
        receiver.enqueue(try WireCodec.encodeCamera(jpeg, generation: 1))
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
