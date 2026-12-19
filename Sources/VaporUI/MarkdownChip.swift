// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI

/// A fragment keeps the line's full pointer target. Its border and mark
/// share an optical center on the label's baseline, independent of leading.
struct MarkdownChip {
    struct Fragment {
        let hit: CGRect
        let border: CGRect
        let mark: CGRect?
    }

    let link: MarkdownWebLink
    let request: MarkdownLinkRequest?
    let range: NSRange
    let width: CGFloat
    private let side: CGFloat
    private let centerAboveBaseline: CGFloat
    private static let inset: CGFloat = 2.5
    private static let gap: CGFloat = 2.5

    /// Reuse only the two blank runs around a link. The label, its
    /// optical center, and its measured width belong to this occurrence.
    struct Spacing {
        let font: NSFont
        let side: CGFloat
        let leading: NSAttributedString
        let trailing: NSAttributedString

        init(_ attributes: [NSAttributedString.Key: Any], size: CGFloat) {
            font = attributes[.font] as? NSFont ?? .systemFont(ofSize: size)
            side = (font.pointSize * 0.88).rounded()
            func space(_ character: String, width: CGFloat) -> NSAttributedString {
                var adjusted = attributes
                adjusted[.kern] = width - character.size(withAttributes: attributes).width
                return NSAttributedString(string: character, attributes: adjusted)
            }
            leading = space("\u{00A0}", width: MarkdownChip.inset + side + MarkdownChip.gap)
            trailing = space("\u{202F}", width: 3)
        }
    }

    init(link: MarkdownWebLink, label: String, attributes: [NSAttributedString.Key: Any],
         spacing: Spacing, in text: NSMutableAttributedString) {
        self.link = link
        request = MarkdownLinkRequest(link)
        let font = spacing.font
        side = spacing.side
        // Caps and digits sit higher than lowercase labels with descenders.
        // Bound the correction for punctuation, accents, and mixed scripts.
        let content = NSAttributedString(string: label, attributes: attributes)
        let line = CTLineCreateWithAttributedString(content)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        centerAboveBaseline = bounds.isEmpty ? font.xHeight / 2
            : min(font.capHeight / 2, max(font.xHeight * 0.4, bounds.midY))
        let start = text.length
        text.append(spacing.leading)
        text.append(content)
        text.append(spacing.trailing)
        range = NSRange(location: start, length: text.length - start)
        width = ceil(text.attributedSubstring(from: range).size().width)
    }

    /// Use the actual visible glyphs. A truncation token or the space to
    /// the right of a short line belongs to the enclosing session button.
    @MainActor func fragments(in layout: NSLayoutManager, container: NSTextContainer, origin: CGPoint) -> [Fragment] {
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var result = [Fragment]()
        layout.enumerateLineFragments(forGlyphRange: glyphs) { lineBox, used, _, line, _ in
            let omitted = layout.truncatedGlyphRange(inLineFragmentForGlyphAt: line.location)
            let end = min(NSMaxRange(line), omitted.location)
            guard end > line.location else { return }
            let visible = NSRange(location: line.location, length: end - line.location)
            let part = NSIntersectionRange(visible, glyphs)
            guard part.length > 0 else { return }
            let rect = layout.boundingRect(forGlyphRange: part, in: container).intersection(used)
            guard !rect.isEmpty else { return }
            let first = part.location == glyphs.location
            let extra = MarkdownLinkText.gutter
            let left = first ? 0 : extra
            let right = NSMaxRange(part) == NSMaxRange(glyphs) || omitted.location == end ? 0 : extra
            let hit = CGRect(x: rect.minX - left + origin.x, y: rect.minY + origin.y,
                             width: rect.width + left + right, height: rect.height)
            let baseline = origin.y + lineBox.minY + layout.location(forGlyphAt: part.location).y
            let center = baseline - centerAboveBaseline
            let height = min(side + 3.5, hit.height - 0.5)
            let border = CGRect(x: hit.minX, y: center - height / 2, width: hit.width, height: height)
            let mark = CGRect(x: hit.minX + Self.inset, y: center - side / 2, width: side, height: side)
            result.append(Fragment(hit: hit, border: border, mark: first && mark.maxX <= hit.maxX ? mark : nil))
        }
        return result
    }
}

/// Fit the ink, including the three Vapor ribbons, into the same square.
/// Cached paths contain only bundled artwork, never message content.
@MainActor
enum MarkdownChipMark {
    private static let vapor: CGPath = {
        let path = CGMutablePath()
        for part in [VaporMarkShape.Part.left, .right, .middle] {
            path.addPath(VaporMarkShape(part: part).path(in: CGRect(x: 0, y: 0, width: 100, height: 100)).cgPath)
        }
        return path
    }()

    private static var paths = [String: CGPath]()

    private static func outline(_ link: MarkdownWebLink) -> CGPath? {
        if link.url.host()?.lowercased() == "vapor.town" { return vapor }
        let font = NSFont(name: VaporFontRegistry.regularPostScriptName, size: 100)
        let icon = font == nil ? "↗" : (link.forge?.glyph ?? VaporGlyph.globe.rawValue)
        if let path = paths[icon] { return path }
        let face = font ?? NSFont.systemFont(ofSize: 100)
        var character = UniChar(icon.utf16.first ?? 0)
        var glyph: CGGlyph = 0
        var flip = CGAffineTransform(scaleX: 1, y: -1)
        guard CTFontGetGlyphsForCharacters(face, &character, &glyph, 1),
              let path = CTFontCreatePathForGlyph(face, glyph, &flip) else { return nil }
        paths[icon] = path
        return path
    }

    static func draw(_ chip: MarkdownChip, in box: CGRect, previews: MarkdownLinkPreviews?, ink: NSColor) {
        if let request = chip.request, case .icon(let image) = previews?.cached(request) {
            NSImage(cgImage: image, size: box.size).draw(in: box, from: .zero, operation: .sourceOver,
                                                        fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        guard let path = outline(chip.link), let context = NSGraphicsContext.current?.cgContext else { return }
        let bounds = path.boundingBoxOfPath
        guard !bounds.isEmpty else { return }
        let scale = min(box.width / bounds.width, box.height / bounds.height)
        context.saveGState()
        context.translateBy(x: box.midX, y: box.midY)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.midX, y: -bounds.midY)
        context.setFillColor(ink.cgColor)
        context.addPath(path)
        context.fillPath()
        context.restoreGState()
    }
}
#endif
