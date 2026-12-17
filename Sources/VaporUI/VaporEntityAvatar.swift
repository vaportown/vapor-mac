// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

struct VaporEntityAvatar: View {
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
        Canvas { context, bounds in
            context.fill(Path(CGRect(origin: .zero, size: bounds)), with: .color(Self.color(EntityAvatar.background)))
            let unit = bounds.width / 7
            var cells = Path()
            for y in 1...5 {
                for x in 1...5 where avatar.isLit(column: x, row: y) {
                    cells.addRect(CGRect(x: CGFloat(x) * unit, y: CGFloat(y) * unit, width: unit, height: unit))
                }
            }
            context.fill(cells, with: .color(tint ?? Self.color(avatar.accent)), style: FillStyle(antialiased: false))
        }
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
