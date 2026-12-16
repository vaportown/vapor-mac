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
    let compact: Bool
    let selectable: Bool
    let ink: Color?
    @Environment(\.openURL) private var reveal
    @Environment(VaporOverlayCoordinator.self) private var menus: VaporOverlayCoordinator?

    func makeNSView(context: Context) -> MarkdownLinkView {
        let view = MarkdownLinkView(usingTextLayoutManager: false)
        view.addGestureRecognizer(MarkdownChipPress())
        view.drawsBackground = false
        view.isEditable = false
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
        if view.isSelectable != selectable { view.isSelectable = selectable }
        view.menus = menus
        view.openLink = open
        view.revealLink = reveal
        view.previews = context.environment.markdownLinkPreviews
        var style = MarkdownTextStyle(size: size, title: title)
        style.compact = compact
        style.lines = compact ? context.environment.lineLimit ?? 0 : 0
        if let ink { style.ink = NSColor(ink) }
        view.install(spans, style: style, enabled: context.environment.isEnabled)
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
    var compact = false
    var lines = 0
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
        let name: String? = switch span.role(title: title) {
        case .ui: ui
        case .reading: reading
        case .code: code
        }
        let points = link || run.code ? max(10, size - 1) : size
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
#endif
