import SwiftDeskCore

/// The form and session must agree on whether an address requires a relay.
enum ConnectionTarget: Equatable {
    case direct
    case nearby(DiscoveredHost)
    case deviceID

    init(_ address: String, forceRelay: Bool, discoveredHosts: [DiscoveredHost]) {
        let peer = SavedHosts.normalize(address)
        guard looksLikeDeviceID(peer) else {
            self = .direct
            return
        }
        let id = normalizeDeviceID(peer)
        if !forceRelay, let host = discoveredHosts.first(where: { normalizeDeviceID($0.deviceID) == id }) {
            self = .nearby(host)
        } else {
            self = .deviceID
        }
    }

    var label: String {
        switch self {
        case .direct: "Direct IP Access"
        case .nearby: "Local network"
        case .deviceID: "Device ID"
        }
    }
}
