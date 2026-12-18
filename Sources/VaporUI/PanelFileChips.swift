// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

/// References in agent text are inert until the person asks this Mac to
/// inspect one. Paths, URLs, and longer identifiers cannot become File tabs.
package struct PanelFileChips: View {
    let text: String
    @Environment(\.linkDestination) private var destination
    @Environment(\.panelLibrary) private var library

    package init(_ text: String) { self.text = text }

    private static let separators = Set(",;()[]{}<>\"'“”‘’\u{60}")

    static func ids(in text: String) -> [String] {
        guard text.utf8.count <= 1_048_576 else { return [] }
        func separator(_ c: Character) -> Bool {
            c.isWhitespace || separators.contains(c)
        }

        // Search the bytes once. Keep a string with the same contiguous storage
        // for checking character boundaries, even for a bridged NSString.
        var copy = text
        copy.makeContiguousUTF8()
        let source = copy
        let bytes = source.utf8
        let width = ConversationPanel.fileIDByteCount
        let underscore = UInt8(ascii: "_")
        return copy.withUTF8 { buffer in
            var result = [String]()
            var cursor = 1
            while cursor < buffer.count, let marker = buffer[cursor...].firstIndex(of: underscore) {
                cursor = marker + 1
                let offset = marker - 1
                let limit = offset + width
                guard limit <= buffer.count else { break }
                guard buffer[offset] == UInt8(ascii: "f") else { continue }

                // The payload cannot contain another underscore. Resume at that
                // marker so a short token before a real ID cannot hide it.
                if let next = buffer[cursor..<limit].firstIndex(of: underscore) {
                    cursor = next
                    continue
                }

                // As in the reader, allow punctuation and one trailing period.
                // A path, longer word or combining mark stays part of its token.
                let first = bytes.index(bytes.startIndex, offsetBy: offset)
                let last = bytes.index(first, offsetBy: width)
                guard let start = first.samePosition(in: source),
                      start == source.startIndex || separator(source[source.index(before: start)]),
                      let end = last.samePosition(in: source) else { continue }
                var after = end
                if after < source.endIndex, source[after] == "." { source.formIndex(after: &after) }
                guard after == source.endIndex || separator(source[after]) else { continue }

                let id = String(source[start..<end])
                guard PanelFile.validID(id), !result.contains(id) else { continue }
                result.append(id)
                if result.count == 8 { break }
            }
            return result
        }
    }

    package var body: some View {
        if let destination, let library {
            ForEach(Self.ids(in: text), id: \.self) { id in
                Chip(id: id, source: library, destination: destination).id(destination.subject)
            }
        }
    }

    private struct Chip: View {
        let id: String
        let source: PanelLibrary
        let destination: LinkDestination
        @State private var item: PanelFile?
        @State private var failed = false
        @State private var looking = false

        var body: some View {
            Button {
                if let item { destination.openFile(item.id) }
                else { failed = false; looking = true }
            } label: {
                HStack(spacing: 5) {
                    VaporGlyphIcon(glyph: .file, size: 13)
                    if let item {
                        Text(verbatim: item.name + " · " + item.typeLabel)
                            .lineLimit(1).truncationMode(.middle)
                        VaporGlyphIcon(glyph: .chevronRight, size: 12)
                    } else {
                        Text(verbatim: (looking ? "Checking" : failed ? "Retry file" : "Inspect file")
                            + " …" + id.suffix(8))
                    }
                }
            }
            .help(item.map { "Preview in Files · " + $0.mime } ?? "Check this Vapor File on this Mac")
            .accessibilityIdentifier((item == nil ? "vapor.files.inspect." : "vapor.files.open.") + id)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .disabled(looking)
            .task(id: looking) {
                guard looking else { return }
                let result = try? await PanelFile.read(source, destination.subject, id: id)
                guard !Task.isCancelled else { return }
                item = result
                failed = result == nil
                looking = false
            }
        }
    }
}
#endif
