import Flutter
import Network
import NetworkExtension
import WidgetKit

@MainActor
final class CorePlugin {
    private let channel: FlutterMethodChannel
    private let vpn = TunnelController(appID: Bundle.main.bundleIdentifier ?? "")
    private let monitor = NWPathMonitor()
    private var network = HostNetwork()
    private var observer: NSObjectProtocol?
    private let plans = Publisher()

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "com.follow.clash/ios_core", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            Task { @MainActor in
                do { result(try await self?.handle(call.method, call.arguments)) }
                catch VPNError.unavailable {
                    result(FlutterError(code: "vpn_unavailable", message: VPNError.unavailable.localizedDescription, details: nil))
                } catch {
                    result(FlutterError(code: "ios_core", message: error.localizedDescription, details: nil))
                }
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        monitor.cancel()
        channel.setMethodCallHandler(nil)
    }

    private func handle(_ method: String, _ arguments: Any?) async throws -> Any? {
        switch method {
        case "homePath": return try Shared.home().path
        case "startCore":
            guard concord_start(nil) == 0 else { throw CoreError("The Core did not start.") }
        case "systemDns": return Shared.systemDNS()
        case "watch": watch()
        case "checkVpnAvailability":
            #if targetEnvironment(simulator)
            throw VPNError.unavailable
            #else
            return nil
            #endif
        case "status": return try await vpn.status().wireName
        case "start":
            try await vpn.request(true) {
                let plan = try TunnelPlan.load(home: Shared.home())
                guard let options = arguments as? String, try TunnelOptions.decode(options) == TunnelOptions.decode(plan.options)
                else { throw CoreError("The VPN settings changed. Apply the profile again.") }
            }
        case "stop": try await vpn.request(false)
        case "keepAwake": BackgroundTime.take()
        case "unpackData": try await RuleData.unpack(arguments)
        case Shared.messagePublish:
            guard let map = arguments as? [String: Any], let digest = map["digest"] else {
                throw CoreError("Missing VPN profile revision.")
            }
            if digest is NSNull {
                try await plans.clear()
                try await vpn.request(false)
            } else if let digest = digest as? String, let options = map["options"] as? String {
                try await plans.publish(digest, options)
                if vpn.manager?.connection.status.active == true {
                    _ = try await ask(Data(method.utf8))
                }
            } else { throw CoreError("Invalid VPN profile revision.") }
        case Shared.messageLogin:
            let request = try TailnetLogin(arguments)
            let reply = try await ask(JSONEncoder().encode(request))
            return reply["accepted"] as? Bool == true
        case Shared.messageSession, Shared.messageMemory:
            return try await ask(Data(method.utf8))
        default: return FlutterMethodNotImplemented
        }
        return nil
    }

    private func watch() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let connection = note.object as? NEVPNConnection else { return }
            Task { @MainActor in await self?.report(connection) }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let snapshot = HostNetwork.Path(path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.network.observe(snapshot) else { return }
                self.channel.invokeMethod("network", arguments: ["wifi": snapshot.wifi, "vpn": snapshot.vpn])
            }
        }
        monitor.start(queue: DispatchQueue(label: "host.path"))
    }

    private func report(_ connection: NEVPNConnection) async {
        guard connection === vpn.manager?.connection else { return }
        let status = connection.status
        let error = status == .disconnected ? await TunnelController.lastError(connection) : nil
        guard connection === vpn.manager?.connection, connection.status == status else { return }
        channel.invokeMethod("status", arguments: [
            "status": status.wireName, "error": (error?.localizedDescription as Any?) ?? NSNull(),
        ])
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: "vpn") }
    }

    private func ask(_ data: Data) async throws -> [String: Any] {
        guard let session = vpn.manager?.connection as? NETunnelProviderSession, session.status.active else {
            throw CoreError("The VPN is not connected.")
        }
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            let pending = Reply(continuation)
            do {
                try session.sendProviderMessage(data) { pending.finish($0) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { pending.finish(nil) }
            } catch { pending.finish(nil) }
        }
        guard let json = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            throw CoreError("Invalid VPN response.")
        }
        return json
    }
}

private actor Publisher {
    func publish(_ digest: String, _ options: String) throws {
        try TunnelPlan.publish(home: Shared.home(), digest: digest, options: options)
    }

    func clear() throws { try TunnelPlan.clear(home: Shared.home()) }
}

private final class Reply: @unchecked Sendable {
    private var pending: CheckedContinuation<Data, Error>?
    private let lock = NSLock()

    init(_ continuation: CheckedContinuation<Data, Error>) { pending = continuation }

    func finish(_ data: Data?) {
        let reply = lock.withLock {
            defer { pending = nil }
            return pending
        }
        if let data { reply?.resume(returning: data) }
        else { reply?.resume(throwing: CoreError("The VPN did not respond.")) }
    }
}
