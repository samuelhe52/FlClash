#if targetEnvironment(simulator)
import SwiftUI

@main
enum Entry {
    static func main() {
        if ProcessInfo.processInfo.environment["PROBE_ECHO"] == "1" {
            alarm(225)
            run()
        } else {
            Probe.main()
        }
    }
}

struct Probe: App {
    var body: some Scene {
        WindowGroup {
            Text("Isolated network trial")
                .task { await Task.detached(priority: .userInitiated) { run() }.value }
        }
    }
}

private func run() {
    setlogmask(1)
    freopen("/dev/null", "w", stdout)
    freopen("/dev/null", "w", stderr)
    let row = measured { output in
        let file = try FileHandle(forReadingFrom: documents.appendingPathComponent("input"))
        defer { try? file.close() }
        let frame = file.readData(ofLength: 4)
        guard frame.count == 4 else { throw Failure("frame") }
        let size = frame.reduce(0) { ($0 << 8) | Int($1) }
        guard size > 0 && size < 4096,
              let input = try JSONSerialization.jsonObject(with: file.readData(ofLength: size)) as? JSON
        else { throw Failure("input") }
        try simulator(input, &output)
    }
    do {
        let data = try JSONSerialization.data(withJSONObject: row)
        try data.write(to: documents.appendingPathComponent("result.json"), options: .atomic)
        exit(0)
    } catch { exit(1) }
}
#endif
