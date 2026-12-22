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
