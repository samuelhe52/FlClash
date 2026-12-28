import NetworkExtension

extension RoutePlan {
    var settings: NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: mtu)
        let v4 = NEIPv4Settings(addresses: [Self.v4], subnetMasks: ["255.255.255.252"])
        let v6 = NEIPv6Settings(addresses: [Self.v6], networkPrefixLengths: [126])
        v4.includedRoutes = included.compactMap(\.ipv4Route)
        v4.excludedRoutes = excluded.compactMap(\.ipv4Route)
        v6.includedRoutes = included.compactMap(\.ipv6Route)
        v6.excludedRoutes = excluded.compactMap(\.ipv6Route)
        settings.ipv4Settings = v4
        settings.ipv6Settings = v6
        let dns = NEDNSSettings(servers: [Self.dns])
        dns.matchDomains = [""]
        dns.matchDomainsNoSearch = true
        settings.dnsSettings = dns
        return settings
    }
}

private extension CIDR {
    var ipv4Route: NEIPv4Route? {
        ipv6 ? nil : NEIPv4Route(destinationAddress: address, subnetMask: v4Mask)
    }

    var ipv6Route: NEIPv6Route? {
        ipv6 ? NEIPv6Route(destinationAddress: address, networkPrefixLength: NSNumber(value: prefix)) : nil
    }
}

extension CoreSession {
    func startTun(_ options: TunnelOptions) async throws {
        let fd = flc_utun_fd()
        guard fd >= 0 else { throw CoreError("No utun descriptor in the VPN extension.") }
        // The system keeps its descriptor. Concord closes the copy even when adoption fails.
        let owned = dup(fd)
        guard owned >= 0 else { throw CoreError("Cannot duplicate utun: \(String(cString: strerror(errno)))") }
        let handle = concord_adopt_fd(owned)
        guard handle != 0 else { throw CoreError("The Core did not adopt utun.") }
        try await call("tun.start", [
            "source": ["kind": "inherited", "handle": handle],
            "mtu": options.mtu,
            "congestionController": options.congestionController,
            "address": RoutePlan.addresses,
            "dns": ["0.0.0.0"],
        ])
    }
}
