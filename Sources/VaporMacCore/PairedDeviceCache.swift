// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// Last confirmed read-only views for a paired Apple client. The paired-device
/// bearer remains in ThisDeviceOnly Keychain storage and is never stored in these files.
public struct PairedDeviceCache: Sendable {
    private let directory: URL
    private let key: SymmetricKey
    private static let io = DispatchQueue(label: "town.vapor.confirmed-views", qos: .utility)
    private static let limit = 4 * 1024 * 1024

    public init?(mode: RelayConnectionMode, root: URL? = nil) {
        guard case .cloudRelay(let origin, let token) = mode, !token.isEmpty,
              let root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)),
            salt: Data("town.vapor.device-cache.v1".utf8), info: Data(origin.absoluteString.utf8), outputByteCount: 32)
        self.key = key
        let dir = HMAC<SHA256>.authenticationCode(for: Data("directory".utf8), using: key).map { String(format: "%02x", $0) }.joined()
        directory = root.appendingPathComponent("Vapor/ConfirmedViews/" + dir, isDirectory: true)
    }

    private func url(_ name: String) -> URL {
        let digest = HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    public func save<Value: Encodable & Sendable>(_ value: Value, name: String) {
        Self.io.async {
            do {
                let data = try JSONEncoder().encode(value)
                guard data.count <= Self.limit else { return }
                let bytes = try AES.GCM.seal(data, using: key, authenticating: Data(name.utf8)).combined
                guard let bytes else { return }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                #if os(iOS)
                try bytes.write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try bytes.write(to: url(name), options: .atomic)
                #endif
            } catch {
                // Offline cache writes never affect the confirmed live view.
            }
        }
    }

    public func load<Value: Decodable & Sendable>(_ type: Value.Type, name: String) async -> Value? {
        await withCheckedContinuation { continuation in
            Self.io.async {
                let target = url(name)
                guard let size = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= Self.limit + 64, let raw = try? Data(contentsOf: target),
                      let box = try? AES.GCM.SealedBox(combined: raw),
                      let clear = try? AES.GCM.open(box, using: key, authenticating: Data(name.utf8)) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: try? JSONDecoder().decode(type, from: clear))
            }
        }
    }

    public func clear() {
        Self.io.async { try? FileManager.default.removeItem(at: directory) }
    }
}
#endif
