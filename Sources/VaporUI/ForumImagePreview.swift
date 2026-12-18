// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings
import VaporMacCore

package typealias ForumImagePreview = @MainActor (ForumImage) -> AnyView

package extension EnvironmentValues {
    /// Supplied by a workspace for its current visit. Only the saved post
    /// reader can offer the action. Constructing a row must never open a file.
    @Entry var forumImagePreview: ForumImagePreview?
}

extension MarkdownReading {
    nonisolated static func containsMedia(_ text: String) -> Bool {
        text.utf8.contains(96) && (text.contains("```vapor-sketch\n") || text.contains("```vapor-image\n"))
    }

    // spec[impl forum.page.rich] spec[impl markdown.remote.no-fetch]
    nonisolated static func image(_ block: MarkdownBlock, in source: String) -> ForumImage? {
        guard block.kind == .code, block.info == "vapor-image", block.quoteDepth == 0,
              block.marker.isEmpty, block.indent == 0, block.end > block.start,
              block.end <= source.utf8.count, block.end - block.start <= 2_080 else { return nil }
        let bytes = source.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: Int(block.start))
        let end = bytes.index(start, offsetBy: Int(block.end - block.start))
        guard start == bytes.startIndex || bytes[bytes.index(before: start)] == 10 else { return nil }
        var raw = bytes[start..<end]
        if raw.last == 10 { raw = raw.dropLast() }
        else if end != bytes.endIndex, bytes[end] != 10 { return nil }
        let opening = "```vapor-image\n".utf8
        let closing = "\n```".utf8
        guard raw.count > opening.count + closing.count, raw.starts(with: opening),
              raw.suffix(closing.count).elementsEqual(closing) else { return nil }
        let line = raw.dropFirst(opening.count).dropLast(closing.count)
        return ForumImage.read(String(decoding: line, as: UTF8.self))
    }
}
