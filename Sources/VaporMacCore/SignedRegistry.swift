// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public struct RegistryIndex: Decodable, Sendable {
    public let schema: Int
    public let packages: [RegistryPackage]
}

public struct RegistryPackage: Decodable, Hashable, Sendable {
    public let id: String
    public let version: String
    public let publisher: String
    public let sha256: String
    public let bytes: Int64

    public func validate() throws {
        func isHex(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard (1...524_288).contains(bytes), !id.isEmpty, id.utf8.count <= 160, !version.isEmpty, version.utf8.count <= 64,
              isHex(sha256), isHex(publisher) else { throw RegistryError.mismatchedPackage }
    }

    public func matches(_ preview: RegistryPreview) -> Bool {
        id == preview.id && version == preview.version && publisher == preview.publisher
            && sha256 == preview.sha256 && !preview.approvalToken.isEmpty
    }
}

public struct RegistryPreview: Decodable, Sendable {
    public let id: String
    public let version: String
    public let publisher: String
    public let sha256: String
    public let requestedPermissions: [String: JSONValue]
    public let addedPermissions: [String: JSONValue]
    public let approvalToken: String
    enum CodingKeys: String, CodingKey {
        case id, version, publisher, sha256
        case requestedPermissions = "requested_permissions", addedPermissions = "added_permissions", approvalToken = "approval_token"
    }

    public struct Grant: Identifiable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let scope: String
        public let added: Bool
    }

    /// Unknown capabilities or a malformed delta cannot be represented as an approval.
    public func grants() throws -> [Grant] {
        let categories = [("storage", "Local storage"), ("facets_read", "Read facets"), ("facets_write", "Write facets"),
                          ("ml", "Use models"), ("network", "Network access"), ("ui_slots", "Change interface")]
        guard Set(requestedPermissions.keys) == Set(categories.map(\.0)),
              Set(addedPermissions.keys) == Set(categories.map { "added_" + $0.0 }) else { throw RegistryError.permissions }
        var result: [Grant] = []
        for (key, label) in categories {
            let full = requestedPermissions[key]
            let changes = addedPermissions["added_" + key]
            if key == "storage" {
                guard case .bool(let requested) = full, case .bool(let added) = changes,
                      !added || requested else { throw RegistryError.permissions }
                if requested { result.append(Grant(id: key, label: label, scope: "", added: added)) }
            } else {
                guard case .array(let scopes) = full, case .array(let newScopes) = changes else { throw RegistryError.permissions }
                let strings = scopes.compactMap(\.stringValue)
                let added = Set(newScopes.compactMap(\.stringValue))
                guard strings.count == scopes.count, Set(strings).count == strings.count,
                      added.count == newScopes.count, added.isSubset(of: Set(strings)) else { throw RegistryError.permissions }
                result += strings.sorted().map { Grant(id: key + ":" + $0, label: label, scope: $0, added: added.contains($0)) }
            }
        }
        return result
    }
}

public enum RegistryError: LocalizedError {
    case permissions, mismatchedPackage, version
    public var errorDescription: String? {
        switch self {
        case .permissions: return "This extension requests permissions that this version of Vapor cannot review."
        case .mismatchedPackage: return "The package changed. Reload the registry and review it again."
        case .version: return "This registry requires a newer version of Vapor."
        }
    }
}
