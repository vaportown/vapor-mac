// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A single pass over the new glyphs, without modifying attributed text, marked text,
/// selection, or native undo. Rendering is limited to the visible editor, even for meetings.
@MainActor
public final class TranscriptShimmer {
    private var lastChange: UUID?
    private var highlight: CALayer?
    public init() {}

    public func clear() {
        highlight?.removeFromSuperlayer()
        highlight = nil
    }

    #if os(iOS)
    public func update(_ change: TranscriptChange?, in editor: UITextView) {
        guard let change else { clear(); return }
        guard change.id != lastChange else { return }
        lastChange = change.id
        clear()
        guard !UIAccessibility.isReduceMotionEnabled, editor.window != nil, editor.markedTextRange == nil else { return }
        draw(change, layer: editor.layer, manager: editor.layoutManager, container: editor.textContainer,
             origin: CGPoint(x: editor.textContainerInset.left, y: editor.textContainerInset.top),
             visible: editor.bounds, scale: editor.traitCollection.displayScale, accent: UIColor(VaporTheme.accent).cgColor)
    }
    #else
    public func update(_ change: TranscriptChange?, in editor: NSTextView) {
        guard let change else { clear(); return }
        guard change.id != lastChange else { return }
        lastChange = change.id
        clear()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let window = editor.window,
              !editor.hasMarkedText(), let manager = editor.layoutManager, let container = editor.textContainer else { return }
        editor.wantsLayer = true
        guard let layer = editor.layer else { return }
        draw(change, layer: layer, manager: manager, container: container, origin: editor.textContainerOrigin,
             visible: editor.visibleRect, scale: window.backingScaleFactor, accent: NSColor(VaporTheme.accent).cgColor)
    }
    #endif

    private func draw(_ change: TranscriptChange, layer: CALayer, manager: NSLayoutManager, container: NSTextContainer,
                      origin: CGPoint, visible: CGRect, scale: CGFloat, accent: CGColor) {
        guard Date().timeIntervalSince(change.completed) < 1, !visible.isEmpty, scale > 0,
              NSMaxRange(change.range) <= (manager.textStorage?.length ?? 0) else { return }
        let viewport = visible.offsetBy(dx: -origin.x, dy: -origin.y)
        let onScreen = manager.glyphRange(forBoundingRect: viewport, in: container)
        let characters = manager.characterRange(forGlyphRange: onScreen, actualGlyphRange: nil)
        let changed = NSIntersectionRange(change.range, characters)
        guard changed.length > 0 else { return }
        let glyphs = manager.glyphRange(forCharacterRange: changed, actualCharacterRange: nil)
        let region = manager.boundingRect(forGlyphRange: glyphs, in: container).intersection(viewport).integral
        guard !region.isEmpty, region.width * region.height * scale * scale < 8_000_000,
              let context = CGContext(data: nil, width: Int(ceil(region.width * scale)), height: Int(ceil(region.height * scale)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.translateBy(x: 0, y: region.height * scale)
        context.scaleBy(x: scale, y: -scale)
        #if os(iOS)
        UIGraphicsPushContext(context)
        #else
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        #endif
        manager.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: -region.minX, y: -region.minY))
        #if os(iOS)
        UIGraphicsPopContext()
        #else
        NSGraphicsContext.restoreGraphicsState()
        #endif
        guard let image = context.makeImage(), let clear = accent.copy(alpha: 0) else { return }
        let glyphLayer = CALayer()
        glyphLayer.frame = region.offsetBy(dx: origin.x, dy: origin.y)
        let mask = CALayer()
        mask.frame = glyphLayer.bounds
        mask.contents = image
        glyphLayer.mask = mask
        let strip = CAGradientLayer()
        let width = max(48, region.width * 0.6)
        strip.frame = CGRect(x: region.width, y: 0, width: width, height: region.height)
        strip.colors = [clear, accent, accent, clear]
        strip.locations = [0, 0.4, 0.6, 1]
        strip.startPoint = CGPoint(x: 0, y: 0.4)
        strip.endPoint = CGPoint(x: 1, y: 0.6)
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width / 2
        sweep.toValue = region.width + width / 2
        sweep.duration = 0.95
        glyphLayer.addSublayer(strip)
        layer.addSublayer(glyphLayer)
        strip.add(sweep, forKey: "transcript")
        highlight = glyphLayer
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            if self?.lastChange == change.id { self?.clear() }
        }
    }
}
