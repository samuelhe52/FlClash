import Foundation

final class CorePort {
    private final class Sink {
        let deliver: (UnsafeBufferPointer<UInt8>) -> Bool
        let release: () -> Void

        init(_ deliver: @escaping (UnsafeBufferPointer<UInt8>) -> Bool, _ release: @escaping () -> Void) {
            self.deliver = deliver
            self.release = release
        }
    }

    private let session: UInt64

    init(deliver: @escaping (UnsafeBufferPointer<UInt8>) -> Bool, release: @escaping () -> Void) throws {
        let context = Unmanaged.passRetained(Sink(deliver, release)).toOpaque()
        session = concord_open_callback({ context, bytes, count in
            guard let context, let bytes else { return false }
            return Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue()
                .deliver(UnsafeBufferPointer(start: bytes, count: count))
        }, context, { context in
            guard let context else { return }
            Unmanaged<Sink>.fromOpaque(context).takeRetainedValue().release()
        })
        guard session != 0 else { throw CoreError("The Core refused a session.") }
    }

    func send(_ bytes: UnsafeRawBufferPointer) -> Bool {
        concord_send(session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count) != 0
    }

    deinit { if session != 0 { concord_close(session) } }
}

typealias Object = [String: Any]

final class CoreSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "tunnel.rpc")
    private var port: CorePort?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private let onEvent: (Object) -> Void
    private let onLoss: () -> Void

    init(onEvent: @escaping (Object) -> Void, onLoss: @escaping () -> Void) throws {
        self.onEvent = onEvent
        self.onLoss = onLoss
        guard concord_start(nil) == 0 else { throw CoreError("The Core did not start.") }
        port = try CorePort(deliver: { [weak self] bytes in
            guard let self else { return false }
            let data = Data(buffer: bytes)
            self.queue.async { self.receive(data) }
            return true
        }, release: { [weak self] in
            guard let self else { return }
            self.queue.async {
                guard self.port != nil else { return }
                self.closeAll()
                self.onLoss()
            }
        })
    }

    func close() { queue.sync { closeAll() } }

    private func closeAll() {
        port = nil
        for continuation in pending.values { continuation.resume(throwing: CoreError("The Core session ended.")) }
        pending.removeAll()
    }

    @discardableResult
    func call(_ method: String, _ params: Object = [:], timeout: TimeInterval = 10, once: Bool = false) async throws -> Object {
        let id = queue.sync { defer { nextID += 1 }; return nextID }
        let message = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        defer { if once { notify("$/cancel", ["id": id]) } }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let port = self.port, message.withUnsafeBytes(port.send) else {
                    continuation.resume(throwing: CoreError("\(method): the Core session is closed."))
                    return
                }
                self.pending[id] = continuation
                self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, let pending = self.pending.removeValue(forKey: id) else { return }
                    self.notify("$/cancel", ["id": id])
                    pending.resume(throwing: CoreError("\(method) timed out."))
                }
            }
        }
    }

    func interrupt() {
        queue.async {
            for (id, continuation) in self.pending {
                self.notify("$/cancel", ["id": id])
                continuation.resume(throwing: CancellationError())
            }
            self.pending.removeAll()
        }
    }

    func credit(_ sub: Int) { notify("$/credit", ["sub": sub, "n": 1]) }

    private func notify(_ method: String, _ params: Object) {
        queue.async {
            guard let port = self.port, let message = try? JSONSerialization.data(
                withJSONObject: ["jsonrpc": "2.0", "method": method, "params": params]) else { return }
            _ = message.withUnsafeBytes(port.send)
        }
    }

    private func receive(_ data: Data) {
        guard port != nil, let message = try? JSONSerialization.jsonObject(with: data) as? Object else { return }
        if message["method"] as? String == "$/event", let params = message["params"] as? Object {
            onEvent(params)
            return
        }
        guard let id = message["id"] as? Int, let continuation = pending.removeValue(forKey: id) else { return }
        if let error = message["error"] as? Object {
            continuation.resume(throwing: CoreError(error["message"] as? String ?? "The Core rejected the request."))
        } else {
            continuation.resume(returning: message["result"] as? Object ?? [:])
        }
    }
}
