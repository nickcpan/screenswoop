import AppKit
import ScreenSwoopCommon
import Combine

struct SavedHost: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var hostname: String = ""
    var favorite = false
    var forceRelay = false
    var lastConnected: Date?

    var displayName: String {
        if !name.isEmpty { return name }
        if !hostname.isEmpty { return hostname }
        return id
    }
}

/// Only device metadata lives here. Connection passwords are stored in macOS Keychain via `ConnectionCredential`.
@MainActor
public final class SavedHosts: ObservableObject {
    @Published private(set) var hosts: [SavedHost]
    private let preferences: ClientPreferences?
    private static let storageKey = "savedHosts.v1"

    private let directory: URL?
    private var activationObserver: AnyCancellable?

    convenience init(defaults: UserDefaults = .standard) {
        self.init(preferences: ClientPreferences(local: defaults), directory: nil)
    }

    init(preferences: ClientPreferences, directory: URL?) {
        self.preferences = preferences
        self.directory = directory
        hosts = Self.read(preferences.defaults)
        if directory != nil {
            activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .sink { [weak self] _ in self?.refresh() }
        }
    }

    init(preview hosts: [SavedHost]) {
        preferences = nil
        directory = nil
        self.hosts = hosts
    }

    private static func read(_ defaults: UserDefaults) -> [SavedHost] {
        defaults.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode([SavedHost].self, from: $0) } ?? []
    }

    private func refresh() {
        guard let preferences, preferences.synchronize() else { return }
        let current = Self.read(preferences.defaults)
        if current != hosts { hosts = current }
    }

    nonisolated static func normalize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let unspaced = trimmed.filter { !$0.isWhitespace }
        return !unspaced.isEmpty && unspaced.allSatisfy(\.isNumber) ? unspaced : trimmed
    }

    func host(for id: String) -> SavedHost? {
        hosts.first { $0.id == Self.normalize(id) }
    }

    func matching(_ query: String, favoritesOnly: Bool = false) -> [SavedHost] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return hosts.filter {
            (!favoritesOnly || $0.favorite) && (query.isEmpty
                || $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.hostname.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query))
        }.sorted {
            if $0.favorite != $1.favorite { return $0.favorite }
            if $0.lastConnected != $1.lastConnected {
                return ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast)
            }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func save(id: String, name: String, forceRelay: Bool, favorite: Bool = false) {
        update { hosts in
            let id = Self.normalize(id)
            guard !id.isEmpty else { return }
            if let index = hosts.firstIndex(where: { $0.id == id }) {
                hosts[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                hosts[index].forceRelay = forceRelay
                hosts[index].favorite = favorite
            } else {
                hosts.append(SavedHost(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                       favorite: favorite, forceRelay: forceRelay))
            }
        }
    }

    func recordConnection(id: String, hostname: String, forceRelay: Bool, at date: Date = Date()) {
        update { hosts in
            let id = Self.normalize(id)
            guard !id.isEmpty else { return }
            if let index = hosts.firstIndex(where: { $0.id == id }) {
                if !hostname.isEmpty { hosts[index].hostname = hostname }
                hosts[index].lastConnected = date
                hosts[index].forceRelay = forceRelay
            } else {
                hosts.append(SavedHost(id: id, name: "", hostname: hostname,
                                       forceRelay: forceRelay, lastConnected: date))
            }
        }
    }

    func toggleFavorite(_ host: SavedHost) {
        update { hosts in
            guard let index = hosts.firstIndex(where: { $0.id == host.id }) else { return }
            hosts[index].favorite.toggle()
        }
    }

    func remove(_ host: SavedHost) {
        update { hosts in
            hosts.removeAll { $0.id == host.id }
        }
    }

    // A second edition may still be open when switching installations. Merge each
    // edit into the latest list under the same lock used by the other writer.
    private func update(_ edit: (inout [SavedHost]) -> Void) {
        guard let preferences else { edit(&hosts); return }
        let lock = directory.flatMap { SharedDirectoryLock(directory: $0) }
        defer { lock?.release() }
        if directory != nil {
            guard lock != nil, preferences.synchronize() else { return }
        }
        var next = Self.read(preferences.defaults)
        edit(&next)
        guard let data = try? JSONEncoder().encode(next) else { return }
        preferences.defaults.set(data, forKey: Self.storageKey)
        if lock != nil && !preferences.synchronize() { return }
        hosts = next
    }
}
