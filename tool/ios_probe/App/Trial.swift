import Foundation

typealias JSON = [String: Any]
let documents: URL = {
    #if targetEnvironment(simulator)
    if let home = ProcessInfo.processInfo.environment["PROBE_HOME"] {
        return URL(fileURLWithPath: home, isDirectory: true)
    }
    #endif
    return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
}()
func instant() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }

struct Failure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

func validated(_ input: JSON, _ name: String) throws -> String {
    guard let text = input[name] as? String, !text.isEmpty, text.utf8.count < 254,
          !text.contains(where: { $0.isWhitespace || $0.isNewline || $0.asciiValue == nil || $0.asciiValue! < 33 })
    else { throw Failure("invalid." + name) }
    return text
}

func portNumber(_ input: JSON, _ name: String) throws -> Int32 {
    guard let value = input[name] as? Int, (1...65535).contains(value) else { throw Failure("invalid." + name) }
    return Int32(value)
}

struct Endpoint {
    let host, token, pin, expected: String
    let port: Int32
    var socks: Int32

    init(_ input: JSON, _ socks: Int = 0) throws {
        host = try validated(input, "host")
        token = try validated(input, "token")
        pin = try validated(input, "pin")
        expected = try validated(input, "expected")
        port = try portNumber(input, "port")
        self.socks = Int32(socks)
    }

    func send(_ stream: UnsafeMutableRawPointer?, down: Int = 1, up: Int = 0) -> Timing {
        request(stream, host, port, socks, pin, expected, token, Int32(down), Int32(up))
    }

    func fresh(down: Int = 1, up: Int = 0) -> Timing {
        let stream = channel()
        defer { dispose(stream) }
        return send(stream, down: down, up: up)
    }
}

private func packets(_ host: String, _ port: Int32, _ socks: Int32, _ expected: String, _ count: Int,
                     _ output: inout JSON) throws -> Bool {
    var times = [Double](repeating: -1, count: count)
    var first = -1.0
    let status = datagrams(host, port, socks, expected, Int32(count), &times, &first)
    guard status == 0 || status == 2 else { throw Failure(status == 3 ? "udp.exit" : "udp.transport") }
    if first >= 0 { output["udpFirstMs"] = first }
    output["udpMs"] = times
    return status == 0
}

func routes(_ input: JSON, _ socks: Int, _ output: inout JSON, packetsPerWindow: Int = 100) throws {
    let name = try validated(input, "peer"), ip = try validated(input, "ip")
    let port = try portNumber(input, "port"), udpPort = try portNumber(input, "udpPort")
    let banner = input["banner"] as? Bool == true
    let ipv6 = input["ipv6"] == nil ? nil : try validated(input, "ipv6")
    var destinations = [(String, String, Int32)]()
    for key in socks > 0 ? ["subnet"] : ["subnet", "lan"] {
        guard input[key] != nil else { output[key] = "notConfigured"; continue }
        destinations.append((key, try validated(input, key), try portNumber(input, key + "Port")))
    }
    let nameMatches = socks != 0 || resolves(name, ip)
    if socks == 0 { output["systemDNS"] = nameMatches }
    let udpStart = instant()
    let coldCount = input["discoveryFirst"] as? Bool == false ? 300 : packetsPerWindow
    let coldOK = try packets(ip, udpPort, Int32(socks), "", coldCount, &output)
    output["coldWindowMs"] = instant() - udpStart
    if let cold = output.removeValue(forKey: "udpMs") as? [Double] {
        output["coldUdpMs"] = cold
        output["coldLost"] = cold.filter { $0 < 0 }.count
        output["udpReadyMs"] = output.removeValue(forKey: "udpFirstMs")
    }
    var failed: String? = nameMatches ? nil : "systemDNS"
    for (key, address) in [("tcpIPv4", ip), ("tcpIPv6", ipv6), ("tcpName", name)] {
        if key == "tcpName" && !nameMatches { output[key] = "dns"; continue }
        guard let address else { output[key] = "notConfigured"; continue }
        let start = instant()
        let result = tcp_check(address, port, Int32(socks), banner)
        output[key + "Ms"] = instant() - start
        if result != 0 { failed = failed ?? key }
        output[key] = ["ok", "connect", "echo"][Int(result)]
    }
    let steadyOK = try packets(ip, udpPort, Int32(socks), "", packetsPerWindow, &output)
    for (key, target, targetPort) in destinations {
        let result = tcp_check(target, targetPort, Int32(socks), input[key + "Banner"] as? Bool == true)
        if result == 0 {
            output[key] = true
        } else {
            let reason = result == 1 ? "connect" : "echo"
            output[key] = reason
            failed = failed ?? key + "." + reason
        }
    }
    guard coldOK && steadyOK else { throw Failure("udp.timeout") }
    if let failed { throw Failure(failed) }
}

private let failures = ["ok", "connect", "timeout", "tls", "io", "http", "wrongExit"]

private func sample(_ timing: Timing, _ group: String) -> JSON {
    var row: JSON = ["kind": group, "status": failures[Int(timing.status)], "totalMs": timing.total]
    if timing.status == 0 {
        row["firstMs"] = timing.first
        if timing.connect > 0 {
            row["connectMs"] = timing.connect
            row["tlsMs"] = timing.tls
            if timing.dns > 0 { row["resolveMs"] = timing.dns }
        }
    }
    return row
}

private final class Streams: @unchecked Sendable {
    let lock = NSLock()
    var completed = [Timing]()
    func finish(_ timing: Timing) { lock.withLock { completed.append(timing) } }
}

func benchmark(_ endpoint: Endpoint, quick: Bool, _ output: inout JSON,
               guardPath: () throws -> Void = {}) throws {
    output["protocol"] = "HTTP/1.1"
    output["dnsPolicy"] = endpoint.socks == 0 ? "getaddrinfo" : "SOCKS5"
    var samples = [JSON]()
    defer { output["samples"] = samples }
    try guardPath()
    let warm = endpoint.fresh()
    samples.append(sample(warm, "warmup"))
    guard warm.status == 0 else { throw Failure("warmup." + failures[Int(warm.status)]) }
    output["readyMs"] = warm.total + (output["startMs"] as? Double ?? 0)
    let repetitions = quick ? 2 : 15
    for _ in 0..<repetitions {
        let t = endpoint.fresh()
        samples.append(sample(t, "fresh"))
        guard t.status == 0 else { throw Failure("fresh." + failures[Int(t.status)]) }
    }
    let stream = channel()
    defer { dispose(stream) }
    let prime = endpoint.send(stream)
    samples.append(sample(prime, "prime"))
    guard prime.status == 0 else { throw Failure("reuse.prime") }
    for _ in 0..<repetitions {
        let t = endpoint.send(stream)
        samples.append(sample(t, "reused"))
        guard t.status == 0 else { throw Failure("reuse." + failures[Int(t.status)]) }
    }
    try guardPath()
    guard try packets(endpoint.host, endpoint.port, endpoint.socks, endpoint.expected, quick ? 5 : 100, &output)
    else { throw Failure("udp.timeout") }
    var downloaded = 0, uploaded = 0
    for upload in [false, true] {
        for concurrency in [1, 4] {
            try guardPath()
            let batch = DispatchGroup(), results = Streams()
            let total = (upload ? 2 : 8) * (quick ? 16384 : 1048576)
            let piece = total / concurrency
            let kind = (upload ? "upload" : "download") + String(concurrency)
            let started = instant()
            for _ in 0..<concurrency {
                DispatchQueue.global(qos: .userInitiated).async(group: batch) {
                    results.finish(endpoint.fresh(down: upload ? 0 : piece, up: upload ? piece : 0))
                }
            }
            let probe = DispatchGroup(), loaded = Streams()
            DispatchQueue.global(qos: .userInitiated).async(group: probe) {
                loaded.finish(endpoint.fresh())
            }
            batch.wait()
            let duration = instant() - started
            probe.wait()
            samples.append(contentsOf: loaded.completed.map { sample($0, "loaded") })
            samples.append(contentsOf: results.completed.map { sample($0, kind) })
            guard results.completed.allSatisfy({ $0.status == 0 }) && loaded.completed.first?.status == 0
            else { throw Failure(kind) }
            output[kind + "Mbps"] = Double(total * 8) / duration / 1000
            if upload { uploaded += total } else { downloaded += total }
        }
    }
    output["uploadBytes"] = uploaded
    output["downloadBytes"] = downloaded
    try guardPath()
}

func measured(_ body: (inout JSON) throws -> Void) -> JSON {
    let p = ProcessInfo.processInfo, initial = resources(), start = instant()
    #if targetEnvironment(simulator)
    let queue = DispatchQueue(label: "probe.footprint")
    let timer = DispatchSource.makeTimerSource(queue: queue)
    var peak = initial.footprint
    let samplePeak = p.environment["PROBE_ECHO"] != "1"
    if samplePeak { timer.schedule(deadline: .now(), repeating: .milliseconds(100)) }
    timer.setEventHandler { peak = max(peak, resources().footprint) }
    timer.resume()
    var warnings = 0
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
    pressure.setEventHandler { warnings += 1 }
    pressure.resume()
    #endif
    var row: JSON = ["os": p.operatingSystemVersionString, "arch": "arm64", "thermal": p.thermalState.rawValue,
                     "lowPower": p.isLowPowerModeEnabled, "initialBytes": initial.footprint]
    do { try body(&row) }
    catch let e as Failure { row["failure"] = e.reason }
    catch { row["failure"] = "inputOrStorage" }
    let end = resources()
    #if targetEnvironment(simulator)
    timer.cancel()
    pressure.cancel()
    if samplePeak { row["peakBytes"] = queue.sync { max(peak, end.footprint) } }
    row["memoryPressureEvents"] = queue.sync { warnings }
    #endif
    row["finalBytes"] = end.footprint
    row["cpuMs"] = end.cpu - initial.cpu
    if end.wakeups >= initial.wakeups { row["wakeups"] = end.wakeups - initial.wakeups }
    row["durationMs"] = instant() - start
    row["thermalEnd"] = p.thermalState.rawValue
    return row
}
