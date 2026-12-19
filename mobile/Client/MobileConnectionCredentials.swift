import SwiftDeskClient

actor MobileConnectionCredentials {
    static let shared = MobileConnectionCredentials()

    private let service: String

    init(service: String = "xyz.pan1c.remote.mobile.connection") {
        self.service = service
    }

    static func key(for address: String) -> String {
        MobileTargetKind.normalize(address).lowercased()
    }

    func exists(for address: String) throws -> Bool {
        try ConnectionCredential.exists(for: Self.key(for: address), service: service)
    }

    func load(for address: String) throws -> ConnectionCredential? {
        try ConnectionCredential.load(for: Self.key(for: address), service: service)
    }

    func save(_ credential: ConnectionCredential, for address: String) throws {
        try credential.save(for: Self.key(for: address), service: service)
    }

    func remove(for address: String) throws {
        try ConnectionCredential.remove(for: Self.key(for: address), service: service)
    }
}
