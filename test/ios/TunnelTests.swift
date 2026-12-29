import CryptoKit
import Foundation
import Network

@main
enum TunnelTests {
    static let options = #"{"mtu":1500,"congestionController":"cubic","includedRoutes":["0.0.0.0/0","::/0"],"excludedRoutes":["10.0.0.0/8","100.0.0.0/8","198.18.0.0/15","fc00::/7"],"tailscale":true,"acceptRoutes":true}"#

    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try routes()
        try uplinks()
        try hostNetwork()
        try revisions(home: directory)
        try exclusiveOwner(directory: directory)
        try handshake()
        try framing()
        try await requests()
        print("8 native network and tunnel checks passed")
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        guard try condition() else { throw CoreError("Unexpected result at line \(line)") }
    }

    private static func rejects<T>(_ operation: @autoclosure () throws -> T, line: UInt = #line) throws {
        do { _ = try operation() } catch { return }
        throw CoreError("Expected rejection at line \(line)")
    }

    static func routes() throws {
        var settings = try TunnelOptions.decode(options)
        let peers = try Tailnet.routes(["state": "running", "peers": [
            ["routes": ["10.20.30.0/24", "10.30.0.0/16", "fd00:30::/64", "0.0.0.0/0", "::/0"]],
        ]])
        let local: Set<CIDR> = try [CIDR("10.30.1.5/24")]
        let plan = try RoutePlan(options: settings, ipv6: true, peers: peers, local: local)
        for route in ["10.20.30.0/24", "100.64.0.0/10", "fd7a:115c:a1e0::/48", "fd00:30::/64",
                      "198.18.0.0/30", "fdfe:dcba:9876::/126"] {
            let cidr = try CIDR(route)
            try expect(plan.included.contains(cidr))
            try expect(!plan.excluded.contains(where: cidr.overlaps))
        }
        for neighbor in ["10.20.29.255/32", "10.20.31.0/32", "10.30.0.0/16", "100.63.255.255/32", "100.128.0.0/32",
                         "198.18.0.4/32", "fd00:30:0:1::/64", "fd7a:115c:a1df::/48", "fdfe:dcba:9876::4/128"] {
            let cidr = try CIDR(neighbor)
            try expect(!plan.included.contains(cidr) && plan.excluded.contains(where: cidr.overlaps))
        }
        let moved = try RoutePlan(options: settings, ipv6: false, peers: peers, local: [])
        try expect(moved.included.contains(CIDR("10.30.0.0/16")))
        try expect(!moved.included.contains(CIDR("::/0")))
        try expect(moved.included.contains(CIDR("fd7a:115c:a1e0::/48")))
        try expect(moved.included.contains(CIDR("fd00:30::/64")))
        settings.acceptRoutes = false
        let revoked = try RoutePlan(options: settings, ipv6: true, peers: peers, local: [])
        try expect(revoked.excluded.contains(CIDR("10.0.0.0/8")))
        try expect(!revoked.included.contains(CIDR("10.20.30.0/24")))
        try expect(CIDR("0.0.0.0/0").v4Mask == "0.0.0.0")
        try expect(CIDR("10.20.30.255/24").address == "10.20.30.0")
        try rejects(CIDR("10.0.0.0/33"))
        try rejects(CIDR("fc00::/-1"))
        try rejects(CIDR("fc00::/129"))
    }

    static func uplinks() throws {
        func link(_ name: String, _ gateway: String, resolver: String = "192.0.2.1:53") -> Uplink {
            Uplink(name: name, gateways: [gateway], local: [], routesIPv6: false, dns: [resolver], supportsDNS: true)
        }
        var state = PhysicalNetwork()
        let wifi = link("en0", "192.0.2.1")
        try expect(state.observe(wifi) == nil)
        try expect(state.observe(wifi) == nil)
        try expect(state.observe(link("en0", "192.0.2.1", resolver: "192.0.2.2:53")) == false)
        try expect(state.observe(link("en0", "192.0.2.3")) == true)
        try expect(state.observe(nil) == nil && state.unavailable)
        try expect(state.observe(link("pdp_ip0", "192.0.2.3")) == true)
        try expect(state.observe(wifi) == true)
        try expect(state.observe(nil) == nil)
        try expect(state.observe(wifi) == false && !state.unavailable)
    }

    static func hostNetwork() throws {
        func wifi(_ address: String = "192.0.2.10", gateway: NWEndpoint.Host = "192.0.2.1",
                  dns: String = "192.0.2.1:53", online: Bool = true, vpn: Bool = true) -> HostNetwork.Path {
            HostNetwork.Path(status: online ? .satisfied : .unsatisfied, wifi: true, vpn: vpn,
                             interface: "en0", gateways: [.hostPort(host: gateway, port: .any)],
                             addresses: [address], ipv4: true, ipv6: true, supportsDNS: true, resolvers: [dns])
        }
        var network = HostNetwork()
        try expect(network.observe(wifi()))
        try expect(!network.observe(wifi()))
        try expect(network.observe(wifi(online: false)))
        try expect(network.observe(wifi()))
        try expect(network.observe(wifi(gateway: "192.0.2.2")))
        try expect(network.observe(wifi("192.0.2.20", gateway: "192.0.2.2")))
        try expect(network.observe(wifi("192.0.2.20", gateway: "192.0.2.2", vpn: false)))
        try expect(network.observe(wifi("192.0.2.20", gateway: "192.0.2.2", dns: "192.0.2.3:53", vpn: false)))
    }

    static func revisions(home: URL) throws {
        let generation = String(repeating: "a", count: 32)
        let profile = Data("mode: rule\n".utf8)
        let body = profile + Data("more".utf8)
        let hash = SHA256.hash(data: profile).map { String(format: "%02x", $0) }.joined()
        let bodies = home.appendingPathComponent("accepted")
        try FileManager.default.createDirectory(at: bodies, withIntermediateDirectories: true)
        try body.write(to: bodies.appendingPathComponent("\(generation).body"))
        func save(_ generation: String, outcome: Any = "accepted") throws {
            let metadata: [String: Any] = ["generation": generation, "sha256": SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
                "sections": [["kind": "profile", "offset": 0, "len": profile.count],
                             ["kind": "resource", "offset": profile.count, "len": 4]]]
            let header: [String: Any] = ["version": 1, "outcome": outcome, "body": metadata]
            try JSONSerialization.data(withJSONObject: header).write(to: home.appendingPathComponent("accepted.json"), options: .atomic)
        }
        try save(generation)
        try rejects(TunnelPlan.load(home: home))
        try TunnelPlan.publish(home: home, digest: hash, options: options)
        try rejects(TunnelPlan.publish(home: home, digest: String(repeating: "0", count: 64), options: options))
        try expect(TunnelPlan.load(home: home).digest == hash)
        try save(String(repeating: "b", count: 32))
        try rejects(TunnelPlan.load(home: home))
        try save(generation, outcome: ["fallback": ["reason": "rejected"]])
        try rejects(TunnelPlan.load(home: home))
        try save(generation)
        try TunnelPlan.clear(home: home)
        try TunnelPlan.clear(home: home)
        try rejects(TunnelPlan.load(home: home))
    }

    static func exclusiveOwner(directory: URL) throws {
        try withExtendedLifetime(TunnelLease(container: directory)) {
            try rejects(TunnelLease(container: directory))
        }
        _ = try TunnelLease(container: directory)
        try rejects(TailnetLogin(["hostname": "host\0alias", "controlURL": "", "authKey": "invalid"]))
    }

    static func handshake() throws {
        let token = try IPCHandshake.token()
        let key = SymmetricKey(data: Data(token.utf8))
        let client = Data(repeating: 7, count: 16)
        var server = IPCHandshake(token: token)
        guard let response = try client.withUnsafeBytes({ try server.receive($0) }) else {
            throw CoreError("Missing server proof")
        }
        func proof(_ role: UInt8) -> Data {
            let material = Data("concord-ipc/1".utf8) + [role] + client + response.prefix(16)
            return Data(HMAC<SHA256>.authenticationCode(for: material, using: key))
        }
        try expect(response.dropFirst(16) == proof(2))
        try rejects(proof(2).withUnsafeBytes { try server.receive($0) })
        try expect(proof(1).withUnsafeBytes { try server.receive($0) } == nil)
        var restarted = IPCHandshake(token: try IPCHandshake.token())
        _ = try client.withUnsafeBytes { try restarted.receive($0) }
        try rejects(proof(1).withUnsafeBytes { try restarted.receive($0) })
    }

    static func framing() throws {
        var frames = IPCFrames()
        var received: [Data] = []
        func push(_ chunk: [UInt8], authenticated: Bool = true) throws {
            try chunk.withUnsafeBytes { input in
                try frames.push(input, authenticated: { authenticated }) { received.append(Data($0)) }
            }
        }
        try push([3, 0])
        try push([0, 0, 1, 2])
        try expect(received.isEmpty)
        try push([3, 2, 0, 0, 0, 4, 5, 1])
        try push([0, 0, 0, 6])
        try expect(received == [Data([1, 2, 3]), Data([4, 5]), Data([6])])
        try rejects(push([1, 0, 0, 4]))
        frames = IPCFrames()
        try rejects(push([33, 0, 0, 0], authenticated: false))
    }

    @MainActor static func requests() async throws {
        let queue = VPNRequests()
        let (started, begin) = AsyncStream<Void>.makeStream()
        let (release, resumed) = AsyncStream<Void>.makeStream()
        var commands: [Bool] = []
        let first = queue.submit(true) { id in
            begin.finish()
            for await _ in release {}
            try queue.check(id)
            commands.append(true)
        }
        for await _ in started {}
        let stop = queue.submit(false) { _ in commands.append(false) }
        let restart = queue.submit(true) { _ in commands.append(true) }
        let duplicate = queue.submit(true) { _ in commands.append(true) }
        resumed.finish()
        for superseded in [first, stop] {
            guard case .failure(is CancellationError) = await superseded.result else {
                throw CoreError("A stale transition was not superseded")
            }
        }
        try await restart.value
        try await duplicate.value
        try expect(commands == [true])
        let last = queue.submit(false) { _ in commands.append(false) }
        try await last.value
        try expect(commands == [true, false])
    }
}
