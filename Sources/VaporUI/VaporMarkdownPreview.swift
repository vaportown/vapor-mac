// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings

/// Use the document reader's first-layout budget. The worker serializes
/// tall excerpts and holds no messages between calls.
actor MarkdownPreview {
    static let shared = MarkdownPreview()

    struct Input: Equatable, Sendable {
        let source: MarkdownSource
        let truncated: Bool

        /// A host excerpt can itself be a prefix. If its final word contains
        /// a URL we can show that word, but cannot identify its destination.
        private let incompleteWord: Bool

        init(_ text: String, end: VaporMarkdownPreview.SourceEnd = .complete) {
            let prefix = MarkdownReading.prefix(text, limit: 1_024)
            source = MarkdownSource(text: prefix)
            let clipped = prefix.utf8.count < text.utf8.count
            truncated = end == .truncated || clipped
            if clipped {
                let next = text.utf8.dropFirst(prefix.utf8.count).first ?? 0
                incompleteWord = ![9, 10, 13, 32].contains(next)
            } else {
                incompleteWord = end != .complete
            }
        }

        var parts: (markdown: String, literal: String?) {
            let text = source.text
            guard incompleteWord, let tail = text.split(whereSeparator: \.isWhitespace).last,
                  tail.endIndex == text.endIndex, tail.contains("://") else { return (text, nil) }
            return (String(text[..<tail.startIndex]), MarkdownReading.literalPreview(String(tail), limit: 512))
        }

        /// An ordinary line needs no parser, task, or second layout. Start with
        /// a letter to exclude lists and keep all markup and controls on the SDK.
        var plainText: String? {
            let scalars = source.text.unicodeScalars
            guard !truncated, source.text.utf8.count <= 512, !source.text.contains("://"),
                  let first = scalars.first,
                  first.isASCII, first.properties.isAlphabetic, scalars.last != " ",
                  scalars.allSatisfy({
                      switch $0 {
                      case "A"..."Z", "a"..."z", "0"..."9", " ", "!", "'", "(", ")", ",", "-", ".", "/", ":", "?": true
                      default: false
                      }
                  }) else { return nil }
            return source.text
        }

        var fallback: String {
            if MarkdownReading.containsMedia(source.text) { return "Formatting…" }
            let visible = MarkdownReading.literalPreview(source.text, limit: 512)
            return visible.replacingOccurrences(of: "\n", with: " ")
                + (truncated || source.text.utf8.count > 512 ? "…" : "")
        }
    }

    struct Row: Sendable {
        let input: Input
        let spans: [MarkdownParagraph.Span]

        func cached(for input: Input) -> [MarkdownParagraph.Span]? {
            self.input == input ? spans : nil
        }
    }

    /// The row owns its projection. SwiftUI can lay out a linked row at
    /// multiple widths without parsing again or showing a raw URL first.
    @MainActor
    final class Inline: ObservableObject {
        private var row: Row?

        func read(_ input: Input) -> Row? {
            if let row, row.input == input { return row }
            row = MarkdownReading.fitsInline(input.source.text) ? MarkdownPreview.project(input) : nil
            return row
        }
    }

    func render(_ input: Input) -> Row? {
        guard !Task.isCancelled else { return nil }
        return Self.project(input)
    }

    // spec[impl markdown.rich.shared] spec[impl markdown.remote.no-fetch]
    fileprivate nonisolated static func project(_ input: Input) -> Row {
        var spans = [MarkdownParagraph.Span]()
        var bytes = 0
        var clipped = false
        func append(_ span: MarkdownParagraph.Span) {
            guard !span.run.text.isEmpty, !clipped else { return }
            bytes += span.run.text.utf8.count
            guard bytes <= 1_536, spans.count < 32 else { clipped = true; return }
            var flat = span
            flat.run.text = span.run.text.replacingOccurrences(of: "\n", with: " ")
            spans.append(flat)
        }
        let (markdown, literal) = input.parts
        var clippedMedia = false
        for block in markdownDocument(source: markdown) {
            if clipped { break }
            if block.kind == .rule { continue }
            if !spans.isEmpty { append(.text(block.marker.isEmpty ? " · " : " ", label: true)) }
            if !block.marker.isEmpty { append(.text(block.marker + " ", label: true)) }
            if let sketch = MarkdownReading.sketch(block, in: markdown) {
                append(.text(sketch.ariaLabel))
                continue
            }
            if let image = MarkdownReading.image(block, in: markdown) {
                append(.text(image.alt))
                continue
            }
            // A preview can end before the closing fence. Leave validation
            // to the full reader and never fetch more bytes for this row.
            if input.truncated, block.kind == .code, block.end == markdown.utf8.count,
               block.info == "vapor-sketch" || block.info == "vapor-image" {
                // A URL inside the last JSON word may have been split off
                // to avoid turning an incomplete address into a link.
                clippedMedia = true
                append(.text(block.info == "vapor-sketch" ? "Diagram" : "Image"))
                continue
            }
            let heading = block.kind == .heading || block.kind == .tableHeader
            let groups = block.cells.isEmpty ? [block.runs] : block.cells.map(\.runs)
            let captions = MarkdownWebLink.captions(block, source: markdown)
            for (index, runs) in groups.enumerated() {
                if index > 0 { append(.text(" · ", label: true)) }
                for span in MarkdownParagraph.project(runs, block: block, captions: captions, heading: heading) {
                    append(span)
                }
            }
        }
        if let literal, !clippedMedia {
            if !spans.isEmpty { append(.text(" ")) }
            append(.text(literal))
        }
        if spans.isEmpty { spans = [.text(input.fallback)] }
        else if clipped || input.truncated { spans.append(.text("…")) }
        return Row(input: input, spans: spans)
    }
}

/// Use the same Markdown for a read-only row and its detail. A prefix
/// such as "Question" belongs to the interface, outside the authored text.
public struct VaporMarkdownPreview: View {
    /// A search excerpt with folded whitespace can end inside a word even
    /// when shorter than the host limit. Only append an ellipsis for a known cut.
    public enum SourceEnd: Sendable { case complete, truncated, unverified }

    /// Retained labels must defer the same titles to the rich, interactive renderer.
    package static func literalTitle(_ source: String) -> String? {
        MarkdownPreview.Input(source).plainText
    }

    // spec[impl markdown.rich.shared] spec[impl markdown.remote.no-fetch]
    /// A retained card is one button. Use the inline reader's visible runs,
    /// including captions, without carrying any link actions into that button.
    package nonisolated static func cardText(_ source: String) -> String {
        let input = MarkdownPreview.Input(source)
        if let plain = input.plainText { return plain }
        return MarkdownPreview.project(input).spans.map(\.run.text).joined()
    }

    public enum Role: Sendable {
        case prose, title, heading

        func literal(_ text: String, size: CGFloat, prefix: String, suffix: String) -> Text {
            let body = Text(verbatim: text).font(font(size))
            if prefix.isEmpty && suffix.isEmpty { return body }
            return Text("\(prefix)\(body)\(suffix)").font(VaporFont.regular(size))
        }

        private func font(_ size: CGFloat) -> Font {
            switch self {
            case .prose: VaporFont.reading(size)
            case .title: VaporFont.regular(size)
            case .heading: VaporFont.bold(size)
            }
        }
    }

    private let input: MarkdownPreview.Input
    private let size: CGFloat
    private let role: Role
    private let ink: Color?
    private let prefix: String
    private let suffix: String
    private let selectable: Bool

    public init(_ source: String, size: CGFloat = 12, role: Role = .prose, ink: Color? = nil,
                prefix: String = "", suffix: String = "", end: SourceEnd = .complete, selectable: Bool = false) {
        input = MarkdownPreview.Input(source, end: end)
        self.selectable = selectable
        self.size = size
        self.role = role
        self.ink = ink
        self.prefix = prefix
        self.suffix = suffix
    }

    public var body: some View {
        if let text = input.plainText {
            role.literal(text, size: size, prefix: prefix, suffix: suffix)
        } else {
            Formatted(input: input, size: size, role: role, ink: ink, prefix: prefix, suffix: suffix, selectable: selectable)
        }
    }

    private struct Formatted: View {
        let input: MarkdownPreview.Input
        let size: CGFloat
        let role: Role
        let ink: Color?
        let prefix: String
        let suffix: String
        let selectable: Bool
        @StateObject private var inline = MarkdownPreview.Inline()
        @State private var row: MarkdownPreview.Row?
        @State private var selected: MarkdownWebLink?
        @Environment(\.openURL) private var openURL

        private func decorated(_ spans: [MarkdownParagraph.Span]) -> [MarkdownParagraph.Span] {
            var value = spans
            if role == .title {
                for index in value.indices { value[index].label = true }
            }
            if !prefix.isEmpty { value.insert(.text(prefix, label: true), at: 0) }
            if !suffix.isEmpty { value.append(.text(suffix, label: true)) }
            return value
        }

        var body: some View {
            let cached = inline.read(input)?.spans ?? row?.cached(for: input)
            Group {
                if let cached {
                    VStack(alignment: .leading, spacing: 4) {
                        MarkdownParagraph(spans: decorated(cached), size: size, title: role == .heading,
                                          open: openURL, compact: true, selectable: selectable, ink: ink)
                            .environment(\.openURL, MarkdownLinkActions.reveal($selected))
                            .markdownRowLinks(cached)
                        if let selected, cached.contains(where: { $0.link == selected }) {
                            MarkdownLinkActions(link: selected, dismiss: { self.selected = nil })
                        }
                    }
                } else {
                    role.literal(input.fallback, size: size, prefix: prefix, suffix: suffix)
                        .task(id: input) {
                            guard let ready = await MarkdownPreview.shared.render(input), !Task.isCancelled else { return }
                            row = ready
                        }
                }
            }
            .onChange(of: input) { _, _ in
                selected = nil
                if row?.input != input { row = nil }
            }
        }
    }
}

/// A cell presents one accessibility element. Pass its parsed destinations
/// up to that element so VoiceOver can offer the same links as the pointer.
// spec[impl ui.grid.assistive] spec[impl markdown.link.person-opens]
private struct MarkdownDestinations: PreferenceKey {
    static let defaultValue = [URL]()
    static func reduce(value: inout [URL], nextValue: () -> [URL]) {
        value.append(contentsOf: nextValue())
    }
}

private struct MarkdownRowActions: ViewModifier {
    @Environment(\.accessibilityEnabled) private var enabled
    @Environment(\.openURL) private var openURL
    @State private var links = [URL]()

    func body(content: Content) -> some View {
        if enabled {
            content
                .onPreferenceChange(MarkdownDestinations.self) { [targets = $links] urls in
                    var seen = Set<URL>()
                    targets.wrappedValue = urls.filter { seen.insert($0).inserted }
                }
                .accessibilityActions {
                    ForEach(links, id: \.self) { url in
                        Button {
                            if links.contains(url) { openURL(url) }
                        } label: {
                            Text(verbatim: "Open " + url.absoluteString)
                        }
                    }
                }
        } else {
            content
        }
    }
}

extension View {
    func markdownRowLinks(_ spans: [MarkdownParagraph.Span]) -> some View {
        transformPreference(MarkdownDestinations.self) { links in
            links.append(contentsOf: spans.compactMap { $0.link?.url })
        }
    }

    public func markdownRowActions() -> some View { modifier(MarkdownRowActions()) }
}
