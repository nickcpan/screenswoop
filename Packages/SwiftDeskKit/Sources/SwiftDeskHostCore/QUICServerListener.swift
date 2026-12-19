// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import Network
import Security
import SwiftDeskCore

extension QUICParametersFactory {
    public static func serverParameters(identity: EphemeralTLSIdentity) -> NWParameters {
        let quicOptions = makeOptions()

        let securityOptions = quicOptions.securityProtocolOptions
        if let secIdentity = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(securityOptions, secIdentity)
        }

        let params = NWParameters(quic: quicOptions)
        params.serviceClass = .interactiveVideo
        return params
    }
}

/// Listens for incoming QUIC sessions and optionally advertises via Bonjour on the LAN.
public final class QUICServerListener: @unchecked Sendable {
    public let listener: NWListener
    public let tlsIdentity: EphemeralTLSIdentity
    public let queue: DispatchQueue

    public var port: UInt16? {
        listener.port?.rawValue
    }

    public init(
        port: UInt16 = 0,
        bonjourName: String? = nil,
        bonjourTXT: [String: String] = [:],
        tlsIdentity: EphemeralTLSIdentity,
        queue: DispatchQueue = DispatchQueue(label: "com.swiftdesk.quic.server")
    ) throws {
        self.tlsIdentity = tlsIdentity
        self.queue = queue
        let params = QUICParametersFactory.serverParameters(identity: tlsIdentity)
        if port == 0 {
            self.listener = try NWListener(using: params)
        } else {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw QUICTransportError.failedToStartListener("Invalid port \(port).")
            }
            self.listener = try NWListener(using: params, on: nwPort)
        }

        if let bonjourName {
            let txtRecord = NWTXTRecord(bonjourTXT)
            listener.service = NWListener.Service(
                name: bonjourName,
                type: SwiftDeskProtocol.bonjourServiceType,
                txtRecord: txtRecord
            )
        }
    }

    public func start(
        onTunnel: @escaping @Sendable (QUICPeerTunnel) -> Void
    ) async throws -> UInt16 {
        let certHash = tlsIdentity.certificateSHA256
        let queue = self.queue

        listener.newConnectionHandler = { connection in
            Task {
                do {
                    try await QUICPeerTunnel.waitUntilReady(connection, queue: queue, timeoutSeconds: 8.0)
                    let tunnel = QUICPeerTunnel(connection: connection, queue: queue, channelBinding: certHash)
                    onTunnel(tunnel)
                } catch {
                    connection.cancel()
                }
            }
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet() {
                        continuation.resume(returning: ())
                    }
                case .failed(let err):
                    if resumed.trySet() {
                        continuation.resume(throwing: QUICTransportError.failedToStartListener(err.localizedDescription))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        continuation.resume(throwing: StreamIOError.closed)
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        guard let boundPort = listener.port?.rawValue else {
            throw QUICTransportError.failedToStartListener("Listener ready without an assigned port.")
        }
        return boundPort
    }

    public func stop() {
        listener.cancel()
    }
}
