// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore

final class InputDemandTests: XCTestCase {
    private func waitFor(_ message: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !check() {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testQUICSharingFollowsEachReaderIndependentlyAndStopsOnLock() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        runtime.setReaders(false)
        runtime.camera.setReaders(false)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Demand", port: 0,
            runtime: runtime, policy: HostPolicy(allowMicrophone: true, allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        _ = try await client.connect(host: "127.0.0.1", port: port)

        let mic = TestMicrophone()
        let camera = TestCamera()
        let micChanges = expectation(description: "Mic started and paused twice")
        micChanges.expectedFulfillmentCount = 4
        let cameraChanges = expectation(description: "Camera started and paused")
        cameraChanges.expectedFulfillmentCount = 2
        let locked = expectation(description: "Lock retired both standby grants")
        locked.expectedFulfillmentCount = 2
        try await client.startMicrophone(makeSource: { mic }, onActivityChanged: { _ in micChanges.fulfill() }) {
            XCTAssertEqual($0 as? MicrophoneRedirectionError, .locked)
            locked.fulfill()
        }
        try await client.startCamera(makeSource: { camera }, onActivityChanged: { _ in cameraChanges.fulfill() }) {
            XCTAssertEqual($0 as? CameraCaptureError, .locked)
            locked.fulfill()
        }
        XCTAssertFalse(mic.didStart)
        XCTAssertFalse(camera.didStart)
        XCTAssertFalse(client.isMicrophoneCapturing)
        XCTAssertFalse(client.isCameraCapturing)

        runtime.setReaders(true)
        try await waitFor("Microphone never started") { client.isMicrophoneCapturing }
        XCTAssertTrue(mic.isActive)
        XCTAssertFalse(camera.didStart)
        try await mic.sendTone()
        await fulfillment(of: [runtime.heard], timeout: 3)

        runtime.camera.setReaders(true)
        try await waitFor("Camera never started") { client.isCameraCapturing }
        XCTAssertTrue(mic.isActive)
        try camera.sendFrame()
        await fulfillment(of: [runtime.camera.frame], timeout: 3)
        runtime.setReaders(false)
        try await waitFor("Mic stayed on after the last reader left") { !mic.isActive }
        XCTAssertFalse(client.isMicrophoneCapturing)
        XCTAssertTrue(camera.isActive)

        runtime.setReaders(true)
        runtime.camera.setReaders(false)
        try await waitFor("Reopening the microphone didn't resume sharing") { client.isMicrophoneCapturing }
        try await waitFor("Camera stayed on after the last reader left") { !camera.isActive }
        let previousCount = runtime.packetCount
        try await mic.sendTone()
        try await waitFor("Resumed microphone did not deliver media") { runtime.packetCount > previousCount }
        runtime.setReaders(false)
        await fulfillment(of: [micChanges, cameraChanges], timeout: 3)
        XCTAssertFalse(mic.isActive)
        XCTAssertFalse(camera.isActive)

        runtime.lockDesktop()
        await fulfillment(of: [locked, runtime.flushed, runtime.camera.closed], timeout: 3)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testStandbyHasNoFirstFrameDeadlineAndResumeRejectsDelayedMedia() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        runtime.camera.setReaders(false)
        let receiver = CameraReceiver(initialMediaTimeout: .milliseconds(250))
        let revoked = expectation(description: "Only a requested stream can time out")
        XCTAssertEqual(receiver.start(7, runtime: runtime) { status in
            XCTAssertEqual(status, .unavailable)
            revoked.fulfill()
        }, .standby)
        runtime.camera.setReaders(true)
        XCTAssertNil(receiver.refreshDemand(), "Updates cannot overtake the initial reply")
        receiver.didSendInitialStatus(7)
        XCTAssertEqual(receiver.refreshDemand()?.1, .ready(mediaGeneration: 1))
        XCTAssertNil(receiver.refreshDemand())
        runtime.camera.setReaders(false)
        XCTAssertEqual(receiver.refreshDemand()?.1, .standby)
        let oldFrame = try WireCodec.encodeCamera(TestCamera.keyframe(), generation: 1)
        receiver.enqueue(oldFrame)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(runtime.camera.frameCount, 0)
        XCTAssertThrowsError(try runtime.openCamera(), "Standby still owns the virtual input")
        runtime.camera.setReaders(true)
        XCTAssertEqual(receiver.refreshDemand()?.1, .ready(mediaGeneration: 2))
        receiver.enqueue(oldFrame)
        await fulfillment(of: [revoked, runtime.camera.closed], timeout: 3)
        XCTAssertEqual(runtime.camera.frameCount, 0)
    }

    func testLockWhileWaitingForAReaderCannotStartCapture() {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        runtime.camera.setReaders(false)
        let receiver = CameraReceiver()
        XCTAssertEqual(receiver.start(1, runtime: runtime) { _ in XCTFail() }, .standby)
        receiver.didSendInitialStatus(1)
        runtime.lockDesktop()
        runtime.camera.setReaders(true)
        XCTAssertEqual(receiver.refreshDemand()?.1, .locked)
        XCTAssertFalse(receiver.stop(1))
    }

    func testReaderQueryFailureRevokesTheGrant() {
        let runtime = TestMicrophoneHost()
        let receiver = MicrophoneReceiver()
        XCTAssertEqual(receiver.start(1, runtime: runtime) { _ in XCTFail() }, .ready(mediaGeneration: 1))
        receiver.didSendInitialStatus(1)
        runtime.setReaders(nil)
        XCTAssertEqual(receiver.refreshDemand()?.1, .unavailable)
        runtime.setReaders(true)
        XCTAssertNil(receiver.refreshDemand())
        XCTAssertFalse(receiver.stop(1))
    }

    func testMicrophoneSendsNothingBeforeDemandOrFromLateCallbacks() async throws {
        let tunnel = RecordingTunnel()
        let mic = TestMicrophone()
        let uplink = MicrophoneUplink(generation: 2, tunnel: tunnel, makeSource: { mic },
                                     onActivityChanged: { _ in }, onFailure: { _ in XCTFail() })
        let request = Task { try await uplink.start() }
        try await waitFor("Missing sharing request") { tunnel.count(.control) == 1 }
        XCTAssertFalse(mic.didStart)
        uplink.receive(.standby)
        try await request.value
        XCTAssertFalse(mic.didStart)
        XCTAssertEqual(tunnel.count(.audio), 0)

        uplink.receive(.ready(mediaGeneration: 1))
        try await waitFor("Mic didn't start") { uplink.isCapturing }
        let previous = try XCTUnwrap(mic.pcmCallback)
        try await mic.sendTone()
        try await waitFor("No audio sent") { tunnel.count(.audio) > 0 }
        uplink.receive(.standby)
        XCTAssertFalse(mic.isActive)
        let count = tunnel.count(.audio)
        for _ in 0..<12 { previous([Float](repeating: 0.5, count: 1024)) }
        uplink.stop()
        uplink.receive(.ready(mediaGeneration: 2))
        try await waitFor("Missing stop") { tunnel.count(.control) == 2 }
        XCTAssertFalse(mic.isActive)
        XCTAssertEqual(tunnel.count(.audio), count)
    }

    func testCameraSendsNothingWhileIdleAndCannotRestartAfterStop() async throws {
        let tunnel = RecordingTunnel()
        let camera = TestCamera()
        let activity = AsyncStream.makeStream(of: Bool.self)
        let uplink = CameraUplink(generation: 4, tunnel: tunnel, makeSource: { camera },
                                  onActivityChanged: { activity.continuation.yield($0) },
                                  onFailure: { _ in XCTFail() })
        uplink.receive(.ready(mediaGeneration: 1))
        XCTAssertFalse(camera.didStart)
        let request = Task { try await uplink.start() }
        try await waitFor("Missing sharing request") { tunnel.count(.control) == 1 }
        uplink.receive(.standby)
        try await request.value
        XCTAssertFalse(camera.didStart)
        XCTAssertEqual(tunnel.count(.camera), 0)

        uplink.receive(.ready(mediaGeneration: 1))
        try await waitFor("No capture") { uplink.isCapturing }
        let oldCallback = try XCTUnwrap(camera.frameCallback)
        try camera.sendFrame()
        try await waitFor("No frame") { tunnel.count(.camera) == 1 }
        uplink.receive(.standby)
        XCTAssertFalse(camera.isActive)
        oldCallback(try TestCamera.frame())
        uplink.receive(.ready(mediaGeneration: 1))
        XCTAssertFalse(camera.isActive)
        uplink.receive(.ready(mediaGeneration: 2))
        try await waitFor("No capture after resume") { uplink.isCapturing }
        oldCallback(try TestCamera.frame())
        try camera.sendFrame()
        try await waitFor("No fresh frame") { tunnel.count(.camera) == 2 }
        uplink.stop()
        uplink.receive(.ready(mediaGeneration: 3))
        try await waitFor("Missing stop") { tunnel.count(.control) == 2 }
        XCTAssertFalse(camera.isActive)
        XCTAssertEqual(try tunnel.cameraGenerations(), [1, 2])
        let delivered = expectation(description: "Ordered activity callbacks")
        let observer = Task {
            var events: [Bool] = []
            for await event in activity.stream.prefix(4) { events.append(event) }
            XCTAssertEqual(events, [true, false, true, false])
            delivered.fulfill()
        }
        defer { observer.cancel() }
        await fulfillment(of: [delivered], timeout: 2)
    }

    func testSelectionFailureIsReportedAfterSharingStops() async throws {
        let selectionStarted = expectation(description: "Device selection reached the active source")
        let source = BlockingSelectableMicrophone(selectionStarted: selectionStarted)
        let uplink = try await startSelectableMicrophone(source, replacement: TestMicrophone())
        defer { uplink.stop() }

        let selection = Task { try await uplink.selectDevice(id: "replacement") }
        await fulfillment(of: [selectionStarted], timeout: 2)
        uplink.stop()
        source.rejectSelection()

        do {
            try await selection.value
            XCTFail("A failed switch reported success after the grant stopped")
        } catch BlockingSelectableMicrophone.SelectionError.rejected {
        }
        XCTAssertFalse(uplink.isCapturing)
    }

    func testRetiringOldCapturePreservesPendingSelectionForNextReader() async throws {
        let selectionStarted = expectation(description: "Device selection reached the active source")
        let source = BlockingSelectableMicrophone(selectionStarted: selectionStarted)
        let replacement = TestMicrophone()
        let uplink = try await startSelectableMicrophone(source, replacement: replacement)
        defer { uplink.stop() }

        let selection = Task { try await uplink.selectDevice(id: "replacement") }
        await fulfillment(of: [selectionStarted], timeout: 2)
        uplink.receive(.standby)
        source.rejectSelection()

        try await selection.value
        XCTAssertFalse(uplink.isCapturing)
        XCTAssertFalse(replacement.didStart)
        uplink.receive(.ready(mediaGeneration: 2))
        try await waitFor("Replacement device did not start") { replacement.isActive }
    }

    private func startSelectableMicrophone(
        _ source: BlockingSelectableMicrophone, replacement: TestMicrophone
    ) async throws -> MicrophoneUplink {
        let tunnel = RecordingTunnel()
        let uplink = MicrophoneUplink(
            generation: 5, tunnel: tunnel, makeSource: { source },
            makeSelectableSource: { id in
                if id == "replacement" { return replacement }
                return source
            },
            onActivityChanged: { _ in }, onFailure: { _ in XCTFail() }
        )
        let request = Task { try await uplink.start() }
        try await waitFor("Missing sharing request") { tunnel.count(.control) == 1 }
        uplink.receive(.ready(mediaGeneration: 1))
        try await request.value
        XCTAssertTrue(uplink.isCapturing)
        return uplink
    }

    func testCameraSelectionPersistsAcrossDemandAndUpdatesActiveSource() async throws {
        let tunnel = RecordingTunnel()
        let front = TestCamera()
        let back = TestCamera()
        let uplink = CameraUplink(
            generation: 3, tunnel: tunnel, makeSource: { front },
            makeSelectableSource: { $0 == "back" ? back : front }, selectedDeviceID: "front",
            onActivityChanged: { _ in }, onFailure: { _ in XCTFail() }
        )
        defer { uplink.stop() }
        let request = Task { try await uplink.start() }
        try await waitFor("Missing sharing request") { tunnel.count(.control) == 1 }
        uplink.receive(.standby)
        try await request.value
        try await uplink.selectDevice(id: "back")
        XCTAssertFalse(front.didStart)
        XCTAssertFalse(back.didStart)

        uplink.receive(.ready(mediaGeneration: 1))
        try await waitFor("Selected camera did not start") { back.isActive }
        try await uplink.selectDevice(id: "front")
        XCTAssertEqual(back.deviceID, "front")
        XCTAssertFalse(front.didStart)

        uplink.receive(.standby)
        XCTAssertFalse(back.isActive)
        uplink.receive(.ready(mediaGeneration: 2))
        try await waitFor("Camera selection was lost in standby") { front.isActive }
    }
}

private final class BlockingSelectableMicrophone: InputSource, SelectableInputSource, @unchecked Sendable {
    enum SelectionError: Error { case rejected }

    private let selectionStarted: XCTestExpectation
    private let selectionGate = AsyncStream.makeStream(of: Void.self)

    init(selectionStarted: XCTestExpectation) {
        self.selectionStarted = selectionStarted
    }

    func authorize() async throws {}

    func start(onFrame: @escaping @Sendable ([Float]) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {}

    func selectDevice(id: String?) async throws {
        selectionStarted.fulfill()
        var iterator = selectionGate.stream.makeAsyncIterator()
        _ = await iterator.next()
        throw SelectionError.rejected
    }

    func rejectSelection() {
        selectionGate.continuation.finish()
    }

    func stop() {}
}

/// Counts actual media sends, independent of what a host decoder might discard.
private final class RecordingTunnel: SessionTunnel, @unchecked Sendable {
    let channelBinding = Data()
    let framingOverheadBytes = 0
    private let lock = NSLock()
    private var messages: [(StreamKind, Data)] = []

    func count(_ kind: StreamKind) -> Int { lock.withLock { messages.filter { $0.0 == kind }.count } }
    func cameraGenerations() throws -> [UInt64] {
        try lock.withLock { try messages.filter { $0.0 == .camera }.map { try WireCodec.decodeCamera($0.1).generation } }
    }

    func send(kind: StreamKind, payload: Data) async throws {
        lock.withLock { messages.append((kind, payload)) }
    }
    func receive() async throws -> (StreamKind, Data) { throw CancellationError() }
    func close() {}
}
