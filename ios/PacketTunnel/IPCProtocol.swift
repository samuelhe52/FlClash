import CryptoKit
import Foundation

struct IPCHandshake {
    private let key: SymmetricKey
    private var challenge = Data()

    init(token: String) { key = SymmetricKey(data: Data(token.utf8)) }

    static func random() throws -> Data {
        var bytes = Data(count: 16)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw CoreError("Could not generate a VPN session key.") }
        return bytes
    }

    static func token() throws -> String {
        try random().map { String(format: "%02x", $0) }.joined()
    }

    mutating func receive(_ frame: UnsafeRawBufferPointer) throws -> Data? {
        let invalid = CoreError("VPN IPC authentication failed.")
        let label = Data("concord-ipc/1".utf8)
        if challenge.isEmpty {
            guard frame.count == 16 else { throw invalid }
            let nonce = try Self.random()
            let proof = label + [2] + Data(frame) + nonce
            challenge = label + [1] + Data(frame) + nonce
            return nonce + Data(HMAC<SHA256>.authenticationCode(for: proof, using: key))
        }
        guard frame.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(Data(frame), authenticating: challenge, using: key)
        else { throw invalid }
        return nil
    }
}

struct IPCFrames {
    private var data = Data()

    static func encode(_ bytes: UnsafeBufferPointer<UInt8>) -> Data {
        var frame = Data(capacity: 4 + bytes.count)
        withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(bytes)
        return frame
    }

    mutating func push(_ chunk: UnsafeRawBufferPointer, authenticated: () -> Bool,
                       receive: (UnsafeRawBufferPointer) throws -> Void) throws {
        data.append(contentsOf: chunk)
        var offset = 0
        try data.withUnsafeBytes { bytes in
            while bytes.count - offset >= 4 {
                let length = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                let limit = authenticated() ? 64 * 1024 * 1024 : 32
                guard length > 0, length <= limit else { throw CoreError("Invalid IPC frame size.") }
                let end = offset + 4 + length
                guard end <= bytes.count else { break }
                try receive(UnsafeRawBufferPointer(rebasing: bytes[(offset + 4)..<end]))
                offset = end
            }
        }
        if offset == data.count { data.removeAll(keepingCapacity: offset <= 65536) }
        else if offset > 0 { data.removeFirst(offset) }
    }
}
