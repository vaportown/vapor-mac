// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import VaporUI

/// Resolve the same first-party artwork, status and project colors used by
/// VaporSlotRenderer. Only the points and resolved colors enter the layer tree.
@MainActor
struct VaporSceneArtist {
    let scheme: ColorScheme
    let contrast: ColorSchemeContrast

    func draw(_ item: VaporScene.Ornament, size: CGSize, scale: CGFloat, selected: Bool) -> VaporSceneArtwork? {
        let bounds = CGRect(origin: .zero, size: size)
        guard !bounds.isEmpty else { return nil }
        let layer: CALayer
        switch item {
        case let .avatar(id, state, topic, slot):
            guard let mark = TaskMark(rawValue: state) else { return nil }
            layer = avatar(id, mark: mark, topic: topic, slot: slot, bounds: bounds, scale: scale)
        case let .mark(state):
            guard let mark = TaskMark(rawValue: state) else { return nil }
            layer = symbol(mark, bounds: bounds, ink: NSColor(VaporTaskMarkView.dotColor(for: mark)))
            if mark == .launching {
                layer.frame = bounds
                layer.contentsScale = scale
                let pulse = symbol(mark, bounds: bounds, ink: NSColor(VaporTheme.rexBlue))
                pulse.frame = bounds
                pulse.contentsScale = scale
                pulse.opacity = 0
                layer.addSublayer(pulse)
                return VaporSceneArtwork(layer: layer, pulse: pulse)
            }
        case let .provider(value):
            let provider = ProviderKind(rawValue: value)
            let ink = NSColor(VaporTheme.providerColor(provider))
            if let artwork = VaporProviderArtwork.parsedArtwork(for: provider) {
                let shape = CAShapeLayer()
                shape.path = artwork.swiftUIPath(in: bounds).cgPath
                shape.fillRule = .evenOdd
                shape.fillColor = ink.cgColor
                layer = shape
            } else {
                let font = NSFont(name: VaporFontRegistry.boldPostScriptName, size: size.height * 0.85)
                    ?? NSFont.boldSystemFont(ofSize: size.height * 0.85)
                layer = glyph(VaporTheme.providerGlyph(provider), font: font, ink: ink)
            }
        case let .chip(slot):
            let chip = CALayer()
            chip.frame = bounds
            chip.cornerRadius = size.height / 2
            chip.backgroundColor = NSColor(VaporTheme.fieldBg).cgColor
            chip.borderWidth = 0.5
            chip.borderColor = NSColor(VaporTheme.ruleSubtle).cgColor
            if let tint = swatch(slot), size.width >= 23 {
                let dot = CALayer()
                dot.frame = CGRect(x: 6, y: bounds.midY - 3, width: 6, height: 6)
                dot.cornerRadius = 3
                dot.backgroundColor = NSColor(tint).cgColor
                chip.addSublayer(dot)
                return VaporSceneArtwork(layer: chip, chipInset: 17)
            }
            return VaporSceneArtwork(layer: chip, chipInset: 6)
        case let .card(state, topic, slot):
            layer = card(state, topic: topic, slot: slot, selected: selected, bounds: bounds)
        }
        layer.frame = bounds
        layer.contentsScale = scale
        return VaporSceneArtwork(layer: layer)
    }

    private func swatch(_ slot: Int?) -> Color? {
        VaporProjectChip.tint(slot: slot, scheme: scheme, contrast: contrast)
    }

    private func rgb(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }

    private func avatar(_ id: String, mark: TaskMark, topic: Int?, slot: Int?, bounds: CGRect, scale: CGFloat) -> CALayer {
        let holder = CALayer()
        let side = max(1, min(bounds.width, bounds.height) - 1.5)
        let avatar = EntityAvatar(kind: .session, id: id, topic: topic)
        let unit = side * scale / 7
        let edges = (0...6).map { (CGFloat($0) * unit).rounded() / scale }
        let path = CGMutablePath()
        for y in 1...5 {
            for x in 1...5 where avatar.isLit(column: x, row: y) {
                path.addRect(CGRect(x: edges[x], y: edges[y], width: edges[x + 1] - edges[x],
                                    height: edges[y + 1] - edges[y]))
            }
        }
        let tiles = CAShapeLayer()
        tiles.frame = CGRect(x: 0, y: 0, width: side, height: side)
        tiles.cornerRadius = side / 6
        tiles.cornerCurve = .continuous
        tiles.contentsScale = scale
        tiles.backgroundColor = rgb(EntityAvatar.background).cgColor
        // The avatar always has a dark background, also in light mode.
        let tint = topic == nil ? VaporProjectChip.tint(slot: slot, scheme: .dark, contrast: .standard) : nil
        tiles.fillColor = (tint.map { NSColor($0) } ?? rgb(avatar.accent)).cgColor
        tiles.path = path
        holder.addSublayer(tiles)
        let dot = CALayer()
        let diameter = side * 0.34
        let origin = side + 1.5 - diameter
        dot.frame = CGRect(x: origin, y: origin, width: diameter, height: diameter)
        dot.cornerRadius = diameter / 2
        dot.backgroundColor = NSColor(VaporTaskMarkView.dotColor(for: mark)).cgColor
        dot.borderColor = VaporTheme.panelNSColor.cgColor
        dot.borderWidth = 1.25
        holder.addSublayer(dot)
        return holder
    }

    private func glyph(_ text: String, font: NSFont, ink: NSColor) -> CATextLayer {
        let line = CATextLayer()
        line.alignmentMode = .center
        let color = NSColor(cgColor: ink.cgColor) ?? ink
        line.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        return line
    }

    private func symbol(_ mark: TaskMark, bounds: CGRect, ink: NSColor) -> CALayer {
        let icon: (VaporGlyph, String, CGFloat) = switch mark {
        case .needsYou: (.warning, "!", 13)
        case .launching: (.stateLaunching, "◯", 11)
        case .working: (.stateWorking, "●", 11)
        case .ready: (.stateReady, "○", 11)
        case .done: (.check, "✓", 12)
        case .failed: (.error, "×", 12)
        }
        let size = min(bounds.height, icon.2)
        let face = VaporFontRegistry.isRegularAvailable ? NSFont(name: VaporFontRegistry.regularPostScriptName, size: size) : nil
        return glyph(face == nil ? icon.1 : icon.0.rawValue, font: face ?? .systemFont(ofSize: size),
                     ink: ink)
    }

    private func card(_ state: String, topic: Int?, slot: Int?, selected: Bool, bounds: CGRect) -> CALayer {
        let base = CALayer()
        let warn = state == TaskMark.needsYou.rawValue
        let background = selected ? VaporTheme.tabActiveBg : VaporTheme.calloutBg
        base.backgroundColor = NSColor(warn ? VaporTheme.warn.opacity(selected ? 0.20 : 0.10) : background).cgColor
        base.cornerRadius = 8
        base.cornerCurve = .continuous
        if warn || topic == nil {
            base.borderColor = NSColor(warn ? VaporTheme.warn : VaporTheme.ruleSubtle).cgColor
            base.borderWidth = warn ? 2 : 0.5
        }
        if !warn, let tint = topic.flatMap({ EntityAvatar.topicTint($0) }) ?? swatch(slot) {
            let wash = CALayer()
            wash.frame = bounds
            wash.cornerRadius = 8
            wash.cornerCurve = .continuous
            wash.backgroundColor = NSColor(tint.opacity(selected ? 0.20 : 0.045)).cgColor
            base.addSublayer(wash)
        }
        func ring(_ inset: CGFloat, _ width: CGFloat, _ ink: Color) {
            let ring = CALayer()
            ring.frame = bounds.insetBy(dx: inset, dy: inset)
            ring.cornerRadius = 8 - inset
            ring.cornerCurve = .continuous
            ring.borderWidth = width
            ring.borderColor = NSColor(ink).cgColor
            base.addSublayer(ring)
        }
        if let topic {
            let ink = EntityAvatar.topicInk(topic, on: scheme)
            ring(warn ? 2 : 0, contrast == .increased ? 1.5 : 1, ink.opacity(scheme == .light || contrast == .increased ? 1 : 0.72))
        }
        if selected {
            let inset: CGFloat = (warn ? 3 : 0) + (topic == nil ? 0 : 2)
            ring(inset, 1.5, VaporTheme.selectionRing)
        }
        return base
    }
}
