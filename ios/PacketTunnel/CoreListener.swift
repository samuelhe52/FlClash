import Foundation
import os

// Concord's stock listener can stop only once. NetworkExtension can reuse this process (docs-ai 002).
final class CoreListener: @unchecked Sendable {
    let token: String
    let path: String
    private let queue = DispatchQueue(label: "tunnel.ipc")
    private let source: DispatchSourceRead
    private var clients: [Int32: Client] = [:]

    init(path: String) throws {
        self.path = path
        token = try IPCHandshake.token()
        let fd = try Self.listen(path)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    func stop() {
        queue.sync {
            guard !source.isCancelled else { return }
            source.cancel()
            unlink(path)
            while let client = clients.values.first { client.stop() }
        }
    }

    private static func listen(_ path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw CoreError("The App Group socket path is too long.")
        }
        _ = withUnsafeMutableBytes(of: &address.sun_path) { target in
            path.withCString { strlcpy(target.baseAddress!, $0, target.count) }
        }
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFSOCK, unlink(path) == 0 else {
                throw CoreError("The VPN socket location is occupied.")
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CoreError("Could not create the VPN socket.") }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard bound, chmod(path, 0o600) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(fd, 4) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            if bound { unlink(path) }
            throw CoreError("VPN socket: \(reason)")
        }
        return fd
    }

    private func acceptClients(_ listener: Int32) {
        guard !source.isCancelled else { return }
        for _ in 0..<8 {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0, gid: gid_t = 0
            var enabled: Int32 = 1
            guard clients.count < 4, getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(fd)
                continue
            }
            clients[fd] = Client(fd: fd, queue: queue, token: token) { [weak self] in
                self?.clients.removeValue(forKey: fd)
            }
        }
    }
}

private final class Client: @unchecked Sendable {
    private let fd: Int32
    private let queue: DispatchQueue
    private let onClose: () -> Void
    private let reader: DispatchSourceRead
    private let writer: DispatchSourceWrite
    private var input = IPCFrames()
    private var buffer = [UInt8](repeating: 0, count: 65536)
    private var output: [Data] = []
    private var offset = 0
    private let backlog = OSAllocatedUnfairLock(initialState: 0)
    private var handshake: IPCHandshake
    private var port: CorePort?

    init(fd: Int32, queue: DispatchQueue, token: String, onClose: @escaping () -> Void) {
        self.fd = fd
        self.queue = queue
        self.onClose = onClose
        handshake = IPCHandshake(token: token)
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        writer.setEventHandler { [weak self] in self?.flush() }
        reader.setEventHandler { [weak self] in self?.read() }
        reader.setCancelHandler { close(fd) }
        reader.resume()
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.port == nil { self?.stop() }
        }
    }

    func stop() {
        guard !reader.isCancelled else { return }
        reader.cancel()
        writer.cancel()
        if output.isEmpty { writer.resume() }
        shutdown(fd, SHUT_RDWR)
        port = nil
        onClose()
    }

    private func read() {
        guard !reader.isCancelled else { return }
        let count = recv(fd, &buffer, buffer.count, 0)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { return stop() }
        do {
            try buffer.withUnsafeBytes { bytes in
                try input.push(UnsafeRawBufferPointer(rebasing: bytes[..<count]), authenticated: { self.port != nil }) {
                    try self.receive($0)
                }
            }
        } catch { stop() }
    }

    private func receive(_ frame: UnsafeRawBufferPointer) throws {
        if let port {
            guard port.send(frame) else { throw CoreError("The Core disconnected.") }
        } else if let proof = try handshake.receive(frame) {
            _ = proof.withUnsafeBytes { enqueue($0.bindMemory(to: UInt8.self)) }
        } else {
            port = try CorePort(deliver: { [weak self] in self?.enqueue($0) ?? false }, release: { [weak self] in
                self?.queue.async { [weak self] in self?.stop() }
            })
        }
    }

    private func enqueue(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let size = bytes.count + 4
        let accepted = backlog.withLock { count -> Bool in
            guard count < 4 * 1024 * 1024 else { return false }
            count += size
            return true
        }
        guard accepted else { return false }
        let frame = IPCFrames.encode(bytes)
        queue.async {
            guard !self.reader.isCancelled else { return }
            if self.output.isEmpty { self.writer.resume() }
            self.output.append(frame)
        }
        return true
    }

    private func flush() {
        guard !reader.isCancelled else { return }
        while let frame = output.first {
            let sent = frame.withUnsafeBytes { send(fd, $0.baseAddress! + offset, $0.count - offset, 0) }
            if sent < 0 && (errno == EAGAIN || errno == EINTR) { return }
            guard sent > 0 else { return stop() }
            offset += sent
            if offset == frame.count {
                output.removeFirst()
                offset = 0
                backlog.withLock { $0 -= frame.count }
            }
        }
        writer.suspend()
    }
}
