// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The same edit fence accepted by Vapor UI 0.1.6. Only appearance is proposed.
/// Source, reader, personal Field permission and recipient are always separate.
public struct ScopedFuelPresentation: Equatable, Sendable {
    public let layout: ScopedSessionsLayout
    public let instance: UUID
    public let generation: UUID

    private struct IgnoredValue: Decodable { init(from decoder: Decoder) {} }

    public static func document(revision: UInt64) -> String {
        "```vapor-view-edit\n{\"viewId\":\"sessions\",\"baseRevision\":\(revision),\"edits\":[{\"op\":\"showFuelWindow\"}]}\n```"
    }

    public init?(source: String, layout: ScopedSessionsLayout, instance: UUID, generation: UUID) {
        guard source.utf8.count <= 1024 else { return nil }
        var text = source.replacingOccurrences(of: "\r\n", with: "\n")
        while let last = text.last, last.isWhitespace { text.removeLast() }
        let fence = "```vapor-view-edit\n"
        guard text.hasPrefix(fence), text.hasSuffix("\n```") else { return nil }
        let raw = Data(text.dropFirst(fence.count).dropLast(4).utf8)
        struct Body: Decodable {
            let viewId: String
            let baseRevision: UInt64
            let edits: [[String: String]]
        }
        guard PortableViewJSON.accepts(raw, unsignedIntegersOnly: true),
              let shape = try? JSONDecoder().decode([String: IgnoredValue].self, from: raw),
              Set(shape.keys) == ["viewId", "baseRevision", "edits"],
              let body = try? JSONDecoder().decode(Body.self, from: raw),
              body.viewId == "sessions", body.baseRevision == layout.revision,
              body.edits == [["op": "showFuelWindow"]]
        else { return nil }
        self.layout = layout
        self.instance = instance
        self.generation = generation
    }
}
