#if targetEnvironment(simulator)
import Foundation

#if PROBE_CONCORD
private final class RPC {
    private var handle: UInt64 = 0
    private var serial = 0
    private let condition = NSCondition()
    private var reply: JSON?
    private var ended = false
    private let path = Bundle.main.bundleURL.appendingPathComponent("Frameworks/ConcordTsnet.framework/ConcordTsnet").path
    private var library: UnsafeMutableRawPointer?
    private let network = ["network": "tailscale"]

    func open(_ home: URL, _ input: JSON, _ output: inout JSON) throws {
        if input["phase"] != nil {
            guard setenv("CONCORD_TSNET_LIB", path, 1) == 0 else { throw Failure("tsnet.env") }
            if input["phase"] as? String != "resume" {
                library = dlopen(path, RTLD_NOW | RTLD_LOCAL)
                guard let library, let version = dlsym(library, "cts_abi_version") else { throw Failure("tsnet.load") }
                let abi = unsafeBitCast(version, to: (@convention(c) () -> Int32).self)()
                guard abi == 13 else { throw Failure("tsnet.abi") }
                output["tsnetABI"] = abi
            }
            if input["requireRoute"] != nil { output["loopbackLab"] = true }
        }
        guard concord_start(nil) == 0 else { throw Failure("core.start") }
        handle = concord_open_callback({ context, bytes, count in
            guard let context, let bytes else { return false }
            let rpc = Unmanaged<RPC>.fromOpaque(context).takeUnretainedValue()
            if let packet = try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: count)) as? JSON {
                rpc.condition.lock()
                if packet["id"] as? Int == rpc.serial {
                    rpc.reply = packet
                    rpc.condition.signal()
                }
                rpc.condition.unlock()
            }
            return true
        }, Unmanaged.passRetained(self).toOpaque(), { context in
            guard let context else { return }
            let rpc = Unmanaged<RPC>.fromOpaque(context).takeRetainedValue()
            rpc.condition.lock()
            rpc.ended = true
            rpc.condition.signal()
            rpc.condition.unlock()
        })
        guard handle != 0 else { throw Failure("core.open") }
        try call("core.hello", ["protocol": ["min": 1, "max": 1], "client": ["name": "probe", "version": "1"]])
        try call("core.init", ["home": home.path])
        if let dns = input["dns"] as? [String], !dns.isEmpty { try call("network.update", ["dnsServers": dns]) }
    }

    @discardableResult
    func call(_ method: String, _ params: JSON = [:]) throws -> JSON {
        condition.lock()
        serial += 1
        let id = serial
        reply = nil
        condition.unlock()
        let message: JSON = ["id": id, "jsonrpc": "2.0", "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: message)
        guard data.withUnsafeBytes({ concord_send(handle, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) != 0
        else { throw Failure("send." + method) }
        let deadline = Date().addingTimeInterval(25)
        condition.lock()
        defer { condition.unlock() }
        while reply == nil && !ended {
            if !condition.wait(until: deadline) { throw Failure("timeout." + method) }
        }
        guard let result = reply?["result"] as? JSON else { throw Failure(method) }
        return result
    }

    func close() {
        if handle != 0 { concord_close(handle) }
    }

    func logout() throws {
        try call("mesh.logout", network)
    }

    func join(_ input: JSON, _ output: inout JSON) throws -> String {
        let start = instant()
        var submitted = false
        while instant() - start < 75000 {
            let status = try call("mesh.status", network)
            switch status["state"] as? String {
            case "running":
                if let own = status["own"] as? JSON, let id = own["id"] as? String, !id.isEmpty {
                    output["joinMs"] = instant() - start
                    return id
                }
            case "onDemand":
                guard input["benchmark"] as? Bool != true || input["phase"] as? String != "resume"
                else { throw Failure("mesh.noDemand") }
                try call("mesh.wake", network)
            case "needsLogin":
                let login = (status["login"] as? JSON)?["state"] as? String
                if !submitted, let key = input["authKey"] as? String,
                   login == "ready" || login == "failed" {
                    guard let library, let function = dlsym(library, "flc_login_tailnet") else { throw Failure("login.abi") }
                    typealias Login = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
                    let submit = unsafeBitCast(function, to: Login.self)
                    guard submit(input["hostname"] as! String, input["controlURL"] as? String ?? "", key) == 0
                    else { throw Failure("login.rejected") }
                    submitted = true
                    output["submitted"] = true
                } else if submitted && login == "failed" && instant() - start > 12000 {
                    throw Failure("login.failed")
                }
            case "needsApproval": throw Failure("login.approval")
            case "failed": throw Failure("mesh.failed")
            default: break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Failure(submitted ? "timeout.join" : "timeout.identity")
    }

    func firstDemand(_ input: JSON, _ output: inout JSON) throws {
        let peer = try validated(input, "peer"), ip = try validated(input, "ip")
        let before = resources(), started = instant()
        Thread.sleep(forTimeInterval: 4)
        output["idle"] = try window(before, started)
        output["stateBeforeDemand"] = try call("mesh.status", network)["state"]
        if let handle = dlopen(path, RTLD_NOW | RTLD_NOLOAD) {
            output["tsnetLoadedBeforeDemand"] = true
            dlclose(handle)
        } else {
            output["tsnetLoadedBeforeDemand"] = false
        }
        let start = instant()
        defer { output["firstDemandMs"] = instant() - start }
        try lookup(peer, ip)
    }

    private func lookup(_ peer: String, _ ip: String) throws {
        let dns = try call("dns.query", ["name": peer, "qtype": "A"])
        guard (dns["answers"] as? [JSON])?.contains(where: { $0["data"] as? String == ip }) == true
        else { throw Failure("peer.dns") }
    }

    func checkPeer(_ input: JSON, _ socks: Int, _ output: inout JSON) throws {
        guard let peer = input["peer"] as? String, let ip = input["ip"] as? String else { throw Failure("peer.input") }
        let approval = PeerApproval(name: peer, ip: ip, route: input["requireRoute"] as? String)
        let deadline = instant() + 20000
        poll: while true {
            let peers = try call("mesh.status", network)["peers"] as? [JSON] ?? []
            switch approval.check(peers, expired: instant() >= deadline) {
            case .pending: Thread.sleep(forTimeInterval: 0.5)
            case .failed(let reason): throw Failure(reason)
            case .ready: break poll
            }
        }
        if approval.route != nil { output["routeClaimed"] = true }
        try lookup(peer, ip)
        output["magicDNS"] = true
        if let v6 = input["ipv6"] as? String {
            let answer = try call("dns.query", ["name": peer, "qtype": "AAAA"])
            let records = answer["answers"] as? [JSON] ?? []
            guard answer["rcode"] as? Int == 0, records.isEmpty || records.contains(where: { $0["data"] as? String == v6 })
            else { throw Failure("peer.aaaa") }
            output["magicDNSv6"] = records.isEmpty ? "noData" : "matched"
        }
        let benchmark = input["benchmark"] as? Bool == true
        if benchmark && input["phase"] as? String == "join" { return }
        let ping: JSON = ["network": "tailscale", "addr": ip, "timeoutMs": 5000]
        if input["discoveryFirst"] as? Bool == true {
            var before = try call("mesh.ping", ping)
            output["initialPingUs"] = before["latencyUs"]
            if benchmark && before["path"] as? String == "relay" {
                Thread.sleep(forTimeInterval: 1)
                before = try call("mesh.ping", ping)
            }
            output["pathBeforeTraffic"] = before["path"]
        }
        if benchmark {
            try echoes(ip, try portNumber(input, "port"), Int32(socks), &output)
        } else {
            try routes(input, socks, &output)
        }
        let follow = try call("mesh.ping", ping)
        output["meshPath"] = follow["path"]
        output["pingUs"] = follow["latencyUs"]
    }
}

private func window(_ before: Resources, _ started: Double, times: [Double] = []) throws -> JSON {
    let duration = instant() - started, after = resources()
    guard duration > 0, before.valid, after.valid, after.cpu >= before.cpu, after.wakeups >= before.wakeups
    else { throw Failure("resources") }
    let cpu = after.cpu - before.cpu, wakeups = after.wakeups - before.wakeups
    var row: JSON = ["durationMs": duration, "footprintBytes": after.footprint, "cpuMs": cpu, "wakeups": wakeups,
                     "cpuPct": cpu * 100 / duration, "wakeupsPerSec": Double(wakeups) * 1000 / duration]
    guard !times.isEmpty else { return row }
    let count = Double(times.count), rate = count * 1000 / duration
    let sorted = times.sorted()
    row["exchanges"] = times.count
    row["exchangesPerSec"] = rate
    row["cpuUsPerExchange"] = cpu * 1000 / count
    row["mbps"] = rate * Double(ECHO_BYTES) * 8 / 1_000_000
    row["p50Us"] = sorted[Int(ceil(count * 0.5)) - 1]
    row["p99Us"] = sorted[Int(ceil(count * 0.99)) - 1]
    return row
}

private func echoes(_ host: String, _ port: Int32, _ socks: Int32, _ output: inout JSON) throws {
    let fd = echo_connect(host, port, socks)
    guard fd >= 0 else { throw Failure("echo.connect") }
    defer { close(fd) }
    let token = UInt64.random(in: .min ... .max)
    var sequence: UInt64 = 0
    func exchange() throws {
        sequence += 1
        switch echo_block(fd, token, sequence) {
        case ECHO_OK: return
        case ECHO_TIMEOUT: throw Failure("timeout.echo")
        case ECHO_PAYLOAD: throw Failure("echo.payload")
        default: throw Failure("echo.transport")
        }
    }
    for _ in 0..<5 { try exchange() }
    output["warmupExchanges"] = sequence
    for (mode, interval) in [("paced", 25.0), ("burst", 0.0)] {
        var times = [Double](), maxLateness = 0.0, lastReply = 0.0
        times.reserveCapacity(16384)
        let before = resources(), started = instant()
        repeat {
            let begin = instant()
            if interval > 0 {
                maxLateness = max(maxLateness, begin - started - Double(times.count) * interval)
            }
            try exchange()
            lastReply = instant()
            times.append((lastReply - begin) * 1000)
            if interval > 0 {
                let left = started + Double(times.count) * interval - instant()
                if left > 0 { Thread.sleep(forTimeInterval: left / 1000) }
            }
        } while instant() - started < 4000
        var result = try window(before, started, times: times)
        if interval > 0 {
            result["maxLatenessMs"] = maxLateness
            result["lastReplyMs"] = lastReply - started
        }
        output[mode] = result
    }
}
#endif

private func profile(_ input: JSON, _ socks: Int, _ mesh: Bool) throws -> Data {
    var cfg: JSON = ["mixed-port": socks, "bind-address": "127.0.0.1", "allow-lan": false,
                     "mode": "rule", "ipv6": true, "log-level": "silent", "tun": ["enable": false],
                     "rules": ["MATCH,DIRECT"], "dns": ["enable": false]]
    if mesh {
        cfg["rules"] = ["MATCH,REJECT"]
        cfg["dns"] = ["enable": true, "ipv6": true, "nameserver": ["system"]] as JSON
        cfg["mesh"] = ["tailscale": ["enable": true, "accept-routes": true, "state-dir": "identity",
                                    "hostname": input["hostname"] as! String,
                                    "control-url": input["controlURL"] as? String ?? ""] as JSON]
    } else if var node = input["node"] as? JSON {
        node["name"] = "fixed"
        node["udp"] = true
        cfg["proxies"] = [node]
        cfg["rules"] = ["MATCH,fixed"]
    }
    return try JSONSerialization.data(withJSONObject: cfg)
}

func simulator(_ input: JSON, _ output: inout JSON) throws {
    let home = documents.appendingPathComponent("core")
    let phase = input["phase"] as? String ?? "bench"
    let mesh = ["join", "resume", "cleanup"].contains(phase)
    let socks = input["socks"] as? Int ?? 0
    let started = instant()
    #if PROBE_CONCORD || PROBE_MIHOMO
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let body = try profile(input, socks, mesh)
    #endif
    #if PROBE_CONCORD
    for name in ["GEOIP.metadb", "GEOSITE.dat"] {
        let dest = home.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.copyItem(at: Bundle.main.bundleURL.appendingPathComponent(name), to: dest)
        }
    }
    let rpc = RPC()
    defer { rpc.close() }
    try rpc.open(home, input, &output)
    let path = home.appendingPathComponent("probe.yaml")
    try body.write(to: path, options: .atomic)
    defer { try? FileManager.default.removeItem(at: path) }
    try rpc.call("config.apply", ["source": ["whole": ["path": path.path]]])
    let beforeStart = resources(), engineStart = instant()
    try rpc.call("engine.start")
    var preserve = false
    defer {
        if mesh && !preserve {
            do { try rpc.logout(); output["logout"] = true } catch { output["logout"] = false }
        }
        do { try rpc.call("engine.stop"); output["stopped"] = true } catch { output["stopped"] = false }
    }
    output["startMs"] = instant() - started
    if mesh {
        if phase == "resume" && input["benchmark"] as? Bool == true {
            output["engineStart"] = try window(beforeStart, engineStart)
            try rpc.firstDemand(input, &output)
        }
        let identity = try rpc.join(input, &output)
        if phase == "cleanup" { return }
        let file = home.appendingPathComponent("node-id")
        if phase == "resume" {
            guard try String(contentsOf: file, encoding: .utf8) == identity else { throw Failure("identity.changed") }
            output["persistedIdentity"] = true
        }
        try rpc.checkPeer(input, socks, &output)
        if phase == "join" {
            try Data(identity.utf8).write(to: file, options: .atomic)
            preserve = true
        }
        let stats = try rpc.call("core.stats", ["view": "detail"])
        output["goBytes"] = (stats["tailscale"] as? JSON)?["goBytes"]
        return
    }
    #elseif PROBE_MIHOMO
    guard ProbeStart(home.path, String(decoding: body, as: UTF8.self)) == 0 else { throw Failure("mihomo.start") }
    defer {
        var up: Int64 = 0, down: Int64 = 0, heap: Int64 = 0
        ProbeFinish(&up, &down, &heap)
        output["goHeapBytes"] = heap
        recordTraffic(up, down, &output)
    }
    output["startMs"] = instant() - started
    #endif
    if phase == "smoke" { return }
    let endpoint = try Endpoint(input, socks)
    if socks > 0 {
        var closed = endpoint
        closed.socks = Int32(input["closed"] as! Int)
        guard closed.fresh().status == 1 else { throw Failure("fallback") }
        output["closedPortRejected"] = true
    }
    try benchmark(endpoint, quick: input["quick"] as? Bool == true, &output)
    #if PROBE_CONCORD
    let bytes = try rpc.call("traffic.watch")["snapshot"] as? JSON
    recordTraffic(bytes?["totalUp"] as? Int64 ?? 0, bytes?["totalDown"] as? Int64 ?? 0, &output)
    #endif
}

private func recordTraffic(_ up: Int64, _ down: Int64, _ output: inout JSON) {
    output["proxyUp"] = up
    output["proxyDown"] = down
    if up < Int64(output["uploadBytes"] as? Int ?? 1) || down < Int64(output["downloadBytes"] as? Int ?? 1) {
        output["failure"] = "proxy.counters"
    }
}
#endif
