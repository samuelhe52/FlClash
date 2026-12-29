import Foundation

final class TunnelLease {
    private let fd: Int32

    init(container: URL) throws {
        let path = container.appendingPathComponent("vpn.lock").path
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CoreError("The VPN state is not accessible.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw CoreError("Another tunnel still owns the VPN state.")
        }
        fd = descriptor
    }

    deinit { close(fd) }
}

enum Tailnet {
    private static let library = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Frameworks/ConcordTsnet.framework/ConcordTsnet").path

    static func configure() throws {
        guard setenv("CONCORD_TSNET_LIB", library, 1) == 0 else {
            throw CoreError("Unable to configure the Tailscale library.")
        }
    }

    static func login(_ request: TailnetLogin) -> Bool {
        typealias Login = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
        guard ![request.hostname, request.controlURL, request.authKey].contains(where: { $0.utf8.contains(0) }),
              let loaded = dlopen(library, RTLD_NOLOAD | RTLD_NOW) else { return false }
        defer { dlclose(loaded) }
        guard let symbol = dlsym(loaded, "flc_login_tailnet") else { return false }
        let login = unsafeBitCast(symbol, to: Login.self)
        return login(request.hostname, request.controlURL, request.authKey) == 0
    }

    static func routes(_ status: [String: Any]) throws -> Set<CIDR> {
        var routes = Set(try (status["pendingRoutes"] as? [String] ?? []).map(CIDR.init))
        guard status["state"] as? String == "running", let peers = status["peers"] as? [[String: Any]] else {
            return routes // Keep traffic in the tunnel until the live map is confirmed (docs-ai 005.004).
        }
        for peer in peers {
            for route in peer["routes"] as? [String] ?? [] { routes.insert(try CIDR(route)) }
        }
        return routes
    }
}
