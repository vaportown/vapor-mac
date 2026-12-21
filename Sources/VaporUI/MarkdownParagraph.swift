// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings

// spec[impl markdown.core.one] spec[impl markdown.source.utf8]
struct MarkdownParagraph: View {
    struct Span: Equatable, Sendable {
        var run: MarkdownRun
        let link: MarkdownWebLink?
        var label = false

        // spec[impl ui.design.site-and-app]
        // Resolve the face once for both AppKit paragraphs and SwiftUI text.
        // Bold and italic change weight and shape without changing the role.
        func role(title: Bool) -> VaporTextRole {
            if run.code { return .code }
            if link != nil || title || label { return .ui }
            return .reading
        }

        /// An address field is one destination, including punctuation at its
        /// end. Prose tokenization would turn a final period into a full stop.
        static func address(_ source: String) -> Self? {
            guard let link = MarkdownWebLink(source) else { return nil }
            return Span(run: text(link.label).run, link: link)
        }

        static func text(_ text: String, label: Bool = false) -> Self {
            Span(run: MarkdownRun(text: text, strong: false, emphasis: false, strike: false,
                                  code: false, destination: false), link: nil, label: label)
        }
    }

    let spans: [Span]
    let size: CGFloat
    let title: Bool
    let open: OpenURLAction
    var compact = false
    var selectable = false
    var ink: Color?
    var revision: Int?

    /// Both a document and a line-limited row use this projection. The SDK
    /// owns Markdown syntax. Only eligible runs can become web destinations.
    nonisolated static func project(_ runs: [MarkdownRun], block: MarkdownBlock,
                                    captions: [Int: MarkdownWebLink.Caption] = [:], heading: Bool = false) -> [Span] {
        var spans = [Span]()
        var remaining = MarkdownWebLink.limit - captions.count
        for (index, original) in runs.enumerated() {
            if captions[index - 1] != nil { continue }
            let caption = captions[index]
            var part = original
            if let caption { part.text.removeLast(caption.name.count) }
            if block.kind == .code { part.code = true }
            if heading { part.strong = true }
            func append(_ text: String, link: MarkdownWebLink? = nil) {
                guard !text.isEmpty else { return }
                var run = part
                run.text = text
                spans.append(Span(run: run, link: link, label: heading))
            }
            let links = block.kind == .literal ? [] : MarkdownWebLink.matches(part, limit: remaining)
            defer { if let caption { append(caption.name, link: caption.link) } }
            guard !links.isEmpty else { append(part.text); continue }
            remaining -= links.count
            var start = part.text.startIndex
            for (range, link) in links {
                append(String(part.text[start..<range.lowerBound]))
                append(link.label, link: link)
                start = range.upperBound
            }
            append(String(part.text[start...]))
        }
        return spans
    }

    // Keep the inexpensive SwiftUI path for ordinary paragraphs. A linked
    // paragraph has one text view, including the text between chips.
    var body: some View {
        #if os(macOS)
        if spans.contains(where: { $0.link != nil }) {
            MarkdownLinkText(spans: spans, size: size, title: title, open: open, compact: compact,
                             selectable: !compact || selectable, ink: ink, revision: revision)
                .padding(.horizontal, -MarkdownLinkText.gutter)
                .accessibilityRepresentation { accessibleLinks.id(revision) }
        } else {
            Text(formatted)
        }
        #else
        Text(formatted)
        #endif
    }

    #if os(macOS)
    // spec[impl markdown.link.target-shown] spec[impl markdown.link.person-opens]
    private var accessibleLinks: some View {
        VStack(alignment: .leading) {
            Text(verbatim: spans.map(\.run.text).joined())
            ForEach(spans.indices, id: \.self) { index in
                if let link = spans[index].link {
                    Link(destination: link.url) { Text(verbatim: spans[index].run.text) }
                        .accessibilityIdentifier("vapor.markdown.link")
                        .accessibilityHint("Review the full address before opening")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
    #endif

    private var formatted: AttributedString {
        var value = AttributedString()
        let prose = VaporFont.reading(size)
        let interface = title ? VaporFont.bold(size) : VaporFont.regular(size)
        let code = VaporFont.code(max(10, size - 1))
        for span in spans {
            let part = span.run
            var face: Font = switch span.role(title: title) {
            case .reading: prose
            case .ui: interface
            case .code: code
            }
            if part.strong { face = face.bold() }
            if part.emphasis { face = face.italic() }
            var run = AttributedString(part.text)
            run.font = face
            if part.strike { run.strikethroughStyle = .single }
            if part.code { run.foregroundColor = VaporTheme.codeInk }
            #if os(iOS)
            if let link = span.link {
                let glyph = link.forge?.glyph ?? VaporGlyph.globe.rawValue
                let icon = VaporFontRegistry.isRegularAvailable ? glyph : "↗"
                var badge = AttributedString("\u{202F}\(icon)\u{00A0}")
                badge.font = VaporFont.hostRegular(size)
                run.font = VaporFont.regular(size - 1)
                run = badge + run + AttributedString("\u{202F}")
                run.backgroundColor = VaporTheme.accent.opacity(0.16)
                run.foregroundColor = VaporTheme.ink
                run.link = link.url
            }
            #endif
            value.append(run)
        }
        return value
    }
}
