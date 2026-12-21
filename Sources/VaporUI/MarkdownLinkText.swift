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
    var revision: Int?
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
        view.install(spans, style: style, enabled: context.environment.isEnabled, revision: revision)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownLinkView, context: Context) -> CGSize? {
        nsView.measure(proposal.width)
    }

    static func dismantleNSView(_ nsView: MarkdownLinkView, coordinator: ()) {
        nsView.stopTrackingLink()
        nsView.openLink = nil
        nsView.revealLink = nil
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

    // The text and destination can change without changing the typography.
    struct Traits: Hashable {
        let role: VaporTextRole
        let link: Bool
        let bold: Bool
        let italic: Bool
        let strike: Bool
    }

    func traits(for span: MarkdownParagraph.Span) -> Traits {
        let run = span.run
        let link = span.link != nil
        return Traits(role: span.role(title: title), link: link,
                      bold: !link && (run.strong || (title && !run.code)),
                      italic: run.emphasis && !link, strike: run.strike)
    }

    func attributes(for traits: Traits) -> [NSAttributedString.Key: Any] {
        let name: String? = switch traits.role {
        case .ui: ui
        case .reading: reading
        case .code: code
        }
        let points = traits.link || traits.role == .code ? max(10, size - 1) : size
        let face = name.flatMap { NSFont(name: $0, size: points) } ?? mono(points, bold: traits.bold)
        var attributes: [NSAttributedString.Key: Any] = [
            .font: face, .foregroundColor: traits.role == .code ? codeInk : ink,
        ]
        // A chosen reading face may have only its regular cut installed.
        if traits.bold && !face.fontDescriptor.symbolicTraits.contains(.bold) { attributes[.strokeWidth] = -3 }
        if traits.italic { attributes[.obliqueness] = 0.18 }
        if traits.strike { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }
}
#endif
