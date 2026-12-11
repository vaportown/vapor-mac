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
        guard parent.endpoint == profile.endpoint, scoped.host.utf8.elementsEqual(account.host.utf8)
        else { throw ScopedSessionsReaderError.unavailable }
        let source = try ScopedFuelSource(host: scoped.host, grant: scoped.grant)
        return ScopedFuelReader(source: source, usesManagedLocalHost: profile.endpoint == "http://127.0.0.1:7845") {
            try Task.checkCancellation()
            return try await readReviewedFuel(endpoint: profile.endpoint, profileJson: profile.readerJSON)
        }
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }

    /// Keeps the device credential inside the trusted paired client and obtains it afresh
    /// for each read. Neither locator holds a local-person or display bearer.
    public static func paired(sessions: Data, fuel: URL, deviceBearer: @escaping @Sendable () -> String?) throws -> ScopedFuelReader {
        #if canImport(VaporCoreBindings)
        let allowed = fuel.startAccessingSecurityScopedResource()
        defer { if allowed { fuel.stopAccessingSecurityScopedResource() } }
        let locator = try ScopedSessionsFile.read(fuel, maximum: 4096, credential: false)
        let parent = try identity(sessions, grantPrefix: "g-", audience: "vapor.sessions.paired.v1")
        let scoped = try identity(locator, grantPrefix: "f-", audience: "vapor.fuel.paired.v1")
        guard scoped.host.utf8.elementsEqual(parent.host.utf8) else { throw ScopedSessionsReaderError.unavailable }
        let source = try ScopedFuelSource(host: scoped.host, grant: scoped.grant)
        return ScopedFuelReader(source: source) {
            try Task.checkCancellation()
            guard let bearer = deviceBearer() else { throw ScopedSessionsReaderError.unavailable }
            return try await readPairedReviewedFuel(deviceCredential: bearer, locatorJson: locator)
        }
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }
    #endif

    static func identity(_ data: Data, grantPrefix: String, audience: String? = nil) throws -> (host: String, grant: String) {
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
        if let audience {
            guard Set(fields.keys) == ["version", "issuer", "audience", "host_id", "grant_id"],
                  fields["issuer"]?.text == "https://vapor.town", fields["audience"]?.text == audience
            else { throw ScopedSessionsReaderError.unavailable }
        } else {
            guard Set(fields.keys) == ["version", "host_id", "grant_id", "credential"],
                  fields["credential"]?.text != nil else { throw ScopedSessionsReaderError.unavailable }
        }
        return (host, grant)
    }
}
