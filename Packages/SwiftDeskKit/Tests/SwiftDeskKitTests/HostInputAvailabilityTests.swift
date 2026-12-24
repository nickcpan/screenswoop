// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Network
import XCTest
@testable import SwiftDeskClient
@testable import SwiftDeskCore
@testable import SwiftDeskHostCore

final class HostInputAvailabilityTests: XCTestCase {
    func testDevicesAppearAndDisappearInConnectedSessionWithoutStartingCapture() async throws {
        let runtime = TestMicrophoneHost(microphoneEnabled: false)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Input devices", port: 0,
            runtime: runtime, policy: HostPolicy(allowMicrophone: true, allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let both = HostInputAvailability(microphone: true, camera: true)
        let available = expectation(description: "Host attached both devices")
        let unavailable = expectation(description: "Host removed both devices")
        client.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { availability in
            switch availability {
            case both: available.fulfill()
            case .init(): unavailable.fulfill()
            default: XCTFail("Unexpected availability: \(availability)")
            }
        })
        let initial = try await client.connect(host: "127.0.0.1", port: port)
        XCTAssertFalse(initial.hostCapabilities.camera)
        XCTAssertFalse(initial.hostCapabilities.microphone)
        let mic = TestMicrophone()
        let camera = TestCamera()
        do {
            try await client.startMicrophone(makeSource: { mic }) { _ in XCTFail("Unadvertised microphone failure") }
            XCTFail("Microphone became active before device availability")
        } catch MicrophoneRedirectionError.unavailable {}
        do {
            try await client.startCamera(makeSource: { camera }) { _ in XCTFail("Unadvertised camera failure") }
            XCTFail("Camera became active before device availability")
        } catch CameraCaptureError.unavailable {}

        runtime.setAvailability(both)
        await fulfillment(of: [available], timeout: 3)
        XCTAssertEqual(client.hostInputAvailability, both)
        XCTAssertFalse(mic.didStart)
        XCTAssertFalse(camera.didStart)
        let microphoneRevoked = expectation(description: "Microphone capture stopped when host device disappeared")
        let cameraRevoked = expectation(description: "Camera capture stopped when host device disappeared")
        try await client.startMicrophone(makeSource: { mic }) { error in
            XCTAssertEqual(error as? MicrophoneRedirectionError, .unavailable)
            microphoneRevoked.fulfill()
        }
        try await client.startCamera(makeSource: { camera }) { error in
            XCTAssertEqual(error as? CameraCaptureError, .unavailable)
            cameraRevoked.fulfill()
        }
        try await mic.sendTone()
        try camera.sendFrame()
        await fulfillment(of: [runtime.heard, runtime.camera.frame], timeout: 3)

        runtime.setAvailability(.init())
        await fulfillment(of: [unavailable, microphoneRevoked, cameraRevoked, runtime.flushed, runtime.camera.closed], timeout: 3)
        XCTAssertEqual(client.hostInputAvailability, .init())
        XCTAssertFalse(mic.isActive)
        XCTAssertFalse(camera.isActive)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testLivePolicyRevocationSurvivesImmediateReenableWithoutAffectingCamera() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Inputs", port: 0,
            runtime: runtime, policy: .init(allowMicrophone: true, allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let disabled = expectation(description: "Microphone withdrawn")
        let enabled = expectation(description: "Microphone available for a new grant")
        client.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { inputs in
            XCTAssertTrue(inputs.camera)
            (inputs.microphone ? enabled : disabled).fulfill()
        })
        _ = try await client.connect(host: "127.0.0.1", port: port)
        let originalSession = try XCTUnwrap(host.currentSessions().first)
        let mic = TestMicrophone()
        let camera = TestCamera()
        let stopped = expectation(description: "Microphone stopped")
        try await client.startMicrophone(makeSource: { mic }) { error in
            XCTAssertEqual(error as? MicrophoneRedirectionError, .unavailable)
            stopped.fulfill()
        }
        try await client.startCamera(makeSource: { camera }) { XCTFail("Camera interrupted: \($0)") }
        let delayedTone = try XCTUnwrap(mic.pcmCallback)
        host.updateInputPolicy(allowMicrophone: false, allowCamera: true)
        host.updateInputPolicy(allowMicrophone: true, allowCamera: true)
        await fulfillment(of: [disabled, enabled], timeout: 3, enforceOrder: true)
        await fulfillment(of: [stopped, runtime.flushed], timeout: 3)
        XCTAssertFalse(mic.isActive)
        XCTAssertTrue(camera.isActive)
        delayedTone([Float](repeating: 0.4, count: 1024))
        try camera.sendFrame()
        await fulfillment(of: [runtime.camera.frame], timeout: 3)
        XCTAssertEqual(runtime.packetCount, 0)
        XCTAssertEqual(host.currentSessions(), [originalSession])
        _ = try await client.ping()
        await client.disconnect()
    }

    func testLivePolicyAppliesToCurrentAndNewViewersWhenBothStartedOff() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Inputs", port: 0,
                                                      runtime: runtime))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let first = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "First"))
        let second = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Second"))
        let appeared = expectation(description: "Previously disabled devices appeared")
        let withdrawn = expectation(description: "Both viewers lost camera access")
        withdrawn.expectedFulfillmentCount = 2
        first.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { inputs in
            XCTAssertTrue(inputs.microphone)
            (inputs.camera ? appeared : withdrawn).fulfill()
        })
        second.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { inputs in
            XCTAssertEqual(inputs, .init(microphone: true))
            withdrawn.fulfill()
        })
        _ = try await first.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(first.hostInputAvailability, .init())
        host.updateInputPolicy(allowMicrophone: true, allowCamera: true)
        await fulfillment(of: [appeared], timeout: 3)
        let info = try await second.connect(host: "127.0.0.1", port: port)
        XCTAssertTrue(info.hostCapabilities.microphone)
        XCTAssertTrue(info.hostCapabilities.camera)
        runtime.camera.setReaders(false)
        let camera = TestCamera()
        let revoked = expectation(description: "Standby grant revoked")
        try await first.startCamera(makeSource: { camera }) { error in
            XCTAssertEqual(error as? CameraCaptureError, .unavailable)
            revoked.fulfill()
        }
        XCTAssertFalse(camera.didStart)
        host.updateInputPolicy(allowMicrophone: true, allowCamera: false)
        await fulfillment(of: [withdrawn, revoked, runtime.camera.closed], timeout: 3)
        runtime.camera.setReaders(true)
        XCTAssertFalse(camera.didStart)
        XCTAssertEqual(host.activeSessionCount, 2)
        XCTAssertTrue(host.currentSessions().allSatisfy { $0.capabilities.microphone && !$0.capabilities.camera })
        _ = try await first.ping()
        _ = try await second.ping()
        await first.disconnect()
        await second.disconnect()
    }

    func testQueuedCameraStartCannotOpenHardwareAfterRevocation() async throws {
        let runtime = TestMicrophoneHost(cameraEnabled: true)
        let stalled = expectation(description: "Sender handling microphone change")
        let release = DispatchSemaphore(value: 0)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Inputs", port: 0,
            runtime: runtime, policy: .init(allowMicrophone: true, allowCamera: true),
            onActiveSessionsChanged: { sessions in
                guard let caps = sessions.first?.capabilities, !caps.microphone, caps.camera else { return }
                stalled.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        _ = try await client.connect(host: "127.0.0.1", port: port)
        host.updateInputPolicy(allowMicrophone: false, allowCamera: true)
        await fulfillment(of: [stalled], timeout: 2)

        // Delay delivery of the camera's first ready reply behind a previous
        // update, then revoke the grant while that reply is still queued.
        let camera = TestCamera()
        let starting = Task {
            try await client.startCamera(makeSource: { camera }) { _ in }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !runtime.camera.isOpen, .now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(runtime.camera.isOpen)
        host.updateInputPolicy(allowMicrophone: false, allowCamera: false)
        XCTAssertFalse(runtime.camera.isOpen)
        release.signal()
        do {
            try await starting.value
            XCTFail("Retired camera grant became active")
        } catch CameraCaptureError.unavailable {}
        XCTAssertFalse(camera.didStart)
        _ = try await client.ping()
        await client.disconnect()
    }

    func testRevocationDoesNotWaitForSlowDeviceProbeOrAcceptItsStaleResult() async throws {
        let checking = expectation(description: "Device check began")
        let release = DispatchSemaphore(value: 0)
        let runtime = TestMicrophoneHost(cameraEnabled: true, beforeProbe: {
            checking.fulfill()
            _ = release.wait(timeout: .now() + 5)
        })
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Inputs", port: 0,
            runtime: runtime, policy: .init(allowMicrophone: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let client = SwiftDeskClient(configuration: .init(identity: DeviceIdentity(), clientName: "Viewer"))
        let revoked = expectation(description: "Withdrawal arrived while probe was still blocked")
        let stale = expectation(description: "Stale result advertised the devices again")
        stale.isInverted = true
        client.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { inputs in
            (inputs == .init() ? revoked : stale).fulfill()
        })
        _ = try await client.connect(host: "127.0.0.1", port: port)
        host.updateInputPolicy(allowMicrophone: true, allowCamera: true)
        await fulfillment(of: [checking], timeout: 2)
        host.updateInputPolicy(allowMicrophone: false, allowCamera: false)
        await fulfillment(of: [revoked], timeout: 2)
        release.signal()
        await fulfillment(of: [stale], timeout: 0.25)
        XCTAssertEqual(client.hostInputAvailability, .init())
        _ = try await client.ping()
        await client.disconnect()
    }

    func testPreRefreshPeerReceivesNoUnknownMessage() async throws {
        let runtime = TestMicrophoneHost(microphoneEnabled: false)
        let host = SwiftDeskHost(configuration: .init(identity: DeviceIdentity(), hostName: "Input devices", port: 0,
            runtime: runtime, policy: HostPolicy(allowMicrophone: true, allowCamera: true)))
        let port = try await host.start()
        defer { Task { await host.stop() } }
        let tunnel = try await QUICPeerTunnel.connect(to: .hostPort(
            host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port))
        ))
        defer { tunnel.close() }

        let identity = DeviceIdentity()
        let nonce = AuthHandshake.randomBytes(32)
        let hello = ClientHello(clientDeviceID: identity.deviceID, clientPublicKey: identity.publicKeyData,
                                clientName: "Pre-refresh viewer", clientNonce: nonce, preferences: .init())
        try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientHello(hello)))
        let (_, challengeData) = try await tunnel.receive()
        guard case .serverChallenge(let challenge) = try WireCodec.decodeControl(challengeData) else {
            return XCTFail("Expected challenge")
        }
        let response = try AuthHandshake.verifyChallengeAndRespond(
            challenge: challenge, clientIdentity: identity, clientNonce: nonce,
            expectedHostDeviceID: nil, password: "", channelBinding: tunnel.channelBinding
        )
        try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.clientAuthResponse(response)))
        let (_, resultData) = try await tunnel.receive()
        guard case .serverAuthResult(let result) = try WireCodec.decodeControl(resultData) else {
            return XCTFail("Expected authorization result")
        }
        XCTAssertTrue(result.accepted)
        XCTAssertNil(result.negotiated.supportsHostInputAvailability)
        runtime.setAvailability(.init(microphone: true, camera: true))

        // CameraStart was already understood by this peer. A ready response
        // proves the host has refreshed availability, even for this peer.
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        for generation in UInt64(1)...40 {
            guard ContinuousClock.now < deadline else { break }
            try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.cameraStart(generation: generation)))
            while true {
                let (kind, data) = try await tunnel.receive()
                guard kind == .control else { continue }
                switch try WireCodec.decodeControl(data) {
                case .hostInputAvailability:
                    return XCTFail("Sent an unknown availability message to a pre-refresh peer")
                case .cameraStatus(let responseGeneration, let status) where responseGeneration == generation:
                    if case .ready = status { return }
                default: continue
                }
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Host did not refresh camera availability for a pre-refresh peer")
    }
}
