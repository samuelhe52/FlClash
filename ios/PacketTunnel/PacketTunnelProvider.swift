import Foundation
import NetworkExtension
import WidgetKit

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lifecycle = TunnelLifecycle()

    override func startTunnel(options: [String: NSObject]? = nil) async throws {
        defer { reloadControl() }
        try await lifecycle.start(self)
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        await lifecycle.stop()
        reasserting = false
        reloadControl()
    }

    override func wake() {
        Task { await lifecycle.wake() }
    }

    override func handleAppMessage(_ messageData: Data) async -> Data? {
        await lifecycle.handle(messageData)
    }

    private func reloadControl() {
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadControls(ofKind: "vpn") }
    }
}

private actor TunnelLifecycle {
    private var current: TunnelRun?
    private var starting: Task<Void, Error>?
    private var stopping: Task<Void, Never>?

    func start(_ provider: PacketTunnelProvider) async throws {
        if let stopping {
            await stopping.value
            return try await start(provider)
        }
        if let starting { return try await starting.value }
        guard current == nil else { return }
        let run = try TunnelRun(provider: provider)
        current = run
        let boot = Task {
            do {
                try await run.start()
                try Task.checkCancellation()
            } catch {
                await run.close()
                if current === run { current = nil }
                starting = nil
                throw error
            }
            starting = nil
        }
        starting = boot
        try await boot.value
    }

    func stop() async {
        if let stopping { return await stopping.value }
        guard let run = current else { return }
        let closing = Task { [starting] in
            if let starting {
                starting.cancel()
                await run.interrupt()
                _ = await starting.result
            }
            if current === run {
                await run.close()
                current = nil
            }
            stopping = nil
        }
        stopping = closing
        await closing.value
    }

    func wake() { current?.events.yield(.wake) }

    func handle(_ data: Data) async -> Data? {
        guard starting == nil, stopping == nil, let current else { return nil }
        return await current.reply(data)
    }
}
