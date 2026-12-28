import Foundation

@main enum TestRoutes {
    static func main() throws {
        let ports = CommandLine.arguments.dropFirst().compactMap { Int($0) }
        let host = "127.0.0.1"
        let settings: JSON = ["peer": CommandLine.arguments[4], "ip": host, "ipv6": "::1", "port": ports[0],
                              "udpPort": ports[1], "subnet": host, "subnetPort": ports[2],
                              "lan": host, "lanPort": ports[0]]
        let result = measured { row in try routes(settings, 0, &row, packetsPerWindow: 1) }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
    }
}
