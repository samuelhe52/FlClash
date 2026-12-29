import Foundation
import Network

struct HostNetwork {
    struct Path: Equatable {
        let status: Network.NWPath.Status
        let wifi: Bool
        let vpn: Bool
        let interface: String?
        let gateways: Set<NWEndpoint>
        let addresses: Set<String>
        let ipv4: Bool
        let ipv6: Bool
        let supportsDNS: Bool
        let resolvers: [String]
    }

    private var last: Path?

    /// Whether `path` differs from the last one. iOS repeats a path that has not changed (docs-ai 002.002).
    mutating func observe(_ path: Path) -> Bool {
        defer { last = path }
        return last != path
    }
}

extension HostNetwork.Path {
    init(_ path: Network.NWPath) {
        let physical = path.availableInterfaces.filter {
            $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet
        }
        let active = physical.first { path.usesInterfaceType($0.type) } ?? physical.first
        status = path.status
        wifi = path.usesInterfaceType(.wifi) || physical.contains { $0.type == .wifi }
        vpn = path.usesInterfaceType(.other)
        interface = active?.name
        gateways = Set(path.gateways)
        // The LAN card shows Wi-Fi's address even when cellular carries the traffic.
        addresses = Self.addresses(on: Set(physical.map(\.name)))
        ipv4 = path.supportsIPv4
        ipv6 = path.supportsIPv6
        supportsDNS = path.supportsDNS
        resolvers = Shared.systemDNS()
    }

    private static func addresses(on interfaces: Set<String>) -> Set<String> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var addresses = Set<String>()
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard let address = item.ifa_addr, item.ifa_flags & UInt32(IFF_UP) != 0,
                  address.pointee.sa_family == AF_INET || address.pointee.sa_family == AF_INET6,
                  interfaces.contains(String(cString: item.ifa_name)),
                  getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            addresses.insert(String(cString: host))
        }
        return addresses
    }
}
