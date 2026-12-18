// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A saved post describes one immutable PNG. Reading a description never
/// opens a file. The selected session must separately authorize a preview.
// spec[impl forum.page.rich]
public struct ForumImage: Equatable, Sendable {
    public let file: String
    public let sha256: String
    public let mime: String
    public let bytes: Int
    public let alt: String

    private struct Reference: Decodable {
        let file, sha256, mime, alt: String
        let bytes: Int
    }

    private init(_ reference: Reference) {
        file = reference.file
        sha256 = reference.sha256
        mime = reference.mime
        bytes = reference.bytes
        alt = reference.alt
    }

    /// Only the JSON line inside a complete, top-level vapor-image fence.
    public static func read(_ source: String) -> Self? {
        guard source.utf8.count <= 2_048, !source.utf8.contains(10), !source.utf8.contains(13) else { return nil }
        let data = Data(source.utf8)
        guard PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object.count == 5, let value = try? JSONDecoder().decode(Reference.self, from: data),
              ConversationPanel.validFileID(value.file), value.mime == "image/png",
              value.sha256.utf8.count == 64,
              value.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              (1...4_194_304).contains(value.bytes), (1...256).contains(value.alt.utf8.count),
              value.alt == value.alt.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.alt.unicodeScalars.contains(where: {
                  switch $0.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: true
                  default: false
                  }
              }) else { return nil }
        return Self(value)
    }
}
