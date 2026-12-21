// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import CoreText
import QuartzCore

/// A run shares the native text layout, accessibility and selection. The
/// renderer sees only the part of a line inside this surface and its clip.
@MainActor
struct SceneMetalLine {
    typealias Atlas = SceneAtlas<ObjectIdentifier>
    let line: CATextLayer
    let frame: CGRect
    let clip: CGRect
    let extent: Atlas.Extent
    let opacity: CGFloat
    private let text: NSAttributedString
    private let alignment: CATextLayerAlignmentMode
    private let truncation: CATextLayerTruncationMode
    private let scale: CGFloat

    var key: ObjectIdentifier { ObjectIdentifier(line) }
    var item: Atlas.Item { .init(key: key, extent: extent) }
    var stride: Int { (extent.width * 4 + 255) & ~255 }
    var byteCount: Int { stride * extent.height }

    init?(line: CATextLayer, origin: CGPoint, clip: CGRect, scale: CGFloat, opacity: Float) {
        let frame = line.frame.offsetBy(dx: origin.x, dy: origin.y)
        let width = ceil(frame.width * scale)
        let height = ceil(frame.height * scale)
        guard frame.minX.isFinite, frame.minY.isFinite, (1...4096).contains(width),
              (1...2048).contains(height), line.contentsScale == scale,
              opacity.isFinite, (0...1).contains(opacity), scale.isFinite, scale > 0,
              let text = line.string as? NSAttributedString else { return nil }
        self.text = text is NSMutableAttributedString ? NSAttributedString(attributedString: text) : text
        self.alignment = line.alignmentMode
        self.truncation = line.truncationMode
        self.scale = scale
        self.line = line
        self.frame = frame
        self.clip = clip
        self.extent = .init(width: Int(width), height: Int(height))
        self.opacity = CGFloat(opacity)
    }

    func tile(_ cell: Atlas.Cell, viewport: CGSize, sheet: CGSize) -> SceneTile? {
        SceneTile(frame: frame, clip: clip, scale: scale, x: cell.x, y: cell.y,
                  width: extent.width, height: extent.height, viewport: viewport, sheet: sheet)
    }

    func sameInk(as old: Self) -> Bool {
        opacity == old.opacity && scale == old.scale && frame.size == old.frame.size
            && alignment == old.alignment && truncation == old.truncation
            && (text === old.text || (text.string.utf8.elementsEqual(old.text.string.utf8) && text.isEqual(to: old.text)))
    }

    /// Core Text owns shaping, font substitution and color emoji. Rasterize a
    /// new line directly into the upload buffer. A wheel step reuses this ink.
    func write(into bytes: UnsafeMutableRawPointer, colorSpace: CGColorSpace) -> Bool {
        let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: bytes, width: extent.width, height: extent.height,
                                      bitsPerComponent: 8, bytesPerRow: stride,
                                      space: colorSpace, bitmapInfo: flags) else { return false }
        context.clear(CGRect(x: 0, y: 0, width: extent.width, height: extent.height))
        guard text.length > 0 else { return true }
        context.scaleBy(x: scale, y: scale)
        context.setAlpha(opacity)
        context.setShouldSmoothFonts(false)
        context.setShouldAntialias(true)
        context.textMatrix = .identity
        let original = CTLineCreateWithAttributedString(text)
        let span = Double(frame.width)
        var drawing = original
        if CTLineGetTypographicBounds(original, nil, nil, nil) > span {
            let suffix = NSAttributedString(string: "…", attributes: text.attributes(at: 0, effectiveRange: nil))
            let token = CTLineCreateWithAttributedString(suffix)
            let mode: CTLineTruncationType = truncation == .middle ? .middle : .end
            drawing = CTLineCreateTruncatedLine(original, span, mode, token) ?? original
        }
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(drawing, &ascent, &descent, nil)
        let offset = alignment == .center ? CTLineGetPenOffsetForFlush(drawing, 0.5, span) : 0
        let baseline = ((frame.height - ascent - descent) * 0.5 + ascent) * scale
        context.textPosition = CGPoint(x: CGFloat(offset), y: (CGFloat(extent.height) - baseline.rounded()) / scale)
        CTLineDraw(drawing, context)
        return true
    }
}
