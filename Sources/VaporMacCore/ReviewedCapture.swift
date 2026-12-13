// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A single reviewed copy. The transfer and draft store never need the source name or path.
// spec[impl files.ingest.bytes-not-paths]
public struct ReviewedCapture: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case jpeg, pdf, text }
    public static let maximumBytes = 256 * 1024
    public static let feature = "dispatch-capture-v1"
    public let kind: Kind
    public let data: Data

    public init?(kind: Kind, data: Data) {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { return nil }
        switch kind {
        case .jpeg:
            guard data.starts(with: [0xff, 0xd8, 0xff]), data.suffix(2) == Data([0xff, 0xd9]) else { return nil }
        case .pdf:
            guard data.starts(with: "%PDF-".utf8) else { return nil }
        case .text:
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { return nil }
        }
        self.kind = kind
        self.data = data
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let capture = try Self(kind: container.decode(Kind.self, forKey: .kind),
                                     data: container.decode(Data.self, forKey: .data)) else {
            throw DecodingError.dataCorruptedError(forKey: .data, in: container, debugDescription: "Invalid attachment.")
        }
        self = capture
    }

    #if !VAPOR_SHARE_EXTENSION
    // spec[impl naming.compat.features]
    public static func route(_ selection: SessionModelPreference, host: String,
                             features: DaemonFeatures?, needsFile: Bool) throws -> SessionModelPreference {
        guard !host.isEmpty, let features, SessionIdentity.same(features.host, host),
              !needsFile || features.features.contains(feature),
              let route = try selection.dispatchRoute(features: features) else {
            throw VaporClientError.httpError(statusCode: 422, message: "Update Vapor on the selected Mac before sending this session.")
        }
        return route
    }
    #endif
}
