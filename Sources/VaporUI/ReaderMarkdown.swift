// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI
import VaporCoreBindings

/// A data-only view of the same SDK runs used by the full history. Keep
/// unsupported blocks literal. The reader never searches raw text for URLs.
// spec[impl markdown.core.one] spec[impl markdown.source.utf8] spec[impl markdown.remote.no-fetch]
package enum ReaderMarkdown {
    package struct Span {
        package let text: String
        package var strong = false
        package var emphasis = false
        package var strike = false
        package var code = false
        package var address: String?
    }

    /// The full address can scroll without covering the controls. There is
    /// no hover or remote preview. The caller revalidates each intervention.
    // spec[impl markdown.link.target-shown] spec[impl markdown.link.person-opens]
    @MainActor package static func review(_ address: String, available: CGSize, open: OpenURLAction,
                                          current: @escaping () -> Bool, dismiss: @escaping () -> Void)
        -> (content: AnyView, keyDown: @MainActor (NSEvent) -> Bool)? {
        guard let link = MarkdownWebLink(address), available.width > 80, available.height > 100 else { return nil }
        let keyboard = MarkdownLinkActions.Keyboard()
        let actions = MarkdownLinkActions(link: link, dismiss: dismiss, addressHeight: max(48, available.height * 0.3),
                                          isCurrent: current, keyboard: keyboard)
        let content = AnyView(actions
            .environment(\.openURL, open)
            .frame(width: min(350, available.width - 40), alignment: .leading)
            .background(VaporTheme.panelBg, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(VaporTheme.rule))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
            // The window monitor can receive another key before SwiftUI
            // mounts the address. Only this visible review can take focus.
            .onAppear { keyboard.presented = true }
            .onDisappear {
                keyboard.presented = false
                keyboard.focus = nil
                dismiss()
            }
            .id(ObjectIdentifier(keyboard)))
        return (content, { actions.handleKeyDown($0, open: open) })
    }

    /// A chapter is limited to 2,048 Unicode scalars. Keep the same run
    /// budget as the full reader even across a burst of tiny paragraphs.
    package static func read(_ source: String) -> [Span]? {
        guard !source.isEmpty, source.utf8.count <= 8_192 else { return nil }
        // Plain sentences need no SDK crossing. Syntax and validation
        // always stay with the SDK and the existing paragraph projection.
        guard source.utf8.contains(where: {
            switch $0 {
            case 35, 42, 58, 95, 96, 126: true  // heading, emphasis, URL, code or strike
            default: false
            }
        }) else { return nil }
        let blocks = markdownDocument(source: source)
        guard !blocks.isEmpty, blocks.count <= MarkdownReading.runLimit else { return nil }
        let bytes = Array(source.utf8)
        var spans: [Span] = []
        var cursor = 0
        for block in blocks {
            guard block.start >= cursor, block.start < block.end, block.end <= bytes.count else { return nil }
            let start = Int(block.start), end = Int(block.end)
            if start > cursor { spans.append(Span(text: String(decoding: bytes[cursor..<start], as: UTF8.self))) }
            cursor = end
            let prose = block.kind == .paragraph || block.kind == .heading
            guard prose, block.marker.isEmpty, block.quoteDepth == 0, block.indent == 0, !block.runs.isEmpty else {
                spans.append(Span(text: String(decoding: bytes[start..<end], as: UTF8.self), code: block.kind == .code))
                continue
            }
            let captions = MarkdownWebLink.captions(block, source: source)
            let parts = MarkdownParagraph.project(block.runs, block: block, captions: captions,
                                                  heading: block.kind == .heading)
            guard !parts.isEmpty, spans.count + parts.count <= MarkdownReading.runLimit else { return nil }
            for part in parts {
                let run = part.run
                spans.append(Span(text: run.text, strong: run.strong, emphasis: run.emphasis,
                                  strike: run.strike, code: run.code, address: part.link?.url.absoluteString))
            }
            // Some SDK leaves include their trailing line break in the
            // source extent without putting it in the last displayed run.
            var suffix = end
            while suffix > start, bytes[suffix - 1] == 10 || bytes[suffix - 1] == 13 { suffix -= 1 }
            if suffix < end, parts.last?.run.text.last?.isNewline != true {
                spans.append(Span(text: String(decoding: bytes[suffix..<end], as: UTF8.self)))
            }
        }
        if cursor < bytes.count { spans.append(Span(text: String(decoding: bytes[cursor...], as: UTF8.self))) }
        guard spans.count <= MarkdownReading.runLimit,
              spans.contains(where: { $0.address != nil || $0.code || $0.strong || $0.emphasis || $0.strike }) else {
            return nil
        }
        return spans
    }
}
#endif
