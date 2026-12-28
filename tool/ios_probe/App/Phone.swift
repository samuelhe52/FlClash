#if !targetEnvironment(simulator)
import CryptoKit
import Network
import SwiftUI
import UniformTypeIdentifiers

private let off = "VPN off", a = "FlClash", b = "Clash Mi"
private let bytesPerMiB = 1 << 20

private enum Mode: String, CaseIterable {
    case throughput, routes, startup, recovery, active, locked
    var energy: Bool { self == .active || self == .locked }
    var sequence: [String] {
        if energy { return Array(repeating: [off, a, b, b, a, off], count: 2).flatMap { $0 } }
        if self == .throughput { return [off] + Array(repeating: [a, b, b, a, b, a, a, b], count: 2).flatMap { $0 } }
        return [a, b, b, a]
    }
    var payload: Int { self == .throughput ? 20 : self == .active ? 75 : 0 }
}

private final class Link: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var current = "offline"
    private var generation = 0
    var snapshot: (String, Int) { lock.withLock { (current, generation) } }
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wifi = path.usesInterfaceType(.wifi), cell = path.usesInterfaceType(.cellular)
            let next = path.status != .satisfied || wifi == cell ? "offline" : wifi ? "wifi" : "cellular"
            lock.withLock {
                if next != self.current { self.generation += 1; self.current = next }
            }
        }
        monitor.start(queue: DispatchQueue(label: "probe.network"))
    }
    deinit { monitor.cancel() }
}

private func target(_ cfg: JSON, _ network: String, _ client: String) throws -> Endpoint {
    guard let exits = cfg[network] as? JSON else { throw Failure("missingNetwork") }
    let direct = try validated(exits, "directExit"), proxy = try validated(exits, "proxyExit")
    guard direct != proxy else { throw Failure("indistinguishableExits") }
    var data = cfg
    data["expected"] = client == off ? direct : proxy
    return try Endpoint(data)
}

private func runTrial(_ mode: Mode, _ link: Link, _ network: String, _ cfg: JSON, _ client: String,
                      _ endpoint: Endpoint, _ checkPower: () -> Bool) -> JSON {
    measured { row in
        let initial = link.snapshot
        func checkPath() throws {
            let state = link.snapshot
            if state.0 != network || state.1 != initial.1 { throw Failure("pathChanged") }
        }
        switch mode {
        case .throughput:
            try benchmark(endpoint, quick: false, &row, guardPath: checkPath)
        case .startup, .recovery:
            let start = instant()
            var attempts = 0
            while instant() - start < 90000 {
                if link.snapshot.0 == network {
                    attempts += 1
                    if endpoint.fresh().status == 0 {
                        row[mode == .startup ? "readyMs" : "recoveryMs"] = instant() - start
                        row["attempts"] = attempts
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            row["attempts"] = attempts
            throw Failure("timeout.transition")
        case .routes:
            try checkPath()
            guard endpoint.fresh().status == 0 else { throw Failure("exit") }
            row["exit"] = true
            if let v6 = cfg["v6"] as? JSON {
                let alternate = try target(v6, network, client)
                guard alternate.host.contains(":"), alternate.fresh().status == 0 else { throw Failure("ipv6Exit") }
                row["ipv6Exit"] = true
            } else { row["ipv6Exit"] = "notConfigured" }
            guard let mesh = cfg["mesh"] as? JSON else { throw Failure("missingMeshServices") }
            if let local = cfg["local"] as? JSON {
                guard try Endpoint(local).fresh().status == 0 else { throw Failure("lanExit") }
                row["lanExit"] = true
            } else { row["lanExit"] = "notConfigured" }
            try checkPath()
            try routes(mesh, 0, &row)
            try checkPath()
        case .active:
            let start = instant()
            for tick in 1...600 {
                try checkPath()
                guard checkPower() else { throw Failure("powerControls") }
                guard endpoint.fresh(down: 128 << 10).status == 0 else { throw Failure("powerTransfer") }
                let wait = start + Double(tick * 1000) - instant()
                guard wait > 0 else { throw Failure("missedPacing") }
                Thread.sleep(forTimeInterval: wait / 1000)
            }
            row["downloadBytes"] = 75 * bytesPerMiB
        case .locked: throw Failure("idleRequiresLock")
        }
    }
}

@MainActor private final class Session: ObservableObject {
    let file = documents.appendingPathComponent("results.json")
    let link = Link()
    @Published var mode = Mode.throughput
    @Published var network = "wifi"
    @Published var signal = "strong"
    @Published var radio = "Wi-Fi"
    @Published var message = "Import a private test settings JSON. No VPN is managed by this app."
    @Published var busy = false
    @Published var confirmed = false
    @Published var rows = [JSON]()
    @Published var settings: JSON?
    private var lockWindow: LockedEnergy?
    private var backgrounded = false
    private var began: Date?
    private var battery: Float = -1
    private var brightness: CGFloat = 0
    private var invalid = false
    private var conditionID = ""
    private var initialLink = 0
    private var selected: [JSON] { rows.filter { $0["network"] as? String == network && $0["mode"] as? String == mode.rawValue } }
    var next: String? {
        let n = selected.count, sequence = mode.sequence
        return n < sequence.count ? sequence[n] : nil
    }
    var progress: String { "\(selected.count) of \(mode.sequence.count) recorded · \(mode.payload) MiB next (plus protocol overhead)" }

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? JSON,
                  let past = obj["rows"] as? [JSON] else {
                message = "Unreadable ledger. Export it before reinstalling."
                busy = true
                return
            }
            rows = past
            conditionID = rows.first?["conditions"] as? String ?? ""
        }
    }

    func load(_ url: URL) {
        settings = nil
        confirmed = false
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            guard let cfg = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? JSON,
                  cfg["node"] == nil, cfg["authKey"] == nil else { throw Failure("settings") }
            for network in ["wifi", "cellular"] { _ = try target(cfg, network, a) }
            for key in ["flVersion", "miVersion"] {
                let version = try validated(cfg, key)
                guard version.range(of: #"^[0-9]+(\.[0-9]+){1,4}$"#, options: .regularExpression) != nil
                else { throw Failure("versions") }
            }
            for key in ["profileRevision", "nodeAlias", "dnsMode", "transport"] { _ = try validated(cfg, key) }
            let bytes = try JSONSerialization.data(withJSONObject: cfg, options: .sortedKeys)
            let digest = Data(SHA256.hash(data: bytes)).base64EncodedString()
            guard rows.isEmpty || conditionID == digest else { throw Failure("differentExperiment") }
            conditionID = digest
            settings = cfg
            message = "Settings accepted. Keep both installed clients on the same fixed node and DNS policy."
        } catch { message = "Settings rejected. Check both exits, versions and experiment identity." }
    }

    func save() throws {
        let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
        try data.write(to: file, options: [.atomic, .completeFileProtection])
    }

    var validPower: Bool {
        let p = ProcessInfo.processInfo
        return !invalid && UIDevice.current.batteryState == .unplugged && UIDevice.current.batteryLevel >= 0 &&
            !p.isLowPowerModeEnabled && p.thermalState == .nominal && UIScreen.main.brightness == brightness
    }

    func start() {
        guard let settings, let client = next, !busy, confirmed else { return }
        do {
            let path = link.snapshot
            initialLink = path.1
            guard mode == .recovery ? (path.0 != network && path.0 != "offline") : path.0 == network,
                  (network == "wifi") == (radio == "Wi-Fi") else { throw Failure("checkNetworkAndRadio") }
            let endpoint = try target(settings, network, client)
            let used = selected.reduce(0) { $0 + ($1["reservedMiB"] as? Int ?? 0) }
            let maxMiB = mode == .active ? 900 : 340
            guard used + mode.payload <= maxMiB else { throw Failure("payloadLimit") }
            invalid = false
            brightness = UIScreen.main.brightness
            if mode.energy {
                guard network == "wifi", validPower else { throw Failure("unplugAndCoolOnWiFi") }
            }
            let p = ProcessInfo.processInfo
            var row: JSON = ["platform": "phone", "network": network, "mode": mode.rawValue, "client": client,
                             "conditions": conditionID, "reservedMiB": mode.payload, "index": selected.count,
                             "signal": signal, "radio": radio, "failure": "interrupted", "os": p.operatingSystemVersionString,
                             "thermal": p.thermalState.rawValue, "lowPower": p.isLowPowerModeEnabled,
                             "started": Date().timeIntervalSince1970, "processScope": "neutralClient"]
            row["flVersion"] = settings["flVersion"]
            row["miVersion"] = settings["miVersion"]
            if mode.energy { row["brightness"] = brightness }
            rows.append(row)
            do { try save() } catch { rows.removeLast(); throw Failure("ledgerWrite") }
            busy = true
            confirmed = false
            if mode.energy || mode == .startup || mode == .recovery {
                let baseline = try target(settings, path.0, mode == .startup ? off : client)
                message = "Checking the initial exit…"
                DispatchQueue.global(qos: .userInitiated).async {
                    let verified = baseline.fresh().status == 0
                    DispatchQueue.main.async {
                        if verified && self.link.snapshot.1 == self.initialLink {
                            self.begin(settings, client, endpoint)
                        } else { self.finish(["failure": "initialExit"]) }
                    }
                }
            } else { begin(settings, client, endpoint) }
        } catch let error as Failure { message = error.reason }
        catch { message = "Cannot reserve this trial." }
    }

    private func begin(_ settings: JSON, _ client: String, _ endpoint: Endpoint) {
        began = Date()
        if mode == .locked {
            let start = ContinuousClock.now
            lockWindow = LockedEnergy(began: start)
            if !UIApplication.shared.isProtectedDataAvailable {
                invalid = true
                return
            }
            if invalid || UIApplication.shared.applicationState != .active {
                finish(["failure": "unconfirmedLockWindow"])
                return
            }
            message = "Lock within 30 seconds. Unlock after 30 minutes, within 60 seconds. No probes while locked."
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                if self.lockWindow?.began == start, UIApplication.shared.applicationState == .active {
                    self.finish(["failure": "unconfirmedLockWindow"])
                }
            }
            return
        }
        battery = UIDevice.current.batteryLevel
        message = mode == .recovery ? "Switch networks now." : mode == .startup ? "Enable the selected VPN now." : "Running…"
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.global(qos: .userInitiated).async { [mode, link, network] in
            let result = runTrial(mode, link, network, settings, client, endpoint) {
                DispatchQueue.main.sync { self.validPower }
            }
            DispatchQueue.main.async { self.finish(result) }
        }
    }

    func stateChanged(_ phase: ScenePhase) {
        guard busy, began != nil else { return }
        if mode == .locked {
            if phase == .background { backgrounded = true }
            if phase == .active && backgrounded { finish(["failure": "unconfirmedLockWindow"]) }
        } else if phase == .background && (mode.energy || mode == .throughput) { invalid = true }
    }

    func locked() {
        guard busy, mode == .locked else { return }
        if lockWindow == nil || !validPower { invalid = true }
        lockWindow?.lock(at: .now, battery: UIDevice.current.batteryLevel)
    }

    func unlocked() {
        guard let lockWindow else { return }
        guard let measurement = lockWindow.unlock(at: .now, battery: UIDevice.current.batteryLevel) else {
            finish(["failure": "unconfirmedLockWindow"])
            return
        }
        finish(["lockedSeconds": measurement.seconds], energy: measurement)
    }
    func controlChanged() { if busy && mode.energy { invalid = true } }

    func finish(_ result: JSON, energy: LockedEnergy.Measurement? = nil) {
        UIApplication.shared.isIdleTimerDisabled = false
        var row = rows.removeLast()
        row.removeValue(forKey: "failure")
        row.merge(result) { _, new in new }
        row["thermalEnd"] = ProcessInfo.processInfo.thermalState.rawValue
        var measurement = energy
        if mode == .active, let started = began {
            measurement = .init(seconds: Date().timeIntervalSince(started), start: battery, end: UIDevice.current.batteryLevel)
        }
        if let measurement {
            if validPower && link.snapshot.1 == initialLink && measurement.seconds > 0 {
                row["batteryPctPerHour"] = measurement.percentPerHour
                row["batteryStartPct"] = measurement.start * 100
                row["batteryEndPct"] = measurement.end * 100
            } else { row["failure"] = "powerControls" }
            row["durationMs"] = measurement.seconds * 1000
        } else if invalid && !mode.energy { row["failure"] = "backgrounded" }
        rows.append(row)
        began = nil
        backgrounded = false
        lockWindow = nil
        do {
            try save()
            busy = false
            message = row["failure"] as? String ?? "Trial recorded."
        } catch { message = "Could not save. The trial remains reserved as interrupted." }
    }
}

@main struct Phone: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var session = Session()
    @State private var importing = false
    var body: some Scene {
        WindowGroup {
            Form {
                Section("Isolated VPN comparison") {
                    Button("Import private settings") { importing = true }
                    Picker("Trial", selection: $session.mode) {
                        ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Target network", selection: $session.network) {
                        Text("Wi-Fi").tag("wifi"); Text("Cellular").tag("cellular")
                    }
                    Picker("Target radio", selection: $session.radio) {
                        ForEach(["Wi-Fi", "LTE", "5G"], id: \.self) { Text($0) }
                    }
                    Picker("Signal band", selection: $session.signal) {
                        ForEach(["weak", "medium", "strong"], id: \.self) { Text($0) }
                    }
                }.disabled(session.busy)
                Section(session.progress) {
                    if session.busy, let current = session.rows.last?["client"] as? String {
                        Text("Current: \(current)")
                    } else if let next = session.next {
                        Text("Next: \(next)").font(.headline)
                        if session.mode == .startup { Text("Begin with VPN off. Start timing here, then enable the VPN in Control Center.") }
                        if session.mode == .recovery { Text("Start on the opposite network, then switch via Control Center. Timing includes the manual action.") }
                        if session.mode.energy { Text("Unplug, cool to nominal, keep brightness fixed, and disconnect Xcode. Measure the whole phone.") }
                        Toggle("I confirm client, network, signal and payload allowance", isOn: $session.confirmed)
                        Button("Run trial", action: session.start).disabled(!session.confirmed || session.settings == nil)
                    } else { Text("Sequence complete") }
                }.disabled(session.busy)
                Text(session.message)
                if !session.rows.isEmpty { ShareLink(item: session.file) { Text("Export measurements") } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                if case let .success(url) = result { session.load(url) }
            }
            .onChange(of: phase) { _, phase in session.stateChanged(phase) }
            .onChange(of: session.mode) { _, _ in session.confirmed = false }
            .onChange(of: session.network) { _, _ in session.confirmed = false }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in session.locked() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in session.unlocked() }
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in session.controlChanged() }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in session.controlChanged() }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in session.controlChanged() }
        }
    }
}
#endif
