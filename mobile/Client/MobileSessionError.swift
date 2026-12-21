// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

/// Keep diagnostics in their original form for retry decisions, regardless of the app language.
struct MobileSessionError: Equatable {
    let diagnostic: String
    let message: String

    init(_ diagnostic: String) {
        self.diagnostic = diagnostic
        message = Self.presentation(for: diagnostic) ?? diagnostic
    }

    init(_ error: Error) {
        diagnostic = error.localizedDescription
        message = Self.presentation(for: error) ?? Self.presentation(for: diagnostic) ?? diagnostic
    }

    var suggestsForceRelay: Bool {
        let reason = diagnostic.lowercased()
        let nonTransportMarkers = [
            "password", "offline", "does not exist", "key mismatch", "license",
            "screen recording", "verification", "denied", "rejected",
        ]
        return !nonTransportMarkers.contains(where: { reason.contains($0) })
            && [
                "closed the connection", "timed out", "stopped responding", "handshake",
                "couldn’t reach", "couldn't reach",
            ].contains(where: { reason.contains($0) })
    }

    private static func presentation(for error: Error) -> String? {
        switch error {
        case let error as AuthHandshakeError:
            switch error {
            case .unsupportedProtocolVersion(let version):
                return String(localized: "Unsupported ScreenSwoop protocol version \(String(version)).")
            case .invalidHostIdentity:
                return String(localized: "Host cryptographic signature failed verification.")
            case .unexpectedHostDeviceID(let expected, let actual):
                return String(localized: "Host identity mismatch (expected \(expected), got \(actual)).")
            case .invalidClientSignature:
                return String(localized: "Client cryptographic signature failed verification.")
            case .invalidNonceLength:
                return String(localized: "Authentication nonce must be 32 bytes.")
            case .authenticationRejected(let reason):
                return presentation(for: reason)
            }
        case let error as RelayTransportError:
            switch error {
            case .invalidRelayURL(let address):
                return String(localized: "Invalid relay address: \(address)")
            case .registrationRejected(let reason):
                return String(localized: "Relay registration rejected: \(reason)")
            case .hostOffline:
                return String(localized: "The remote Mac is currently offline on the relay server.")
            case .unauthorized:
                return String(localized: "Relay server rejected the access token.")
            case .handshakeFailed(let reason):
                let detail = knownMessage(for: reason) ?? reason
                return String(localized: "End-to-end encrypted relay handshake failed: \(detail)")
            case .protocolError(let reason):
                // Direct connections also use this error to carry a host disconnect reason.
                return presentation(for: reason) ?? String(localized: "Relay protocol error: \(reason)")
            case .closed:
                return String(localized: "Relay tunnel closed.")
            }
        case let error as QUICTransportError:
            switch error {
            case .failedToStartListener(let reason):
                return String(localized: "QUIC listener failed: \(reason)")
            case .connectionFailed(let reason):
                if let detail = detail(in: reason, prefix: "Timed out waiting for QUIC connection (", suffix: ").") {
                    return String(localized: "Timed out waiting for QUIC connection (\(detail)).")
                }
                return String(localized: "QUIC connection failed: \(reason)")
            case .missingPeerCertificate:
                return String(localized: "Peer TLS certificate fingerprint was not captured during handshake.")
            case .timeout:
                return String(localized: "Timed out waiting for QUIC connection.")
            }
        case let error as StreamIOError:
            switch error {
            case .closed:
                return String(localized: "QUIC stream closed.")
            case .networkError(let cause):
                return String(localized: "Network stream error: \(cause.localizedDescription)")
            case .frameTooLarge(let size, let limit):
                return String(localized: "Received frame of \(String(size)) bytes exceeds limit of \(String(limit)) bytes.")
            case .invalidStreamKind(let kind):
                return String(localized: "Unknown QUIC stream kind tag: \(String(kind)).")
            }
        case let error as WireProtocolError:
            switch error {
            case .frameTooLarge(let size):
                return String(localized: "The received frame is too large (\(String(size)) bytes).")
            case .invalidCodec(let codec):
                return String(localized: "Unknown media codec: \(String(codec)).")
            case .truncatedHeader, .malformedPayload:
                return String(localized: "The remote Mac sent an invalid or incomplete packet.")
            }
        default:
            return nil
        }
    }

    private static func presentation(for diagnostic: String) -> String? {
        if let reason = detail(in: diagnostic, prefix: "Host capture error: ") {
            let message = knownMessage(for: reason) ?? reason
            return String(localized: "Host capture error: \(message)")
        }
        if let reason = detail(in: diagnostic, prefix: "Host video error: ") {
            let message = knownMessage(for: reason) ?? reason
            return String(localized: "Host video error: \(message)")
        }
        return knownMessage(for: diagnostic)
    }

    private static func knownMessage(for diagnostic: String) -> String? {
        switch diagnostic {
        case "Couldn’t load the saved password. Enter the connection password.":
            return String(localized: "Couldn’t load the saved password. Enter the connection password.")
        case "Configure your ScreenSwoop Relay server in Settings to connect by Device ID.":
            return String(localized: "Configure your ScreenSwoop Relay server in Settings to connect by Device ID.")
        case "Unable to resolve Mac address.":
            return String(localized: "Unable to resolve Mac address.")
        case "The connection ended.":
            return String(localized: "The connection ended.")
        case "Timed out waiting for the remote screen. Please reconnect.":
            return String(localized: "Timed out waiting for the remote screen. Please reconnect.")
        case "Incorrect connection password.":
            return String(localized: "The password was rejected. Enter the current password from the host.")
        case "Client cryptographic signature failed verification.":
            return presentation(for: AuthHandshakeError.invalidClientSignature)
        case "Host password is not configured.":
            return String(localized: "Host password is not configured.")
        case "Authentication rejected by host.":
            return String(localized: "Authentication rejected by host.")
        case "Unexpected handshake response from host.", "Expected ClientHello.", "Expected ClientAuthResponse.":
            return String(localized: "Unexpected handshake response from host.")
        case "Timed out waiting for the video encoder.":
            return String(localized: "Timed out waiting for the video encoder.")
        case "target host is offline":
            return String(localized: "The remote Mac is currently offline on the relay server.")
        case "timed out waiting for host":
            return String(localized: "The relay server timed out waiting for the Mac.")
        case "host control link lost":
            return String(localized: "The relay server lost its connection to the Mac.")
        case "unauthorized relay token":
            return String(localized: "Relay server rejected the access token.")
        case "Unexpected relay readiness response.":
            return String(localized: "Unexpected response from the relay server.")
        case "Unknown multiplexed stream kind in E2EE frame.":
            return String(localized: "The remote Mac sent an invalid or incomplete packet.")
        case "Relay rejected tunnel.":
            return String(localized: "The relay server refused the connection.")
        case "Peer did not send a valid 32-byte X25519 key.":
            return String(localized: "The remote Mac sent an invalid key.")
        case "Screen Recording permission is required to share this Mac's screen.":
            return String(localized: "Screen Recording permission is required to share this Mac’s screen.")
        case "No active display is available for capture.":
            return String(localized: "No active display is available for capture.")
        case "Could not resume capture on a physical display. Reconnect to the Mac.":
            return String(localized: "Could not resume capture on a physical display. Reconnect to the Mac.")
        case "Disconnected by host":
            return String(localized: "Disconnected by host")
        case "Adaptive virtual displays are not supported by this host.":
            return String(localized: "Peer does not support adaptive displays")
        case "macOS CGVirtualDisplay runtime API is not available on this system.":
            return String(localized: "macOS CGVirtualDisplay runtime API is not available on this system.")
        case "Failed to instantiate macOS virtual display.":
            return String(localized: "Failed to instantiate macOS virtual display.")
        case "macOS rejected the requested virtual display resolution.":
            return String(localized: "macOS rejected the requested virtual display resolution.")
        default:
            return nil
        }
    }

    private static func detail(in message: String, prefix: String, suffix: String = "") -> String? {
        guard message.hasPrefix(prefix), suffix.isEmpty || message.hasSuffix(suffix) else { return nil }
        return String(message.dropFirst(prefix.count).dropLast(suffix.count))
    }
}
