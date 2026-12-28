import Foundation
import Network

struct Uplink: Equatable {
    let name: String
    let gateways: Set<String>
    let local: Set<CIDR>
    let routesIPv6: Bool
    let dns: [String]
    let supportsDNS: Bool

    func replaces(_ last: Uplink) -> Bool {
        if name != last.name { return true }
        if !gateways.isEmpty && !last.gateways.isEmpty && gateways.isDisjoint(with: last.gateways) { return true }
        let current = local.filter { !$0.ipv6 }
        let previous = last.local.filter { !$0.ipv6 }
        return !current.isEmpty && !previous.isEmpty && current.isDisjoint(with: previous)
    }
}

struct PhysicalNetwork {
    private(set) var last: Uplink?
    private(set) var unavailable = false

    mutating func observe(_ next: Uplink?) -> Bool? {
        guard let next else {
            unavailable = true
            return nil
        }
        let old = last
        let resumed = unavailable
        unavailable = false
        last = next
        guard let old else { return resumed ? false : nil }
        guard resumed || old != next else { return nil }
        return next.replaces(old)
    }
}

extension Uplink {
    init?(_ path: Network.NWPath) {
        guard path.status == .satisfied else { return nil }
        let physical = path.availableInterfaces.filter {
            $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet
        }
        guard let active = physical.first(where: { path.usesInterfaceType($0.type) }) ?? physical.first else { return nil }
        name = active.name
        gateways = Set(path.gateways.map { "\($0)" })
        local = Self.subnets(Set(physical.map(\.name)))
        routesIPv6 = path.supportsIPv6 && Self.hasIPv6Route(through: active.index)
        supportsDNS = path.supportsDNS
        dns = Shared.systemDNS()
    }

    static func monitor() -> NWPathMonitor {
        NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
    }

    static func current() async -> Uplink? {
        let monitor = monitor()
        defer { monitor.cancel() }
        let paths = AsyncStream { stream in
            monitor.pathUpdateHandler = { stream.yield(Uplink($0)) }
            monitor.start(queue: DispatchQueue(label: "tunnel.first-path"))
        }
        for await path in paths { return path }
        return nil
    }

    private static func subnets(_ interfaces: Set<String>) -> Set<CIDR> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }
        var local = Set<CIDR>()
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard item.ifa_flags & UInt32(IFF_UP) != 0, interfaces.contains(String(cString: item.ifa_name)),
                  let address = item.ifa_addr, let mask = item.ifa_netmask,
                  let subnet = CIDR(address: address, netmask: mask) else { continue }
            local.insert(subnet)
        }
        return local
    }

    // UDP connect performs a route lookup without sending traffic; a local IPv6 address is not enough.
    private static func hasIPv6Route(through interface: Int) -> Bool {
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var index = UInt32(interface)
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0
        else { return false }
        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = UInt16(443).bigEndian
        inet_pton(AF_INET6, "2606:4700:4700::1111", &target.sin6_addr)
        return withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
            }
        }
    }
}
