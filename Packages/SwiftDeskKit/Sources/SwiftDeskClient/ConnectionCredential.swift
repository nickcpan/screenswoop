import Foundation
import SwiftDeskCore
import Security

/// Stores a remembered connection password alongside the verified host identity
/// so reconnects to reassigned network addresses never replay credentials to a different Mac.
public struct ConnectionCredential: Codable, Equatable, Sendable {
    public let password: String
    public let hostDeviceID: String

    public init(password: String, hostDeviceID: String) {
        self.password = password
        self.hostDeviceID = hostDeviceID
    }

    public static func normalizedAccount(for peer: String) -> String {
        let trimmed = peer.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = trimmed.filter { !$0.isWhitespace }
        if looksLikeDeviceID(compact) { return normalizeDeviceID(compact) }
        return !compact.isEmpty && compact.allSatisfy(\.isNumber) ? compact : trimmed
    }

    private static func query(for peer: String, service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: normalizedAccount(for: peer)
        ]
    }

    /// One metadata-only query for the saved Mac list, independent of the number of rows.
    public static func savedAccounts(service: String) throws -> Set<String> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let items = result as? [[String: Any]] else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return Set(items.compactMap { $0[kSecAttrAccount as String] as? String })
    }

    /// Check for an item without requesting the secret or putting it into a text field.
    public static func exists(for peer: String, service: String) throws -> Bool {
        let account = normalizedAccount(for: peer)
        guard !account.isEmpty else { return false }
        var query = query(for: account, service: service)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return false }
        try check(status)
        return true
    }

    public static func load(for peer: String, service: String) throws -> Self? {
        let account = normalizedAccount(for: peer)
        guard !account.isEmpty else { return nil }
        var query = query(for: account, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        let credential = try JSONDecoder().decode(Self.self, from: data)
        guard !credential.password.isEmpty, !credential.hostDeviceID.isEmpty else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode))
        }
        return credential
    }

    public func save(for peer: String, service: String) throws {
        let account = Self.normalizedAccount(for: peer)
        guard !account.isEmpty else { return }
        guard !password.isEmpty, !hostDeviceID.isEmpty else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam))
        }
        let query = Self.query(for: account, service: service)
        let data = try JSONEncoder().encode(self)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "ScreenSwoop (\(account))",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let item = query.merging(attributes) { _, value in value }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try Self.check(SecItemUpdate(query as CFDictionary, attributes as CFDictionary))
        } else {
            try Self.check(status)
        }
    }

    public static func remove(for peer: String, service: String) throws {
        let account = normalizedAccount(for: peer)
        guard !account.isEmpty else { return }
        let status = SecItemDelete(query(for: account, service: service) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
