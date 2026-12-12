// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import CoreFoundation

/// A Files result belongs to the selection and sign-in that opened the picker.
/// Keep the previous locator until the new one can replace it in one store update.
@MainActor
public final class ReviewedLocatorImport {
    public struct Pick: Identifiable, Sendable {
        public let id = UUID()
        fileprivate let principal: Data
    }

    public enum Outcome: Equatable, Sendable { case saved(Data), failed, discarded }
    public private(set) var intent: UUID?
    public var active = false

    public init() {}

    public func begin(principal: Data) -> Pick {
        let pick = Pick(principal: principal)
        intent = pick.id
        return pick
    }

    public func cancel() { intent = nil }

    public func finish(_ pick: Pick) {
        if intent == pick.id { intent = nil }
    }

    // spec[impl ui.query.owner-class]
    public func current(_ pick: Pick, principal: () -> Data?) -> Bool {
        intent == pick.id && active && !Task.isCancelled && principal() == pick.principal
    }

    public func replace(_ pick: Pick, principal: () -> Data?, read: @MainActor () async throws -> Data,
                        admit: (Data) -> Data?, save: (String) throws -> Void) async -> Outcome {
        defer { finish(pick) }
        guard current(pick, principal: principal) else { return .discarded }
        do {
            let input = try await read()
            guard current(pick, principal: principal) else { return .discarded }
            guard let data = admit(input), let token = String(data: data, encoding: .utf8) else { return .failed }
            guard current(pick, principal: principal) else { return .discarded }
            try save(token)
            return .saved(data)
        } catch {
            return current(pick, principal: principal) ? .failed : .discarded
        }
    }

    #if canImport(Darwin)
    // spec[impl files.ingest.regular-only]
    public nonisolated static func read(_ file: URL) async throws -> Data {
        try Task.checkCancellation()
        return try await Task.detached {
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            return try ScopedSessionsFile.read(file, maximum: 4096, credential: false)
        }.value
    }
    #endif

    /// A credential-bearing local profile or unrecognized field must never enter the locator store.
    public nonisolated static func sessions(_ data: Data) -> Data? {
        // Check the number syntax before Foundation can round a fractional version to 1.
        guard data.count <= 4096, PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(obj.keys) == ["version", "issuer", "audience", "host_id", "grant_id"],
              let version = obj["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
              obj["issuer"] as? String == "https://vapor.town",
              obj["audience"] as? String == "vapor.sessions.paired.v1",
              let host = obj["host_id"] as? String, !host.isEmpty, host.utf8.count <= 256,
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let grant = obj["grant_id"] as? String, grant.hasPrefix("g-"), grant.utf8.count == 34,
              grant.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }
}
