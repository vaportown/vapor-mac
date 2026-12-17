// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

struct VaporEntityAvatar: View {
    @Environment(\.displayScale) private var displayScale
    let avatar: EntityAvatar
    let size: CGFloat
    let tint: Color?

    init(_ kind: EntityAvatar.Kind, id: String, size: CGFloat, topic: Int? = nil, tint: Color? = nil) {
        avatar = EntityAvatar(kind: kind, id: id, topic: topic)
        self.size = size
        self.tint = tint
    }

    fileprivate nonisolated static func color(_ rgb: UInt32, brightness: Double = 1) -> Color {
        let scale = brightness / 255
        return Color(.sRGB, red: Double(rgb >> 16) * scale, green: Double((rgb >> 8) & 255) * scale,
                     blue: Double(rgb & 255) * scale)
    }

    var body: some View {
        AvatarPattern(avatar: avatar, displayScale: displayScale)
            .fill(tint ?? Self.color(avatar.accent), style: FillStyle(antialiased: false))
            .background(Self.color(EntityAvatar.background))
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size / 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension EntityAvatar {
    package static func topicTint(_ topic: Int) -> Color? {
        topicAccent(topic).map { VaporEntityAvatar.color($0) }
    }

    /// The avatar has a dark backing in both appearances. Give its matching
    /// outline and key swatch more contrast on a light surface.
    package static func topicInk(_ topic: Int, on scheme: ColorScheme) -> Color {
        guard let rgb = topicAccent(topic) else { return VaporTheme.inkMuted }
        return VaporEntityAvatar.color(rgb, brightness: scheme == .dark ? 1 : 0.55)
    }
}

// The same five-by-five pattern fits inside a one-cell margin. A shape
// lets the grid draw these fixed paths without starting a separate canvas.
private struct AvatarPattern: Shape {
    let avatar: EntityAvatar
    let displayScale: CGFloat

    func path(in rect: CGRect) -> Path {
        // Snap shared edges together. A fractional path can otherwise blur
        // adjacent blocks when the layer is composited in a scrolling view.
        let unit = rect.width * displayScale / 7
        let edges = (0...6).map { (CGFloat($0) * unit).rounded() / displayScale }
        var cells = Path()
        for y in 1...5 {
            for x in 1...5 where avatar.isLit(column: x, row: y) {
                cells.addRect(CGRect(x: rect.minX + edges[x], y: rect.minY + edges[y],
                                     width: edges[x + 1] - edges[x], height: edges[y + 1] - edges[y]))
            }
        }
        return cells
    }
}
