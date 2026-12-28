import Darwin
import Foundation

struct CIDR: Hashable, CustomStringConvertible {
    private let bytes: [UInt8]
    let prefix: Int
    var ipv6: Bool { bytes.count == 16 }
    var address: String {
        var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(ipv6 ? AF_INET6 : AF_INET, bytes, &text, socklen_t(text.count))
        return String(cString: text)
    }
    var description: String { "\(address)/\(prefix)" }
    var v4Mask: String {
        let mask = UInt32.max << (32 - prefix)
        return [24, 16, 8, 0].map { String((mask >> $0) & 255) }.joined(separator: ".")
    }

    init(_ text: String) throws {
        let fields = text.split(separator: "/", omittingEmptySubsequences: false)
        let v6 = text.contains(":")
        var bytes = [UInt8](repeating: 0, count: v6 ? 16 : 4)
        guard fields.count == 2, let prefix = Int(fields[1]), (0...bytes.count * 8).contains(prefix),
              !text.utf8.contains(0), inet_pton(v6 ? AF_INET6 : AF_INET, String(fields[0]), &bytes) == 1 else {
            throw CoreError("Invalid VPN route: \(text)")
        }
        self.init(bytes: bytes, prefix: prefix)
    }

    private init(bytes: [UInt8], prefix: Int) {
        var normalized = bytes
        for i in (prefix / 8)..<bytes.count {
            normalized[i] &= UInt8.max << (8 - max(0, prefix - i * 8))
        }
        self.bytes = normalized
        self.prefix = prefix
    }

    init?(address: UnsafePointer<sockaddr>, netmask: UnsafePointer<sockaddr>) {
        let offset: Int
        let count: Int
        switch Int32(address.pointee.sa_family) {
        case AF_INET: offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)!; count = 4
        case AF_INET6: offset = MemoryLayout<sockaddr_in6>.offset(of: \.sin6_addr)!; count = 16
        default: return nil
        }
        let available = Int(netmask.pointee.sa_len) - offset
        guard available > 0 else { return nil }
        let mask = UnsafeRawBufferPointer(start: UnsafeRawPointer(netmask) + offset, count: min(count, available))
        let prefix = mask.reduce(0) { $0 + $1.nonzeroBitCount }
        guard prefix > 0 else { return nil }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(address) + offset, count: count)
        self.init(bytes: Array(bytes), prefix: prefix)
    }

    func overlaps(_ other: CIDR) -> Bool {
        guard ipv6 == other.ipv6 else { return false }
        let bits = min(prefix, other.prefix)
        for i in 0..<(bits / 8) where bytes[i] != other.bytes[i] { return false }
        let remainder = bits % 8
        return remainder == 0 || (bytes[bits / 8] ^ other.bytes[bits / 8]) >> (8 - remainder) == 0
    }

    func subtracting(_ other: CIDR, into result: inout [CIDR]) {
        guard overlaps(other) else { result.append(self); return }
        guard prefix < other.prefix else { return }
        for bit in prefix..<other.prefix {
            var sibling = other.bytes
            sibling[bit / 8] ^= 0x80 >> (bit % 8)
            result.append(CIDR(bytes: sibling, prefix: bit + 1))
        }
    }
}

struct RoutePlan: Equatable {
    static let v4 = "198.18.0.1"
    static let v6 = "fdfe:dcba:9876::1"
    static let dns = "198.18.0.2"
    static let addresses = ["\(v4)/30", "\(v6)/126"]
    private static let required = (addresses + ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]).map { try! CIDR($0) }

    let included: Set<CIDR>
    let excluded: Set<CIDR>
    let mtu: Int

    init(options: TunnelOptions, ipv6: Bool, peers: Set<CIDR>, local: Set<CIDR>) throws {
        mtu = options.mtu
        var required = Self.required
        if options.tailscale != false && options.acceptRoutes != false {
            required += peers.filter { peer in
                peer.prefix > 0 && !local.contains(where: peer.overlaps)
            }
        }
        func eligible(_ route: CIDR) -> Bool { ipv6 || !route.ipv6 }
        included = Set(try options.includedRoutes.map(CIDR.init).filter(eligible)).union(required)
        var bypass = try options.excludedRoutes.map(CIDR.init).filter(eligible)
        for route in required where bypass.contains(where: route.overlaps) {
            var next: [CIDR] = []
            for subnet in bypass { subnet.subtracting(route, into: &next) }
            bypass = next
        }
        excluded = Set(bypass)
    }
}
