// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Public coordinates of a temporary input grant. The host checks the phone
/// and the reviewed live row independently on every request.
public struct PairedInputLocator: Encodable, Equatable, Sendable {
    public let version: Int
    public let issuer: String
    public let audience: String
    public let host_id: String
    public let device_id: String
    public let grant_id: String
    public let view_id: String
    public let row_id: String

    private static let prefix = "vapor-input-v1:"

    public static func code(for data: Data) throws -> String {
        let locator = try Self(data)
        return prefix + String(decoding: try locator.json, as: UTF8.self)
    }

    public init(code: String) throws {
        guard code.utf8.count <= 4096 + Self.prefix.utf8.count, code.utf8.starts(with: Self.prefix.utf8) else {
            throw PairedInputError.unavailable
        }
        try self.init(Data(code.utf8.dropFirst(Self.prefix.utf8.count)))
    }

    public init(_ data: Data) throws {
        guard data.count <= 4096, PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == ["version", "issuer", "audience", "host_id", "device_id", "grant_id", "view_id", "row_id"],
              let version = fields["version"] as? NSNumber, String(cString: version.objCType) != "c", version == 1,
              let issuer = fields["issuer"] as? String, issuer == "https://vapor.town",
              let audience = fields["audience"] as? String, audience == "vapor.sessions.input.v1",
              let host = fields["host_id"] as? String, Self.device(host),
              let phone = fields["device_id"] as? String, Self.device(phone),
              let grant = fields["grant_id"] as? String, Self.valid(grant, "i-"),
              let view = fields["view_id"] as? String, Self.valid(view, "g-"),
              let row = fields["row_id"] as? String, Self.valid(row, "r-")
        else { throw PairedInputError.unavailable }
        self.version = 1
        self.issuer = issuer
        self.audience = audience
        host_id = host
        device_id = phone
        grant_id = grant
        view_id = view
        row_id = row
    }

    public var json: Data {
        get throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
    }

    /// This opens only a pre-existing paired view with its own independent authorization.
    public var view: Data {
        get throws {
            try JSONSerialization.data(withJSONObject: ["version": 1, "issuer": issuer,
                "audience": "vapor.sessions.paired.v1", "host_id": host_id, "grant_id": view_id], options: .sortedKeys)
        }
    }

    static func valid(_ value: String, _ prefix: String = "") -> Bool {
        value.utf8.count == prefix.utf8.count + 32 && value.utf8.starts(with: prefix.utf8)
            && value.utf8.dropFirst(prefix.utf8.count).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func device(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }
}

enum PairedInputError: Error { case unavailable }
