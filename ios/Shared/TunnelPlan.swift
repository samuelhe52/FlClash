import CryptoKit
import Foundation

struct CoreError: LocalizedError, CustomNSError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: errorDescription ?? ""] }
}

struct TunnelOptions: Decodable, Equatable {
    let mtu: Int
    let congestionController: String
    let includedRoutes: [String]
    let excludedRoutes: [String]
    var tailscale: Bool?
    var acceptRoutes: Bool?

    static func decode(_ encoded: String) throws -> TunnelOptions {
        let options = try JSONDecoder().decode(Self.self, from: Data(encoded.utf8))
        guard (1280...65535).contains(options.mtu),
              ["cubic", "reno", "bbr"].contains(options.congestionController) else {
            throw CoreError("Invalid VPN MTU or congestion controller.")
        }
        for route in options.includedRoutes + options.excludedRoutes { _ = try CIDR(route) }
        return options
    }
}

// Stock Concord returns no digest on replay. Its immutable body survives picks and config patches;
// only a new apply replaces the generation, so the profile and the VPN settings must name the same one
// (docs-ai 002).
private struct Accepted: Decodable {
    struct Body: Decodable {
        struct Section: Decodable {
            let kind: String
            let offset: UInt64
            let len: UInt64
        }
        let generation: String
        let sha256: String
        let sections: [Section]

        func digest(at home: URL) throws -> String {
            guard let profile = sections.first, profile.kind == "profile", profile.offset == 0 else {
                throw CoreError("The saved VPN profile is incomplete.")
            }
            if sections.count == 1 { return sha256 }
            let file = try FileHandle(forReadingFrom: home.appendingPathComponent("accepted/\(generation).body"))
            defer { try? file.close() }
            var hash = SHA256()
            var remaining = profile.len
            while remaining > 0 {
                guard let bytes = try file.read(upToCount: Int(min(remaining, 65536))), !bytes.isEmpty else {
                    throw CoreError("The saved VPN profile was truncated.")
                }
                hash.update(data: bytes)
                remaining -= UInt64(bytes.count)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
    let version: Int
    let outcome: String
    let body: Body

    static func read(at home: URL) throws -> Body {
        let url = home.appendingPathComponent("accepted.json")
        guard let header = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
              header.version == 1, header.outcome == "accepted",
              header.body.generation.utf8.count == 32, header.body.generation.allSatisfy(\.isHexDigit) else {
            throw CoreError("Apply a valid profile in FlClash before starting the VPN.")
        }
        return header.body
    }
}

struct TunnelPlan: Codable, Equatable {
    let version: Int
    let generation: String
    let digest: String
    let options: String

    private static func location(_ home: URL) -> URL { home.appendingPathComponent("vpn.json") }

    static func publish(home: URL, digest: String, options: String) throws {
        _ = try TunnelOptions.decode(options)
        let body = try Accepted.read(at: home)
        guard digest.utf8.count == 64, try body.digest(at: home) == digest else {
            throw CoreError("The VPN profile changed while saving. Apply it again.")
        }
        let plan = Self(version: 1, generation: body.generation, digest: digest, options: options)
        try JSONEncoder().encode(plan).write(to: location(home), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clear(home: URL) throws {
        do { try FileManager.default.removeItem(at: location(home)) }
        catch CocoaError.fileNoSuchFile { return }
    }

    static func load(home: URL) throws -> Self {
        guard let plan = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: location(home))),
              plan.version == 1, try Accepted.read(at: home).generation == plan.generation else {
            throw CoreError("Apply a valid profile in FlClash before starting the VPN.")
        }
        return plan
    }
}
