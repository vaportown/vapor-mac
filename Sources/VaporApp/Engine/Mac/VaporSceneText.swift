// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import CoreText
import QuartzCore

/// The owner supplies the person's palette and registered faces at the edge.
/// A standalone window can draw without model objects or a settings store.
@MainActor
struct VaporSceneAppearance: Equatable {
    var interface: String?
    var reading: String?
    var source: String?
    var paper: NSColor = .windowBackgroundColor
    var card: NSColor = .controlBackgroundColor
    var field: NSColor = .textBackgroundColor
    var selection: NSColor = .selectedContentBackgroundColor
    var ink: NSColor = .labelColor
    var muted: NSColor = .secondaryLabelColor
    var accent: NSColor = .controlAccentColor
    var accentInk: NSColor = .alternateSelectedControlTextColor
    var activity: NSColor = .systemBlue
    var symbols: String?

    func type(_ style: VaporScene.Style) -> (font: NSFont, step: CGFloat) {
        let size: CGFloat
        let step: CGFloat
        switch style {
        case .body, .request:
            let face = reading.flatMap { NSFont(name: $0, size: 13.5) }
            return (face ?? .systemFont(ofSize: 13.5), 19)
        case .context:
            let face = reading.flatMap { NSFont(name: $0, size: 12.5) }
            return (face ?? .systemFont(ofSize: 12.5), 17)
        case .editor:
            let face = source.flatMap { NSFont(name: $0, size: 12.5) }
            return (face ?? .monospacedSystemFont(ofSize: 12.5, weight: .regular), 18)
        case .menuTool:
            let face = symbols.flatMap { NSFont(name: $0, size: 10) }
            return (face ?? .systemFont(ofSize: 10), 14)
        case .menuTitle: (size, step) = (12, 15)
        case .menuStatus, .menuMeta: (size, step) = (10.5, 14)
        case .heading: (size, step) = (14, 19)
        case .title: (size, step) = (12.5, 17)
        case .status, .muted: (size, step) = (11, 15)
        default: (size, step) = (12, 17)
        }
        let font = interface.flatMap { NSFont(name: $0, size: size) }
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        return (style == .heading ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font, step)
    }

    func color(_ style: VaporScene.Style) -> NSColor {
        switch style {
        case .muted, .context, .menuMeta, .menuTool: muted
        case .menuStatus: activity
        case .status: accent
        case .primaryButton: accentInk
        default: ink
        }
    }
}

/// Compute one set of line breaks for drawing and for reader height.
/// A wheel movement changes which lines intersect the clip, not their layout.
@MainActor
struct VaporSceneText {
    private(set) var width: CGFloat
    let step: CGFloat
    let inset: CGFloat
    let centered: Bool
    private let chip: Bool
    private let single: Bool
    private let linked: Bool
    private static let addressKey = NSAttributedString.Key("town.vapor.scene.address")
    private let text: NSAttributedString
    private let lines: [NSRange]
    var height: CGFloat { CGFloat(lines.count) * step }

    init(_ string: String, style: VaporScene.Style, width: CGFloat, limit: Int,
         appearance: VaporSceneAppearance, chipInset: CGFloat? = nil, passage: VaporScene.Passage? = nil) {
        let type = appearance.type(style)
        chip = chipInset != nil
        single = limit == 1
        linked = passage?.runs.contains(where: { $0.address != nil }) == true
        step = chip ? 14 : type.step
        centered = style == .button || style == .primaryButton
        inset = chipInset ?? (centered ? 6 : 0)
        self.width = max(1, width - inset - (chip ? 6 : inset))
        let font = chip ? NSFontManager.shared.convert(type.font, toSize: 10.5) : type.font
        // CATextLayer may render later on a thread with the process's
        // default appearance. Freeze the color in this window's draw pass.
        let ink = chip ? appearance.ink : appearance.color(style)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: NSColor(cgColor: ink.cgColor) ?? ink
        ]
        let text: NSAttributedString
        if let passage, passage.text.utf8.elementsEqual(string.utf8) {
            let rich = NSMutableAttributedString(string: string, attributes: attributes)
            for (index, run) in passage.runs.enumerated() {
                let base = run.code ? appearance.type(.editor).font : font
                var traits: NSFontTraitMask = []
                if run.strong { traits.insert(.boldFontMask) }
                if run.emphasis { traits.insert(.italicFontMask) }
                let face = traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
                rich.addAttribute(.font, value: face, range: run.range)
                if run.strike { rich.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: run.range) }
                if run.address != nil {
                    rich.addAttributes([Self.addressKey: index,
                                        .foregroundColor: NSColor(cgColor: appearance.accent.cgColor) ?? appearance.accent,
                                        .underlineStyle: NSUnderlineStyle.single.rawValue], range: run.range)
                }
            }
            text = rich
        } else {
            text = NSAttributedString(string: string, attributes: attributes)
        }
        self.text = text
        if text.length == 0 {
            lines = []
        } else if limit == 1 {
            lines = [NSRange(location: 0, length: text.length)]
        } else {
            let setter = CTTypesetterCreateWithAttributedString(text)
            var ranges: [NSRange] = []
            var start = 0
            while start < text.length {
                if limit > 0, ranges.count == limit - 1 {
                    ranges.append(NSRange(location: start, length: text.length - start))
                    break
                }
                // A single grapheme can be wider than the available column.
                let suggested = CTTypesetterSuggestLineBreak(setter, start, Double(self.width))
                let length = suggested > 0 ? suggested : (string as NSString).rangeOfComposedCharacterSequence(at: start).length
                ranges.append(NSRange(location: start, length: length))
                start += length
            }
            // A trailing Return creates another insertion line in NSTextView.
            if style == .editor, string.last?.isNewline == true {
                ranges.append(NSRange(location: text.length, length: 0))
            }
            lines = ranges
        }
    }

    /// Resolve each visible glyph run once, before scrolling. Using an
    /// insertion point here would give the entire blank line end to a URL.
    func geometry(for passage: VaporScene.Passage) -> VaporScene.Typeset {
        var result = VaporScene.Typeset(height: height)
        guard passage.runs.contains(where: { $0.address != nil }) else { return result }
        for (row, span) in lines.enumerated() where span.length > 0 {
            var hasLink = false
            text.enumerateAttribute(Self.addressKey, in: span) { value, _, stop in
                if value != nil { hasLink = true; stop.pointee = true }
            }
            guard hasLink else { continue }
            let line = CTLineCreateWithAttributedString(text.attributedSubstring(from: span))
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for glyphs in runs {
                let attrs = CTRunGetAttributes(glyphs) as NSDictionary
                guard let index = attrs[Self.addressKey.rawValue] as? Int,
                      CTRunGetGlyphCount(glyphs) > 0 else { continue }
                let count = CTRunGetGlyphCount(glyphs)
                var positions = [CGPoint](repeating: .zero, count: count)
                var advances = [CGSize](repeating: .zero, count: count)
                CTRunGetPositions(glyphs, CFRange(location: 0, length: count), &positions)
                CTRunGetAdvances(glyphs, CFRange(location: 0, length: count), &advances)
                var left = width, right: CGFloat = 0
                for i in 0..<count {
                    let start = positions[i].x
                    let end = start + advances[i].width
                    left = min(left, start, end)
                    right = max(right, start, end)
                }
                left = max(0, left)
                right = min(right, width)
                guard right > left else { continue }
                result.links[index, default: []].append(.init(x: inset + left, y: CGFloat(row) * step,
                                                               width: right - left, height: step))
            }
        }
        return result
    }

    /// A plain caption has one range at every width. Let Core Animation
    /// truncate the same text again, even if the new clip hides the line.
    mutating func resizeCaption(to span: CGFloat, line: CATextLayer?) {
        width = max(1, span)
        if let line {
            line.frame.size.width = width
            line.setNeedsDisplay()
        }
    }

    private func topInset(height: CGFloat, scale: CGFloat) -> CGFloat {
        // A short title keeps the first baseline of its two-line slot.
        single ? max(0, floor((height - step) * scale / 2) / scale) : 0
    }

    /// The same attributed runs used for drawing determine UTF-16 positions.
    /// Only an explicit selection shapes lines for hit testing.
    func position(at point: CGPoint, height: CGFloat, scale: CGFloat) -> Int {
        guard !lines.isEmpty else { return 0 }
        let y = point.y - topInset(height: height, scale: scale)
        let index = min(lines.count - 1, max(0, Int(floor(y / step))))
        let span = lines[index]
        guard span.length > 0 else { return span.location }
        let line = CTLineCreateWithAttributedString(text.attributedSubstring(from: span))
        let point = CGPoint(x: point.x - inset, y: 0)
        let hit = CTLineGetStringIndexForPosition(line, point)
        let inside = hit == kCFNotFound ? (point.x < 0 ? 0 : span.length) : max(0, min(hit, span.length))
        let proposed = span.location + inside
        let value = text.string as NSString
        guard proposed < value.length else { return value.length }
        return value.rangeOfComposedCharacterSequence(at: proposed).location
    }

    func word(at index: Int) -> NSRange {
        guard text.length > 0 else { return .init(location: 0, length: 0) }
        return text.doubleClick(at: min(text.length - 1, max(0, index)))
    }

    func highlight(_ range: NSRange, visible: [Int: CATextLayer], clip: CGRect) -> CGPath {
        let path = CGMutablePath()
        for (index, layer) in visible {
            let span = lines[index]
            let cut = NSIntersectionRange(span, range)
            guard cut.length > 0 else { continue }
            let line = CTLineCreateWithAttributedString(text.attributedSubstring(from: span))
            let start = CTLineGetOffsetForStringIndex(line, cut.location - span.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(cut) - span.location, nil)
            let rect = CGRect(x: layer.frame.minX + min(start, end), y: layer.frame.minY,
                              width: max(1, abs(end - start)), height: step)
            let clipped = rect.intersection(layer.frame).intersection(clip)
            if !clipped.isEmpty { path.addRect(clipped.offsetBy(dx: -clip.minX, dy: -clip.minY)) }
        }
        return path
    }

    func draw(in parent: CALayer, clip: CGRect, scale: CGFloat, layers: inout [Int: CATextLayer]) {
        let top = topInset(height: parent.bounds.height, scale: scale)
        let from = max(0, Int(floor((clip.minY - top) / step)))
        let through = min(lines.count, Int(ceil((clip.maxY - top) / step)))
        let visible = from..<max(from, through)
        for index in Array(layers.keys) where !visible.contains(index) {
            layers.removeValue(forKey: index)?.removeFromSuperlayer()
        }
        for index in visible where layers[index] == nil {
            let line = CATextLayer()
            line.contentsScale = scale
            line.frame = CGRect(x: inset, y: top + CGFloat(index) * step, width: width, height: step)
            // Link geometry and selection use the shaped line at x = 0.
            // A second alignment or truncation could move a caption to
            // the opposite edge of a line with right-to-left text.
            line.truncationMode = linked ? .none : (chip ? .middle : .end)
            line.alignmentMode = linked ? .left : (centered ? .center : .natural)
            line.string = text.attributedSubstring(from: lines[index])
            parent.addSublayer(line)
            layers[index] = line
        }
    }
}
