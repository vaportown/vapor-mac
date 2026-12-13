// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// An interrupted native client can replay the exact owner command on its original host.
public actor MissionCommandJournal {
    public static let shared = MissionCommandJournal()
    private let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Vapor/PendingMissions", isDirectory: true)
    }

    private func target(_ mode: RelayConnectionMode, host: String) -> (URL, SymmetricKey?) {
        let scope: Data
        let key: SymmetricKey?
        switch mode {
        case .local(let endpoint):
            scope = Data(("local:" + endpoint.rawString + "\u{0}" + host).utf8)
            key = nil
        case .cloudRelay(let origin, let token):
            let binding = Data((origin.absoluteString + "\u{0}" + host).utf8)
            let secret = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)),
                salt: Data("town.vapor.pending-mission.v1".utf8), info: binding, outputByteCount: 32)
            scope = Data(HMAC<SHA256>.authenticationCode(for: Data("file".utf8), using: secret))
            key = secret
        }
        let name = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        return (root.appendingPathComponent(name), key)
    }

    public func pending(_ mode: RelayConnectionMode, host: String) throws -> MissionCommand? {
        let (url, key) = target(mode, host: host)
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let e as NSError where e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError { return nil }
        let clear = try key.map { try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: $0) } ?? data
        let command = try JSONDecoder().decode(MissionCommand.self, from: clear)
        guard SessionIdentity.same(command.host, host) else { throw VaporClientError.invalidResponse }
        return command
    }

    public func reserve(_ command: MissionCommand, mode: RelayConnectionMode) throws {
        if let prior = try pending(mode, host: command.host) {
            guard prior == command else { throw VaporClientError.httpError(statusCode: 409, message: "Another change awaits confirmation on this host.") }
            return
        }
        let (url, key) = target(mode, host: command.host)
        let clear = try JSONEncoder().encode(command)
        let bytes = try key.map { secret -> Data in
            guard let combined = try AES.GCM.seal(clear, using: secret).combined else { throw VaporClientError.invalidResponse }
            return combined
        } ?? clear
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
    }

    public func resolve(_ command: MissionCommand, mode: RelayConnectionMode) throws {
        guard try pending(mode, host: command.host)?.requestId == command.requestId else { return }
        try FileManager.default.removeItem(at: target(mode, host: command.host).0)
    }
}
#endif
