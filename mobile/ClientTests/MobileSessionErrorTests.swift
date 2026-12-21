// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import SwiftDeskCore
@testable import ScreenSwoop

final class MobileSessionErrorTests: XCTestCase {
    func testRelaySuggestionUsesOriginalFailureReason() {
        let timeout = "Timed out waiting for the remote screen. Please reconnect."
        let failure = MobileSessionError(timeout)

        XCTAssertEqual(failure.diagnostic, timeout)
        XCTAssertTrue(failure.suggestsForceRelay)
        XCTAssertFalse(MobileSessionError("The password handshake timed out.").suggestsForceRelay)
        XCTAssertFalse(MobileSessionError("Relay reported host offline during handshake.").suggestsForceRelay)
    }

    func testUnknownHostMessageIsPreserved() {
        let reason = "Unexpected response from the host: 7%"
        let failure = MobileSessionError(reason)

        XCTAssertEqual(failure.diagnostic, reason)
        XCTAssertEqual(failure.message, reason)
    }

    func testHostDisconnectReasonIsLocalizedWithoutChangingItsDiagnostic() {
        let error = RelayTransportError.protocolError("Host capture error: No active display is available for capture.")
        let reason = String(localized: "No active display is available for capture.")
        let failure = MobileSessionError(error)
        XCTAssertEqual(failure.diagnostic, error.localizedDescription)
        XCTAssertEqual(failure.message, String(localized: "Host capture error: \(reason)"))
    }

    func testNetworkDetailsRemainVerbatimInTranslatedMessage() {
        let detail = "mac-mini.local (42%)"
        let failure = MobileSessionError(QUICTransportError.connectionFailed("Timed out waiting for QUIC connection (\(detail))."))
        XCTAssertEqual(failure.message, String(localized: "Timed out waiting for QUIC connection (\(detail))."))
        XCTAssertTrue(failure.suggestsForceRelay)
    }

    func testRelayPairingFailuresKeepTheirOriginalDiagnostics() {
        let cases = [
            ("timed out waiting for host", String(localized: "The relay server timed out waiting for the Mac.")),
            ("host control link lost", String(localized: "The relay server lost its connection to the Mac.")),
        ]
        for (reason, expected) in cases {
            let error = RelayTransportError.protocolError(reason)
            let failure = MobileSessionError(error)
            XCTAssertEqual(failure.diagnostic, error.localizedDescription)
            XCTAssertEqual(failure.message, expected)
        }
    }

    func testRelayReadinessAndInvalidPeerDataHaveDifferentMessages() {
        let relay = RelayTransportError.protocolError("Unexpected relay readiness response.")
        let peer = RelayTransportError.protocolError("Unknown multiplexed stream kind in E2EE frame.")
        XCTAssertEqual(MobileSessionError(relay).message, String(localized: "Unexpected response from the relay server."))
        XCTAssertEqual(MobileSessionError(peer).message, String(localized: "The remote Mac sent an invalid or incomplete packet."))
    }

    func testFailedDisplayRollbackShowsRecoveryInstructions() {
        let failure = MobileSessionError("Could not resume capture on a physical display. Reconnect to the Mac.")
        XCTAssertEqual(failure.message, String(localized: "Could not resume capture on a physical display. Reconnect to the Mac."))
    }

    func testSignatureRejectionSentByHostMatchesLocalError() {
        let original = AuthHandshakeError.invalidClientSignature
        let rejection = AuthHandshakeError.authenticationRejected(original.localizedDescription)
        XCTAssertEqual(MobileSessionError(rejection).message, MobileSessionError(original).message)
    }
}
