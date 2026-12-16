// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI

/// Keep the visible text, line breaks, selection, and pointer targets in
/// the same text container. A long address can wrap across several lines.
struct MarkdownLinkText: NSViewRepresentable {
    // Space for the outside edges of wrapped chips. Prose keeps the same
    // leading edge as a paragraph with no links.
    static let gutter: CGFloat = 3
    let spans: [MarkdownParagraph.Span]
    let size: CGFloat
    let title: Bool
    let open: OpenURLAction
    @Environment(\.openURL) private var reveal
    @Environment(VaporOverlayCoordinator.self) private var menus: VaporOverlayCoordinator?

    func makeNSView(context: Context) -> MarkdownLinkView {
        let view = MarkdownLinkView(usingTextLayoutManager: false)
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.textContainerInset = CGSize(width: Self.gutter, height: 0)
        view.layoutManager?.delegate = view
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.allowsUndo = false
        view.isAutomaticLinkDetectionEnabled = false
        return view
    }

    func updateNSView(_ view: MarkdownLinkView, context: Context) {
        view.menus = menus
        view.openLink = open
        view.revealLink = reveal
        view.previews = context.environment.markdownLinkPreviews
        view.install(spans, style: MarkdownTextStyle(size: size, title: title), enabled: context.environment.isEnabled)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownLinkView, context: Context) -> CGSize? {
        nsView.measure(proposal.width)
    }

    static func dismantleNSView(_ nsView: MarkdownLinkView, coordinator: ()) {
        nsView.stopTrackingLink()
    }
}

struct MarkdownTextStyle: Equatable {
    let size: CGFloat
    let title: Bool
    var reading = VaporAppearanceModel.shared.readingFace.registeredPostScriptName
    var ui = VaporAppearanceModel.shared.typography.ui.registeredPostScriptName
    var code = VaporAppearanceModel.shared.typography.code.registeredPostScriptName
    var ink = VaporTheme.inkNSColor
    var codeInk = NSColor(VaporTheme.codeInk)
    var accent = NSColor(VaporTheme.accent)

    private func mono(_ size: CGFloat, bold: Bool = false) -> NSFont {
        let name = bold ? VaporFontRegistry.boldPostScriptName : VaporFontRegistry.regularPostScriptName
        return NSFont(name: name, size: size) ?? .monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
    }

    func attributes(for span: MarkdownParagraph.Span) -> [NSAttributedString.Key: Any] {
        let run = span.run
        let link = span.link != nil
        let bold = !link && (run.strong || (title && !run.code))
        let name = link ? ui : run.code ? code : title ? ui : reading
        let points = link || run.code ? size - 1 : size
        let face = name.flatMap { NSFont(name: $0, size: points) } ?? mono(points, bold: bold)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: face, .foregroundColor: run.code ? codeInk : ink,
        ]
        // A chosen reading face may have only its regular cut installed.
        if bold && !face.fontDescriptor.symbolicTraits.contains(.bold) { attributes[.strokeWidth] = -3 }
        if run.emphasis && !link { attributes[.obliqueness] = 0.18 }
        if run.strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }
}

struct MarkdownChip {
    let link: MarkdownWebLink
    let request: MarkdownLinkRequest?
    let range: NSRange
    let width: CGFloat

    /// One small reserved space for the leading mark. The rest remains
    /// text, so line breaks and selections inside an address work normally.
    init(link: MarkdownWebLink, label: String, attributes: [NSAttributedString.Key: Any],
         size: CGFloat, in text: NSMutableAttributedString) {
        self.link = link
        request = MarkdownLinkRequest(link)
        let start = text.length
        var prefix = attributes
        prefix[.kern] = size
        text.append(NSAttributedString(string: "\u{00A0}", attributes: prefix))
        text.append(NSAttributedString(string: label + "\u{202F}", attributes: attributes))
        range = NSRange(location: start, length: text.length - start)
        width = ceil(text.attributedSubstring(from: range).size().width)
    }

    // Use the actual glyphs, not the nearest insertion point. In particular,
    // whitespace to the right of a short line must not open the last link.
    @MainActor func rects(in layout: NSLayoutManager, container: NSTextContainer) -> [CGRect] {
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rects = [CGRect]()
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, _ in
            let part = NSIntersectionRange(line, glyphs)
            let rect = layout.boundingRect(forGlyphRange: part, in: container).intersection(used)
            if !rect.isEmpty {
                let extra = MarkdownLinkText.gutter
                let left = part.location == glyphs.location ? 0 : extra
                let right = NSMaxRange(part) == NSMaxRange(glyphs) ? 0 : extra
                rects.append(CGRect(x: rect.minX - left, y: rect.minY, width: rect.width + left + right, height: rect.height))
            }
        }
        return rects
    }
}
#endif
