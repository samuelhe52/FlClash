import Foundation

enum Shared {
    static let messageSession = "session"
    static let messageMemory = "memory"
    static let messageLogin = "loginTailnet"
    static let messagePublish = "publish"

    static func container() throws -> URL {
        if let group = Bundle.main.object(forInfoDictionaryKey: "AppGroup") as? String,
           let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return url
        }
        #if targetEnvironment(simulator)
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
        #else
        throw CoreError("The FlClash App Group is unavailable.")
        #endif
    }

    static func home() throws -> URL {
        var home = try container().appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            .posixPermissions: 0o700,
        ])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try home.setResourceValues(values)
        return home
    }

    static func systemDNS() -> [String] {
        var buffer = [CChar](repeating: 0, count: 512)
        guard flc_system_dns(&buffer, buffer.count) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map(String.init)
            .filter { !$0.hasPrefix("198.18.0.2:") }
    }
}

struct TailnetLogin: Codable {
    let hostname: String
    let controlURL: String
    let authKey: String

    init(_ arguments: Any?) throws {
        guard let map = arguments as? [String: String], let hostname = map["hostname"],
              let controlURL = map["controlURL"], let authKey = map["authKey"],
              !hostname.isEmpty, !authKey.isEmpty, !map.values.contains(where: { $0.utf8.contains(0) })
        else { throw CoreError("Invalid Tailscale login request.") }
        self.hostname = hostname
        self.controlURL = controlURL
        self.authKey = authKey
    }
}
