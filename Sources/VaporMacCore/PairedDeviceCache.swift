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
        guard let root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        self.init(mode: mode, directory: root.appendingPathComponent("Vapor/ConfirmedViews", isDirectory: true),
                  domain: "town.vapor.device-cache.v1")
    }

    init?(mode: RelayConnectionMode, directory: URL, domain: String) {
        guard case .cloudRelay(let origin, let token) = mode, !token.isEmpty else { return nil }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)),
            salt: Data(domain.utf8), info: Data(origin.absoluteString.utf8), outputByteCount: 32)
        self.key = key
        let dir = HMAC<SHA256>.authenticationCode(for: Data("directory".utf8), using: key).map { String(format: "%02x", $0) }.joined()
        self.directory = directory.appendingPathComponent(dir, isDirectory: true)
    }

    private func url(_ name: String) -> URL {
        let digest = HMAC<SHA256>.authenticationCode(for: Data(name.utf8), using: key).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }

    /// An opaque destination for staged device shares. It grants no access to the draft key.
    var shareDestination: String { url("inbound-share-destination").lastPathComponent }

    public func save<Value: Encodable & Sendable>(_ value: Value, name: String) {
        Self.io.async { try? write(value, name: name) }
    }

    func write<Value: Encodable>(_ value: Value, name: String, excludeFromBackup: Bool = false) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Self.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        try storeSealed(data, name: name, excludeFromBackup: excludeFromBackup, draft: false)
    }

    func writeDraft(_ data: Data, name: String) throws {
        try storeSealed(data, name: name, excludeFromBackup: true, draft: true)
    }

    private func storeSealed(_ data: Data, name: String, excludeFromBackup: Bool, draft: Bool) throws {
        guard let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(name.utf8)).combined else {
            throw CocoaError(.fileWriteUnknown)
        }
        let bytes = draft ? DraftArchive.encode(sealed, legacyLimit: Self.limit + 64) : sealed
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if excludeFromBackup {
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        #if os(iOS)
        try bytes.write(to: url(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: url(name), options: .atomic)
        #endif
    }

    func readDraft(name: String) throws -> Data? {
        guard let bytes = try DraftArchive.read(url(name), legacyLimit: Self.limit + 64, sealed: true) else { return nil }
        let box = try AES.GCM.SealedBox(combined: bytes)
        return try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
    }

    public func load<Value: Decodable & Sendable>(_ type: Value.Type, name: String) async -> Value? {
        await withCheckedContinuation { continuation in
            Self.io.async { continuation.resume(returning: try? read(type, name: name)) }
        }
    }

    func read<Value: Decodable>(_ type: Value.Type, name: String) throws -> Value? {
        let target = url(name)
        do {
            guard let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= Self.limit + 64 else { throw CocoaError(.fileReadTooLarge) }
            let box = try AES.GCM.SealedBox(combined: Data(contentsOf: target))
            let clear = try AES.GCM.open(box, using: key, authenticating: Data(name.utf8))
            return try JSONDecoder().decode(type, from: clear)
        } catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    /// Order a scoped withdrawal after prior saves and before any later reads.
    public func clear(name: String) {
        Self.io.async { try? remove(name) }
    }

    public func clear() {
        Self.io.async { try? FileManager.default.removeItem(at: directory) }
    }

    func remove(_ name: String) throws {
        do { try FileManager.default.removeItem(at: url(name)) }
        catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileNoSuchFileError {}
    }
}
#endif
