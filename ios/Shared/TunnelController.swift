import Foundation
import NetworkExtension

extension NEVPNStatus {
    var active: Bool { self == .connected || self == .reasserting }
    var idle: Bool { self == .invalid || self == .disconnected }
    var wireName: String {
        if active { return "connected" }
        if idle { return "disconnected" }
        return self == .connecting ? "connecting" : "disconnecting"
    }
}

enum VPNError: LocalizedError {
    case unavailable, notConfigured, failed, timedOut

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The iOS Simulator cannot run a VPN. Use a physical iPhone or iPad."
        case .notConfigured: return "Start the VPN in FlClash once first."
        case .failed: return "The VPN stopped before it finished connecting."
        case .timedOut: return "The VPN did not finish changing state."
        }
    }
}

@MainActor
final class VPNRequests {
    private(set) var pending: Task<Void, Error>?
    private var requested: Bool?
    private(set) var revision = 0

    func submit(_ wanted: Bool, operation: @escaping (Int) async throws -> Void) -> Task<Void, Error> {
        if requested == wanted, let pending { return pending }
        revision += 1
        let id = revision
        requested = wanted
        let task = Task { [pending] in
            defer {
                if id == revision { self.pending = nil; requested = nil }
            }
            _ = await pending?.result
            try check(id)
            try await operation(id)
        }
        pending = task
        return task
    }

    func check(_ id: Int) throws {
        guard id == revision else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

@MainActor
final class TunnelController {
    private let providerID: String
    private let requests = VPNRequests()
    private var submittedStart = false
    private(set) var manager: NETunnelProviderManager?

    init(appID: String) { providerID = appID + ".tunnel" }

    func load() async throws -> NETunnelProviderManager? {
        #if targetEnvironment(simulator)
        return nil
        #else
        let saved = try await NETunnelProviderManager.loadAllFromPreferences()
        let own = saved.filter { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID }
        let current = own.first { !$0.connection.status.idle } ?? own.first
        manager = current
        return current
        #endif
    }

    func status() async throws -> NEVPNStatus {
        while let pending = requests.pending { _ = await pending.result }
        guard let connection = try await load()?.connection else { return .disconnected }
        while !connection.status.idle && !connection.status.active {
            try await waitForTransition(connection, starting: connection.status == .connecting)
        }
        return connection.status
    }

    func request(_ wanted: Bool, configure: (() throws -> Void)? = nil) async throws {
        try await requests.submit(wanted) { id in
            try await self.reconcile(wanted, id: id, configure: configure)
        }.value
    }

    private func reconcile(_ wanted: Bool, id: Int, configure: (() throws -> Void)?) async throws {
        #if targetEnvironment(simulator)
        if wanted { throw VPNError.unavailable }
        #else
        let saved = try await load()
        try requests.check(id)
        if saved == nil {
            guard wanted else { return }
            guard configure != nil else { throw VPNError.notConfigured }
        }
        let vpn = saved ?? NETunnelProviderManager()
        if wanted { try configure?() }
        if saved == nil {
            let settings = NETunnelProviderProtocol()
            settings.providerBundleIdentifier = providerID
            settings.serverAddress = "FlClash"
            vpn.protocolConfiguration = settings
            vpn.localizedDescription = "FlClash"
        }
        if saved == nil || (wanted && !vpn.isEnabled) || vpn.isOnDemandEnabled || vpn.onDemandRules?.isEmpty == false {
            if wanted { vpn.isEnabled = true }
            vpn.isOnDemandEnabled = false
            vpn.onDemandRules = nil
            try await vpn.saveToPreferences()
            try requests.check(id)
            try await vpn.loadFromPreferences()
            try requests.check(id)
        }
        manager = vpn
        let connection = vpn.connection
        if !wanted {
            if submittedStart || !connection.status.idle { connection.stopVPNTunnel() }
            submittedStart = false
            try await waitForTransition(connection, starting: false, revision: id)
            return
        }
        if connection.status == .disconnecting {
            try await waitForTransition(connection, starting: false, revision: id)
        }
        if connection.status.active { return }
        if connection.status != .connecting {
            try configure?()
            try connection.startVPNTunnel()
        }
        submittedStart = true
        defer { if id == requests.revision { submittedStart = false } }
        do {
            try await waitForTransition(connection, starting: true, revision: id)
        } catch VPNError.timedOut {
            if id == requests.revision { connection.stopVPNTunnel() }
            throw VPNError.timedOut
        }
        #endif
    }

    private func waitForTransition(_ connection: NEVPNConnection, starting: Bool, revision id: Int? = nil) async throws {
        let start = ContinuousClock.now
        let deadline = start + (starting || id == nil ? .seconds(60) : .seconds(15))
        var began = false
        while true {
            if let id { try requests.check(id) }
            let status = connection.status
            if starting ? status.active : status.idle { return }
            if id == nil, starting ? status.idle : status.active { return }
            if !status.idle { began = true }
            if starting && status.idle && (began || ContinuousClock.now - start > .seconds(1)) {
                throw await Self.lastError(connection) ?? VPNError.failed
            }
            guard ContinuousClock.now < deadline else { throw VPNError.timedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func lastError(_ connection: NEVPNConnection) async -> Error? {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
        }
    }
}
