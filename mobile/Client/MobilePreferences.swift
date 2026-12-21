import Combine
import CoreGraphics
import Foundation
import Network
import SwiftDeskCore
import SwiftUI
import UIKit

enum MobileTargetKind: Equatable {
    case empty
    case directIP
    case hostname
    case peerID

    static func classify(_ raw: String) -> MobileTargetKind {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        if looksLikeDeviceID(trimmed) { return .peerID }
        switch directHostAndPort(trimmed).host {
        case .ipv4, .ipv6: return .directIP
        default: return .hostname
        }
    }

    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return looksLikeDeviceID(trimmed) ? normalizeDeviceID(trimmed) : trimmed
    }

    static func directHostAndPort(_ address: String) -> (host: NWEndpoint.Host, port: NWEndpoint.Port) {
        if address.hasPrefix("["), let closing = address.firstIndex(of: "]") {
            let host = String(address[address.index(after: address.startIndex)..<closing])
            let suffix = address[address.index(after: closing)...]
            if suffix.isEmpty {
                return (NWEndpoint.Host(host), NWEndpoint.Port(rawValue: SwiftDeskProtocol.defaultPort)!)
            }
            if suffix.hasPrefix(":"), let port = UInt16(suffix.dropFirst()), port > 0 {
                return (NWEndpoint.Host(host), NWEndpoint.Port(rawValue: port)!)
            }
        }
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, let portValue = UInt16(parts[1]), portValue > 0 {
            return (NWEndpoint.Host(String(parts[0])), NWEndpoint.Port(rawValue: portValue)!)
        }
        return (NWEndpoint.Host(address), NWEndpoint.Port(rawValue: SwiftDeskProtocol.defaultPort)!)
    }

    var label: LocalizedStringKey {
        switch self {
        case .empty: ""
        case .directIP: "Direct IP"
        case .hostname: "Hostname"
        case .peerID: "Device ID"
        }
    }
}

enum MobileAdaptiveResolution: String, CaseIterable, Codable, Identifiable {
    case largerText = "low"
    case largeText
    case standard = "balanced"
    case smallText
    case moreSpace = "high"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .largerText: String(localized: "Larger Text")
        case .largeText: String(localized: "Large Text")
        case .standard: String(localized: "Standard")
        case .smallText: String(localized: "Small Text")
        case .moreSpace: String(localized: "More Space")
        }
    }

    var shortLabel: String {
        switch self {
        case .largerText: "1024p"
        case .largeText: "1280p"
        case .standard: "1440p"
        case .smallText: "1920p"
        case .moreSpace: String(localized: "Native")
        }
    }

    var previewFontSize: CGFloat {
        switch self {
        case .largerText: 22
        case .largeText: 19
        case .standard: 16
        case .smallText: 13
        case .moreSpace: 11
        }
    }

    private var longestSide: CGFloat {
        switch self {
        case .largerText: 1024
        case .largeText: 1280
        case .standard: 1440
        case .smallText: 1920
        case .moreSpace: 2560
        }
    }

    func viewportSize(for viewport: CGSize, displayScale: CGFloat) -> CGSize? {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 1, viewport.height > 1 else { return nil }
        let longest = max(viewport.width, viewport.height)
        let target: CGFloat
        if self == .moreSpace {
            target = min(3840, max(longestSide, longest * displayScale))
        } else {
            target = min(longestSide, longest * max(1, displayScale))
        }
        let scale = target / longest
        guard scale > 0 else { return nil }
        let width = max(640, (viewport.width * scale / 2).rounded() * 2)
        let height = max(480, (viewport.height * scale / 2).rounded() * 2)
        return CGSize(width: width, height: height)
    }
}

enum MobileInputMode: String, CaseIterable, Codable, Identifiable {
    case touch
    case trackpad

    var id: String { rawValue }

    var title: String {
        switch self {
        case .touch: String(localized: "Touch")
        case .trackpad: String(localized: "Mouse")
        }
    }

    var icon: String {
        switch self {
        case .touch: "hand.tap"
        case .trackpad: "computermouse.fill"
        }
    }

    var summary: String {
        switch self {
        case .touch: String(localized: "Tap directly on screen to click")
        case .trackpad: String(localized: "Slide to move cursor · Tap to click · 2-finger tap right-click")
        }
    }
}

enum MobileImageQuality: Int32, CaseIterable, Codable, Identifiable {
    case best = 1
    case balanced = 0
    case low = 2

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .best: String(localized: "Best")
        case .balanced: String(localized: "Balanced")
        case .low: String(localized: "Data Saver")
        }
    }

    var subtitle: String {
        switch self {
        case .best: String(localized: "Sharpest text & UI")
        case .balanced: String(localized: "Smooth & crisp")
        case .low: String(localized: "Lower bandwidth")
        }
    }
}

enum MobileHiDPIMode: Int32, CaseIterable, Codable, Identifiable {
    case auto = 0
    case on = 1
    case off = 2

    var id: Int32 { rawValue }

    var title: String {
        switch self {
        case .auto: String(localized: "Auto")
        case .on: String(localized: "On")
        case .off: String(localized: "Off")
        }
    }
}

struct MobileServerConfig: Codable, Equatable {
    var useCustomServer = false
    var rendezvousServer = ""
    var relayServer = ""
    var publicKey = ""

    var effectiveRendezvousServer: String {
        useCustomServer ? rendezvousServer.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    var effectiveRelayServer: String {
        guard useCustomServer else { return "" }
        let r = relayServer.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.isEmpty ? rendezvousServer.trimmingCharacters(in: .whitespacesAndNewlines) : r
    }

    var effectivePublicKey: String {
        useCustomServer ? publicKey.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    var relayConfiguration: RelayServerConfiguration? {
        guard useCustomServer,
              let configuration = RelayServerConfiguration(
                userInput: effectiveRelayServer,
                authToken: effectivePublicKey
              ),
              let host = configuration.baseURL.host, !host.isEmpty else { return nil }
        return configuration
    }

    var keyIsValid: Bool {
        true
    }

    var badgeSummary: String {
        if let host = relayConfiguration?.baseURL.host {
            return String(localized: "Relay · \(host)")
        }
        return String(localized: "Direct connection")
    }
}

struct MobileSavedHost: Codable, Equatable, Identifiable {
    var id: String
    var name: String = ""
    var hostname: String = ""
    var favorite: Bool = false
    var forceRelay: Bool = false
    var lastConnected: Date?

    var kind: MobileTargetKind { MobileTargetKind.classify(id) }

    var displayName: String {
        if !name.isEmpty { return name }
        if !hostname.isEmpty { return hostname }
        return subtitleAddress
    }

    var subtitleAddress: String {
        MobileTargetKind.normalize(id)
    }
}

@MainActor
final class MobilePreferences: ObservableObject {
    @Published var lanDiscoveryEnabled: Bool { didSet { defaults.set(lanDiscoveryEnabled, forKey: Keys.lanDiscovery) } }
    @Published var server: MobileServerConfig { didSet { persistServer() } }
    @Published var adaptiveResolution: MobileAdaptiveResolution { didSet { defaults.set(adaptiveResolution.rawValue, forKey: Keys.adaptiveResolution) } }
    @Published var hiDPIMode: MobileHiDPIMode { didSet { defaults.set(Int(hiDPIMode.rawValue), forKey: Keys.hiDPIMode) } }
    /// 0 means Auto (matches device screen max refresh rate, capped at 120 fps).
    @Published var targetFPS: Int32 { didSet { defaults.set(Int(targetFPS), forKey: Keys.targetFPS) } }
    @Published var imageQuality: MobileImageQuality { didSet { defaults.set(Int(imageQuality.rawValue), forKey: Keys.imageQuality) } }
    @Published var defaultAudioEnabled: Bool { didSet { defaults.set(defaultAudioEnabled, forKey: Keys.defaultAudioEnabled) } }
    @Published var autoFitOnConnect: Bool { didSet { defaults.set(autoFitOnConnect, forKey: Keys.autoFitOnConnect) } }
    @Published var inputMode: MobileInputMode { didSet { defaults.set(inputMode.rawValue, forKey: Keys.inputMode) } }
    @Published var cursorSpeed: Double { didSet { defaults.set(cursorSpeed, forKey: Keys.cursorSpeed) } }
    @Published var rememberHosts: Bool { didSet { defaults.set(rememberHosts, forKey: Keys.rememberHosts) } }
    @Published private(set) var hosts: [MobileSavedHost]

    private let defaults: UserDefaults

    private enum Keys {
        static let lanDiscovery = "mobile.network.lanDiscovery"
        static let server = "mobile.serverConfig.v1"
        static let adaptiveResolution = "mobile.adaptiveResolution.v1"
        static let hiDPIMode = "mobile.hiDPIMode.v1"
        static let targetFPS = "mobile.targetFPS.v1"
        static let imageQuality = "mobile.imageQuality.v1"
        static let defaultAudioEnabled = "mobile.defaultAudioEnabled.v1"
        static let autoFitOnConnect = "mobile.autoFitOnConnect.v1"
        static let inputMode = "mobile.inputMode.v1"
        static let cursorSpeed = "mobile.cursorSpeed.v1"
        static let rememberHosts = "mobile.rememberHosts.v1"
        static let savedHosts = "mobile.savedHosts.v1"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lanDiscoveryEnabled = defaults.bool(forKey: Keys.lanDiscovery)
        if let data = defaults.data(forKey: Keys.server),
           let decoded = try? JSONDecoder().decode(MobileServerConfig.self, from: data) {
            server = decoded
        } else {
            server = MobileServerConfig()
        }
        adaptiveResolution = defaults.string(forKey: Keys.adaptiveResolution)
            .flatMap(MobileAdaptiveResolution.init(rawValue:)) ?? .standard
        hiDPIMode = (defaults.object(forKey: Keys.hiDPIMode) as? Int)
            .flatMap { MobileHiDPIMode(rawValue: Int32($0)) } ?? .auto
        targetFPS = Int32(defaults.object(forKey: Keys.targetFPS) as? Int ?? 0)
        imageQuality = (defaults.object(forKey: Keys.imageQuality) as? Int)
            .flatMap { MobileImageQuality(rawValue: Int32($0)) } ?? .balanced
        defaultAudioEnabled = defaults.object(forKey: Keys.defaultAudioEnabled) as? Bool ?? true
        autoFitOnConnect = defaults.object(forKey: Keys.autoFitOnConnect) as? Bool ?? true
        inputMode = defaults.string(forKey: Keys.inputMode)
            .flatMap(MobileInputMode.init(rawValue:)) ?? .touch
        let storedSpeed = defaults.object(forKey: Keys.cursorSpeed) as? Double ?? 1.25
        cursorSpeed = min(2.5, max(0.5, storedSpeed))
        rememberHosts = defaults.object(forKey: Keys.rememberHosts) as? Bool ?? true

        hosts = defaults.data(forKey: Keys.savedHosts)
            .flatMap { try? JSONDecoder().decode([MobileSavedHost].self, from: $0) } ?? []
    }

    private var automaticFPS: Int {
        min(120, max(60, UIScreen.main.maximumFramesPerSecond))
    }

    var effectiveFPS: Int32 {
        targetFPS > 0 ? min(120, targetFPS) : Int32(automaticFPS)
    }

    var autoFPSLabel: String {
        String(localized: "Auto (\(automaticFPS) fps)")
    }

    static let frameRates: [Int32] = [120, 60, 30, 15]

    static func frameRateLabel(_ fps: Int) -> String {
        String(localized: "\(fps) fps")
    }

    var cursorSpeedLabel: String {
        cursorSpeed.formatted(.number.precision(.fractionLength(2))) + "×"
    }

    var streamSummary: String {
        let fpsLabel = Self.frameRateLabel(Int(effectiveFPS))
        return "\(fpsLabel) · \(imageQuality.title) · \(adaptiveResolution.shortLabel)"
    }

    func host(for rawAddress: String) -> MobileSavedHost? {
        let key = MobileTargetKind.normalize(rawAddress)
        return hosts.first { MobileTargetKind.normalize($0.id).caseInsensitiveCompare(key) == .orderedSame }
    }

    func matchingHosts(query: String, favoritesOnly: Bool = false) -> [MobileSavedHost] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return hosts.filter { host in
            (!favoritesOnly || host.favorite) && (q.isEmpty
                || host.displayName.localizedCaseInsensitiveContains(q)
                || host.hostname.localizedCaseInsensitiveContains(q)
                || host.id.localizedCaseInsensitiveContains(q))
        }.sorted { lhs, rhs in
            if lhs.favorite != rhs.favorite { return lhs.favorite }
            if lhs.lastConnected != rhs.lastConnected {
                return (lhs.lastConnected ?? .distantPast) > (rhs.lastConnected ?? .distantPast)
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    func recordConnection(address: String, hostname: String, forceRelay: Bool) {
        let key = MobileTargetKind.normalize(address)
        guard !key.isEmpty else { return }
        if let index = hosts.firstIndex(where: { MobileTargetKind.normalize($0.id).caseInsensitiveCompare(key) == .orderedSame }) {
            if !hostname.isEmpty { hosts[index].hostname = hostname }
            hosts[index].forceRelay = forceRelay
            hosts[index].lastConnected = Date()
        } else if rememberHosts {
            hosts.append(MobileSavedHost(id: key, hostname: hostname, forceRelay: forceRelay, lastConnected: Date()))
        }
        persistHosts()
    }

    func toggleFavorite(_ host: MobileSavedHost) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].favorite.toggle()
        persistHosts()
    }

    func rename(_ host: MobileSavedHost, to newName: String) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        persistHosts()
    }

    func toggleForceRelay(_ host: MobileSavedHost) {
        guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
        hosts[index].forceRelay.toggle()
        persistHosts()
    }

    func remove(_ host: MobileSavedHost) {
        hosts.removeAll { $0.id == host.id }
        persistHosts()
    }

    private func persistServer() {
        if let data = try? JSONEncoder().encode(server) {
            defaults.set(data, forKey: Keys.server)
        }
    }

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Keys.savedHosts)
        }
    }
}

struct MobileAdaptiveResolutionPicker: View {
    @Binding var selection: MobileAdaptiveResolution

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(MobileAdaptiveResolution.allCases) { option in
                    let selected = option == selection
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { selection = option }
                    } label: {
                        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                        VStack(spacing: 2) {
                            Capsule()
                                .fill(Color.secondary.opacity(0.35))
                                .frame(width: 14, height: 2)
                                .padding(.top, 6)
                            Text(verbatim: "Aa")
                                .font(.system(size: option.previewFontSize, weight: .semibold, design: .rounded))
                                .foregroundStyle(selected ? MobileTheme.accent : .secondary)
                                .frame(maxHeight: .infinity)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(selected ? MobileTheme.selection : MobileTheme.fieldFill, in: shape)
                        .overlay {
                            shape.strokeBorder(selected ? MobileTheme.accent : MobileTheme.cardBorder, lineWidth: selected ? 1.8 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.title)
                }
            }
            HStack {
                Text("Larger Text")
                Spacer()
                Text(selection.title)
                    .foregroundStyle(.primary)
                    .fontWeight(.medium)
                Spacer()
                Text("More Space")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }
}
