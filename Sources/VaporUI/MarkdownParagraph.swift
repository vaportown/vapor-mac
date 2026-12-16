// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings

// spec[impl markdown.core.one] spec[impl markdown.source.utf8]
struct MarkdownParagraph: View {
    struct Span: Equatable {
        let run: MarkdownRun
        let link: MarkdownWebLink?
    }

    let spans: [Span]
    let size: CGFloat
    let title: Bool
    let open: OpenURLAction

    init(_ runs: [MarkdownRun], entry: MarkdownReading.Entry, size: CGFloat, title: Bool, open: OpenURLAction) {
        self.size = size
        self.title = title
        self.open = open
        var spans = [Span]()
        // A single SDK run can contain hundreds of short web addresses.
        // Leave the rest visible as text within the page budget.
        var remaining = MarkdownWebLink.limit - entry.captions.count
        for (index, original) in runs.enumerated() {
            if entry.captions[index - 1] != nil { continue }
            let caption = entry.captions[index]
            var part = original
            if let caption { part.text.removeLast(caption.name.count) }
            func append(_ text: String, link: MarkdownWebLink? = nil) {
                guard !text.isEmpty else { return }
                var run = part
                run.text = text
                spans.append(Span(run: run, link: link))
            }
            let links = entry.block.kind == .literal ? [] : MarkdownWebLink.matches(part, limit: remaining)
            defer { if let caption { append(caption.name, link: caption.link) } }
            guard !links.isEmpty else { append(part.text); continue }
            remaining -= links.count
            var start = part.text.startIndex
            for (range, link) in links {
                append(String(part.text[start..<range.lowerBound]))
                #if os(macOS)
                append(link.label, link: link)
                #else
                append(link.reference?.label ?? link.url.absoluteString, link: link)
                #endif
                start = range.upperBound
            }
            append(String(part.text[start...]))
        }
        self.spans = spans
    }

    // Keep the inexpensive SwiftUI path for ordinary paragraphs. A linked
    // paragraph has one selectable view, including the text between chips.
    var body: some View {
        #if os(macOS)
        if spans.contains(where: { $0.link != nil }) {
            MarkdownLinkText(spans: spans, size: size, title: title, open: open)
                .padding(.horizontal, -MarkdownLinkText.gutter)
                .accessibilityRepresentation { accessibleLinks }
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
        let prose = title ? VaporFont.bold(size) : VaporFont.prose(size)
        let code = VaporFont.code(size - 1, inheriting: VaporFont.hostRegular(size - 1))
        for span in spans {
            let part = span.run
            var face = part.code ? code : prose
            if part.strong { face = face.bold() }
            if part.emphasis { face = face.italic() }
            var run = AttributedString(part.text)
            run.font = face
            if part.strike { run.strikethroughStyle = .single }
            if part.code { run.foregroundColor = VaporTheme.codeInk }
            #if os(iOS)
            if let link = span.link {
                if let forge = link.reference?.forge {
                    let icon = VaporFontRegistry.isRegularAvailable
                    var badge = AttributedString(icon ? "\u{202F}\(forge.glyph)\u{00A0}" : "\(forge.name)\u{00A0}")
                    badge.font = icon ? VaporFont.hostRegular(size - 1) : code
                    run.font = code
                    run = badge + run + AttributedString("\u{202F}")
                    run.backgroundColor = VaporTheme.accent.opacity(0.16)
                    run.foregroundColor = VaporTheme.ink
                } else {
                    run.underlineStyle = .single
                    run.foregroundColor = VaporTheme.accent
                }
                run.link = link.url
            }
            #endif
            value.append(run)
        }
        return value
    }
}
