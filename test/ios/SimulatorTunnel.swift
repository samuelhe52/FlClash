import Darwin
import Foundation

private let options = #"{"mtu":1500,"congestionController":"cubic","includedRoutes":["0.0.0.0/0"],"excludedRoutes":[]}"#

private func datagram() -> [UInt8] {
    var dns: [UInt8] = [0x4e, 0x45, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in ["local", "example"] { dns += [UInt8(label.utf8.count)] + label.utf8 }
    dns += [0, 0, 1, 0, 1]
    let length = UInt8(dns.count + 8)
    var ip: [UInt8] = [0x45, 0, 0, length + 20, 0, 1, 0, 0, 64, 17, 0, 0, 198, 18, 0, 1, 198, 18, 0, 2]
    var sum = 0
    for i in stride(from: 0, to: ip.count, by: 2) { sum += Int(ip[i]) * 256 + Int(ip[i + 1]) }
    while sum > 0xffff { sum = (sum & 0xffff) + (sum >> 16) }
    ip[10] = ~UInt8(sum >> 8)
    ip[11] = ~UInt8(truncatingIfNeeded: sum)
    let udp: [UInt8] = [0xc1, 0x04, 0, 53, 0, length, 0, 0]
    return [0, 0, 0, UInt8(AF_INET)] + ip + udp + dns
}

private func query(_ fd: Int32) throws {
    let request = datagram()
    guard send(fd, request, request.count, 0) == request.count else { throw CoreError("Could not send a TUN packet.") }
    var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&ready, 1, 5000) == 1 else { throw CoreError("No DNS reply over the inherited descriptor.") }
    var packet = [UInt8](repeating: 0, count: 1504)
    let n = recv(fd, &packet, packet.count, 0)
    guard n >= 48, packet[0..<4].elementsEqual(request.prefix(4)),
          packet[16..<20].elementsEqual(request[20..<24]), packet[20..<24].elementsEqual(request[16..<20]),
          packet[24..<28].elementsEqual([0, 53, 0xc1, 0x04]), packet[32..<34].elementsEqual([0x4e, 0x45]),
          packet[34] & 0x80 != 0, packet[35] & 15 == 0, packet[39] == 1,
          packet[(n - 4)..<n].elementsEqual([192, 0, 2, 12]) else {
        throw CoreError("TUN did not answer local.example with the profile address.")
    }
}

private func controlChannel(_ path: String) throws -> FileHandle {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw CoreError("No socket for the test host.") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let length = withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        path.withCString { strlcpy(buffer.baseAddress!, $0, buffer.count) }
    }
    guard length < MemoryLayout.size(ofValue: address.sun_path), withUnsafePointer(to: &address, { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }) == 0 else { throw CoreError("Could not reach the test host.") }
    return handle
}

private func run(_ home: URL, host: FileHandle, first: Bool) async throws {
    let core = try CoreSession(onEvent: { _ in }, onLoss: { fatalError("Core lost") })
    defer { core.close() }
    try await core.call("core.hello", ["protocol": ["min": 1, "max": 1], "client": ["name": "test", "version": "1"]])
    try await core.call("core.init", ["home": home.path])
    if first {
        let file = home.appendingPathComponent("sample.yaml")
        try """
        dns: {enable: true, enhanced-mode: redir-host, use-hosts: true, nameserver: ['127.0.0.1:1']}
        hosts: {local.example: 192.0.2.12}
        rules: ['MATCH,REJECT']
        """.write(to: file, atomically: true, encoding: .utf8)
        let applied = try await core.call("config.apply", ["source": ["compose": ["compose": ["source": ["path": file.path]]]]])
        guard let digest = applied["digest"] as? String else { throw CoreError("No accepted profile.") }
        try TunnelPlan.publish(home: home, digest: digest, options: options)
        try FileManager.default.removeItem(at: file)
    }
    let plan = try TunnelPlan.load(home: home)
    try await core.call("config.apply", ["source": ["replay": Object()]])
    let general = try await core.call("config.general")
    guard general["fellBack"] as? Bool != true, try TunnelPlan.load(home: home) == plan else {
        throw CoreError("The offline profile did not survive replay.")
    }
    try await core.call("engine.start")
    var pair = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { throw CoreError("No socket pair.") }
    defer { close(pair[0]); close(pair[1]) }
    let handle = concord_adopt_fd(dup(pair[0]))
    guard handle != 0 else { throw CoreError("The Core rejected the descriptor.") }
    try await core.call("tun.start", ["source": ["kind": "inherited", "handle": handle] as Object,
                                      "mtu": 1500, "address": RoutePlan.addresses, "dns": ["0.0.0.0"]])
    let listener = try CoreListener(path: home.appendingPathComponent("c.sock").path)
    defer { listener.stop() }
    try host.write(contentsOf: Data(listener.token.utf8))
    guard try host.read(upToCount: 1) == Data([1]) else { throw CoreError("IPC trial did not complete.") }
    try query(pair[1])
    try await core.call("tun.stop")
    try await core.call("engine.stop")
    guard fcntl(pair[0], F_GETFD) >= 0 else { throw CoreError("The Core closed the system descriptor.") }
}

@main
enum SimulatorTunnel {
    static func main() async {
        do {
            let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let host = try controlChannel(home.appendingPathComponent("test.sock").path)
            defer { try? host.close() }
            for pass in 0..<2 {
                try await run(home, host: host, first: CommandLine.arguments[2] == "initial" && pass == 0)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
