import Foundation
import Network
import NetworkExtension
import os

actor TunnelRun {
    enum Event {
        case path(Uplink?), wake, rpc(Object), loss, published, pressure(Int32)
    }

    private let provider: PacketTunnelProvider
    private let home: URL
    private let plan: TunnelPlan
    private var options: TunnelOptions
    private let stream: AsyncStream<Event>
    nonisolated let events: AsyncStream<Event>.Continuation
    private let core: CoreSession
    private let monitor = Uplink.monitor()
    private let monitorQueue = DispatchQueue(label: "tunnel.path")
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FlClash", category: "vpn")
    private var lease: TunnelLease?
    private var resolver: SystemResolver?
    private var worker: Task<Void, Never>?
    private var listener: CoreListener?
    private var pressure: DispatchSourceMemoryPressure?
    private var initialized = false
    private var startedAt = 0
    private var peak: UInt64 = 0
    private var stateSub = 0
    private var meshSub = 0
    private var coreIPv6 = false
    private var meshRoutes = Set<CIDR>()
    private var network = PhysicalNetwork()
    private var installed: RoutePlan?
    private var activePlan: TunnelPlan
    private var closing = false

    init(provider: PacketTunnelProvider) throws {
        self.provider = provider
        lease = try TunnelLease(container: Shared.container())
        home = try Shared.home()
        plan = try TunnelPlan.load(home: home)
        options = try TunnelOptions.decode(plan.options)
        activePlan = plan
        let (stream, events) = AsyncStream<Event>.makeStream()
        self.stream = stream
        self.events = events
        try Tailnet.configure()
        core = try CoreSession(onEvent: { events.yield(.rpc($0)) }, onLoss: { events.yield(.loss) })
    }

    func start() async throws {
        let resolver = try SystemResolver()
        self.resolver = resolver
        try await core.call("core.hello", [
            "protocol": ["min": 1, "max": 1], "client": ["name": "flclash-tunnel", "version": "1"],
        ])
        try await core.call("core.init", ["home": home.path])
        initialized = true
        try Task.checkCancellation()
        try await core.call("network.update", ["dnsServers": [resolver.address]])
        try Task.checkCancellation()
        try await core.call("config.apply", ["source": ["replay": Object()]], timeout: 45)
        try Task.checkCancellation()
        let general = try await core.call("config.general")
        guard general["fellBack"] as? Bool != true, try TunnelPlan.load(home: home) == plan else {
            throw CoreError("The saved VPN profile could not be replayed.")
        }
        coreIPv6 = general["ipv6"] as? Bool == true
        try await core.call("engine.start")
        try await watchState()
        try await watchMesh()
        _ = network.observe(await Uplink.current())
        try Task.checkCancellation()
        try await updateSettings()
        try Task.checkCancellation()
        try await core.startTun(options)
        listener = try CoreListener(path: Shared.container().appendingPathComponent("c.sock").path)
        startedAt = Int(Date().timeIntervalSince1970 * 1000)
        peak = flc_footprint()
        startMonitoring()
    }

    func interrupt() {
        if !closing { core.interrupt() }
    }

    func close() async {
        closing = true
        monitor.cancel()
        pressure?.cancel()
        events.finish()
        worker?.cancel()
        core.interrupt()
        listener?.stop()
        listener = nil
        await worker?.value
        worker = nil
        if initialized {
            await stop("tun.stop", timeout: 3)
            await stop("engine.stop", timeout: 12)
            // DNS listeners belong to the profile, not to engine.start. Never save the idle profile in the real home.
            let idle = FileManager.default.temporaryDirectory.appendingPathComponent("idle").path
            do {
                try await core.call("core.init", ["home": idle], timeout: 3)
                try await core.call("config.apply", ["source": ["fallback": ["reason": "VPN stopped"]]], timeout: 3)
            } catch { log.error("Failed to release VPN listeners: \(error.localizedDescription, privacy: .private)") }
        }
        core.close()
        resolver?.stop()
        resolver = nil
        lease = nil
    }

    private func stop(_ method: String, timeout: TimeInterval) async {
        do { try await core.call(method, timeout: timeout) }
        catch { log.error("\(method, privacy: .public) failed: \(error.localizedDescription, privacy: .private)") }
    }

    func reply(_ data: Data) async -> Data? {
        guard let listener else { return nil }
        let reply: Object
        switch data {
        case Data(Shared.messageSession.utf8):
            var session: Object = ["path": listener.path, "token": listener.token,
                                   "startedAt": startedAt, "options": plan.options]
            let state = try? await core.call("engine.state", ["credit": 0], timeout: 5, once: true)["snapshot"] as? Object
            guard self.listener === listener else { return nil }
            if state?["state"] as? String == "running", (state?["faults"] as? [Any])?.isEmpty != false,
               (try? TunnelPlan.load(home: home)) == activePlan {
                session["digest"] = activePlan.digest
            }
            reply = session
        case Data(Shared.messageMemory.utf8):
            let footprint = flc_footprint()
            peak = max(footprint, peak)
            reply = ["footprint": footprint, "peak": peak, "available": os_proc_available_memory()]
        case Data(Shared.messagePublish.utf8):
            guard let revision = try? TunnelPlan.load(home: home),
                  let updated = try? TunnelOptions.decode(revision.options) else { return nil }
            activePlan = revision
            options.tailscale = updated.tailscale
            options.acceptRoutes = updated.acceptRoutes
            events.yield(.published)
            reply = ["accepted": true]
        default:
            guard let request = try? JSONDecoder().decode(TailnetLogin.self, from: data) else { return nil }
            reply = ["accepted": Tailnet.login(request)]
        }
        return try? JSONSerialization.data(withJSONObject: reply)
    }

    private func startMonitoring() {
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: monitorQueue)
        pressure.setEventHandler { [weak pressure, events] in
            guard let pressure else { return }
            events.yield(.pressure(pressure.data.contains(.critical) ? 3 : 2))
        }
        self.pressure = pressure
        pressure.resume()
        monitor.pathUpdateHandler = { [events] path in events.yield(.path(Uplink(path))) }
        monitor.start(queue: monitorQueue)
        worker = Task {
            do {
                for await event in stream {
                    try Task.checkCancellation()
                    try await process(event)
                }
            } catch {
                if !Task.isCancelled { provider.cancelTunnelWithError(error) }
            }
        }
    }

    private func process(_ event: Event) async throws {
        switch event {
        case .wake:
            try await core.call("network.reset")
            try await core.call("dns.clearCache")
            try await move(to: Uplink(monitor.currentPath))
        case .path(let next): try await move(to: next)
        case .rpc(let params): try await consume(params)
        case .published: try await updateSettings()
        case .pressure(let level):
            peak = max(peak, flc_footprint())
            concord_memory_pressure(level)
        case .loss: throw CoreError("The VPN Core session ended.")
        }
    }

    private func move(to path: Uplink?) async throws {
        let changed = network.observe(path)
        guard path != nil else {
            if !provider.reasserting { provider.reasserting = true }
            return
        }
        if let changed, let resolver {
            try await core.call("network.update", ["interfaceChanged": changed, "dnsServers": [resolver.address]])
            try await updateSettings()
        }
        if provider.reasserting { provider.reasserting = false }
    }

    private func watchState() async throws {
        let result = try await core.call("events.watch", ["state": true, "credit": 0])
        guard let sub = result["sub"] as? Int else { throw CoreError("Could not watch the VPN configuration.") }
        stateSub = sub
        core.credit(sub)
    }

    private func watchMesh() async throws {
        let result = try await core.call("mesh.watch", ["network": "tailscale", "credit": 0])
        guard let sub = result["sub"] as? Int, let snapshot = result["snapshot"] as? Object else {
            throw CoreError("Could not watch Tailscale routes.")
        }
        meshSub = sub
        meshRoutes = try Tailnet.routes(snapshot)
        core.credit(sub)
    }

    private func consume(_ params: Object) async throws {
        guard let sub = params["sub"] as? Int, sub == stateSub || sub == meshSub else { return }
        let changes = params["data"] as? [Object] ?? []
        let resync = params["resync"] as? Bool == true
        defer { if !resync { core.credit(sub) } }
        if sub == meshSub {
            if resync { try await watchMesh() }
            else if let status = changes.last {
                let routes = try Tailnet.routes(status)
                guard routes != meshRoutes else { return }
                meshRoutes = routes
            }
        } else {
            if resync { try await watchState() }
            guard resync || changes.contains(where: { event in
                guard event["type"] as? String == "stateChanged", let change = event["change"] as? Object else { return false }
                return ["applied", "general"].contains(change["type"] as? String)
            }) else { return }
            let ipv6 = try await core.call("config.general")["ipv6"] as? Bool == true
            guard ipv6 != coreIPv6 else { return }
            coreIPv6 = ipv6
        }
        try await updateSettings()
    }

    private func updateSettings() async throws {
        let path = network.last
        let routes = try RoutePlan(options: options, ipv6: coreIPv6 && path?.routesIPv6 == true,
                                   peers: meshRoutes, local: path?.local ?? [])
        guard routes != installed else { return }
        try await provider.setTunnelNetworkSettings(routes.settings)
        installed = routes
    }
}
