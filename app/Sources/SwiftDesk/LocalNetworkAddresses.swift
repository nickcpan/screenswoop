import Combine
import Darwin
import Foundation
import Network
import SwiftDeskCore
import SystemConfiguration

@MainActor
final class LocalNetworkAddresses: ObservableObject {
    @Published private(set) var addresses: [InterfaceAddress] = []
    @Published var selectedIP: String?

    var current: InterfaceAddress? {
        addresses.first { $0.address == selectedIP } ?? addresses.first
    }

    func update(_ options: [InterfaceAddress]) {
        if let selectedIP, !options.contains(where: { $0.address == selectedIP }) {
            self.selectedIP = nil
        }
        if addresses != options { addresses = options }
    }

    private static let primaryIPv4 = "State:/Network/Global/IPv4"
    private static let primaryIPv6 = "State:/Network/Global/IPv6"
    private static let servicePattern = "State:/Network/Service/[^/]+/IPv[46]"
    private static let setupPattern = "Setup:/Network/Service/[^/]+"
    private var store: SCDynamicStore?

    private final class Observer {
        weak var owner: LocalNetworkAddresses?

        init(owner: LocalNetworkAddresses) {
            self.owner = owner
        }
    }

    deinit {
        if let store {
            SCDynamicStoreSetDispatchQueue(store, nil)
        }
    }

    func start() {
        guard store == nil else { return }

        let observer = Observer(owner: self)
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(observer).toOpaque(),
            retain: { pointer in
                _ = Unmanaged<Observer>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in Unmanaged<Observer>.fromOpaque(pointer).release() },
            copyDescription: nil
        )
        if let store = SCDynamicStoreCreate(nil, "ScreenSwoop Local Addresses" as CFString, { store, _, info in
            guard let info else { return }
            let observer = Unmanaged<Observer>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated {
                guard let owner = observer.owner, owner.store === store else { return }
                owner.refresh()
            }
        }, &context),
           SCDynamicStoreSetNotificationKeys(
               store,
               [Self.primaryIPv4, Self.primaryIPv6] as CFArray,
               ["State:/Network/Interface/[^/]+/IPv[46]", Self.servicePattern, Self.setupPattern] as CFArray
           ),
           SCDynamicStoreSetDispatchQueue(store, .main) {
            self.store = store
        }
        refresh()
    }

    func stop() {
        guard let store else { return }
        self.store = nil
        SCDynamicStoreSetDispatchQueue(store, nil)
    }

    nonisolated static func endpoint(_ address: String, port: UInt16) -> String {
        guard port != SwiftDeskProtocol.defaultPort else { return address }
        return address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }

    private func refresh() {
        let primaryInterfaces = [Self.primaryIPv4, Self.primaryIPv6].compactMap { key in
            let state = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any]
            return state?[kSCDynamicStorePropNetPrimaryInterface as String] as? String
        }
        let services = SCDynamicStoreCopyMultiple(store, nil, [Self.servicePattern, Self.setupPattern] as CFArray)
            as? [String: [String: Any]] ?? [:]
        let names = Self.serviceNames(services)
        let candidates = Self.interfaceAddresses().map { entry in
            var entry = entry
            entry.serviceName = names[entry.name]
            return entry
        }
        update(Self.sortedAddresses(candidates, primaryInterfaces: primaryInterfaces))
    }

    // Match active services to their user-facing names. Never infer a VPN product from a BSD name.
    nonisolated static func serviceNames(_ records: [String: [String: Any]]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, state) in records where key.hasPrefix("State:/Network/Service/") {
            guard let device = state[kSCPropInterfaceName as String] as? String,
                  let service = key.split(separator: "/").dropLast().last,
                  let setup = records["Setup:/Network/Service/\(service)"],
                  let name = setup[kSCPropUserDefinedName as String] as? String, !name.isEmpty else { continue }
            result[device] = name
        }
        return result
    }

    struct InterfaceAddress: Equatable, Identifiable {
        let name: String
        let address: String
        let flags: UInt32
        var serviceName: String?

        var id: String { address }
        var displayName: String {
            guard let serviceName, serviceName != name else { return name }
            return "\(serviceName) (\(name))"
        }

        var isIPv6: Bool { address.contains(":") }

        var isUsable: Bool {
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_RUNNING) != 0,
                  flags & UInt32(IFF_LOOPBACK) == 0
            else { return false }

            if let bytes = IPv4Address(address)?.rawValue {
                return bytes[0] != 0 && bytes[0] != 127 && bytes[0] < 224
            }
            // A link-local IPv6 address needs a zone on the viewer, not the host’s interface name.
            guard let bytes = IPv6Address(address)?.rawValue else { return false }
            return bytes[0] != 0xff
                && !(bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
                && !bytes.prefix(12).allSatisfy { $0 == 0 }
                && !(bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff)
        }

        func priority(primaryInterfaces: [String]) -> Int {
            // IPv4 link-local can work over a direct cable. Keep it after routed addresses.
            if address.hasPrefix("169.254.") { return primaryInterfaces.count + 2 }
            if let index = primaryInterfaces.firstIndex(of: name) { return index }
            if serviceName == nil { return primaryInterfaces.count + 1 }
            return primaryInterfaces.count
        }
    }

    nonisolated static func sortedAddresses(_ candidates: [InterfaceAddress], primaryInterfaces: [String]) -> [InterfaceAddress] {
        let sorted = candidates.filter(\.isUsable).sorted { first, second in
            (
                first.priority(primaryInterfaces: primaryInterfaces), first.isIPv6 ? 1 : 0, first.name, first.address
            ) < (
                second.priority(primaryInterfaces: primaryInterfaces), second.isIPv6 ? 1 : 0, second.name, second.address
            )
        }
        var seen = Set<String>()
        return sorted.filter { seen.insert($0.address).inserted }
    }

    private nonisolated static func interfaceAddresses() -> [InterfaceAddress] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }

        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { pointer in
            let entry = pointer.pointee
            guard let address = entry.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family))
            else { return nil }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST
            )
            guard result == 0 else { return nil }
            return InterfaceAddress(name: String(cString: entry.ifa_name), address: String(cString: host), flags: entry.ifa_flags)
        }
    }
}
