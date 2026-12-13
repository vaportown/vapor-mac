// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

public enum ScopedFuelReaders {
    #if canImport(Darwin)
    /// A Sessions reader cannot be promoted to a Fuel reader. Verify the independently
    /// imported credential was issued for this host before its first read.
    public static func local(sessions: URL, fuel: URL) throws -> ScopedFuelReader {
        #if canImport(VaporCoreBindings)
        let parent = try PrivateSessionsProfile.read(sessions)
        let allowed = fuel.startAccessingSecurityScopedResource()
        defer { if allowed { fuel.stopAccessingSecurityScopedResource() } }
        let profile = try PrivateSessionsProfile.read(fuel)
        let account = try identity(parent.readerJSON, grantPrefix: "g-")
        let scoped = try identity(profile.readerJSON, grantPrefix: "f-")
        guard parent.endpoint.utf8.elementsEqual(profile.endpoint.utf8), scoped.host.utf8.elementsEqual(account.host.utf8)
        else { throw ScopedSessionsReaderError.unavailable }
        let source = try ScopedFuelSource(host: scoped.host, grant: scoped.grant)
        let managed = profile.endpoint.utf8.elementsEqual("http://127.0.0.1:7845".utf8)
        return ScopedFuelReader(source: source, usesManagedLocalHost: managed) {
            try Task.checkCancellation()
            return try await readReviewedFuel(endpoint: profile.endpoint, profileJson: profile.readerJSON)
        }
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }
    #endif

    static func identity(_ data: Data, grantPrefix: String) throws -> (host: String, grant: String) {
        enum Value: Decodable {
            case text(String), version(UInt8)
            init(from decoder: Decoder) throws {
                let field = try decoder.singleValueContainer()
                if let text = try? field.decode(String.self) { self = .text(text) }
                else { self = .version(try field.decode(UInt8.self)) }
            }
            var text: String? { if case .text(let value) = self { value } else { nil } }
        }
        guard PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let fields = try? JSONDecoder().decode([String: Value].self, from: data),
              case .version(1) = fields["version"],
              let host = fields["host_id"]?.text, !host.isEmpty, host.utf8.count <= 256,
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let grant = fields["grant_id"]?.text, ScopedFuelSource.admits(grant, prefix: grantPrefix)
        else { throw ScopedSessionsReaderError.unavailable }
        guard Set(fields.keys) == ["version", "host_id", "grant_id", "credential"],
              fields["credential"]?.text != nil else { throw ScopedSessionsReaderError.unavailable }
        return (host, grant)
    }
}
