// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Palette swatches and a Light / Dark / System switch, as in vapor.town's appearance menu.
/// The choice is saved on this device.
public struct VaporAppearancePicker: View {
    public init(model: VaporAppearanceModel = .shared) { self.model = model }
    let model: VaporAppearanceModel
    @Environment(\.colorScheme) private var scheme

    private var columns: [GridItem] {
        #if os(iOS)
        [GridItem(.adaptive(minimum: 96), spacing: 8)]
        #else
        [GridItem(.adaptive(minimum: 84), spacing: 6)]
        #endif
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("System follows this device’s light or dark appearance.")
                .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(VaporPalette.allCases, id: \.self) { palette in
                    swatch(palette)
                }
            }
            VaporMiniSegmented(
                selection: Binding(get: { model.preference.mode },
                                   set: { model.preference.mode = $0 }),
                options: VaporAppearanceMode.allCases.map {
                    VaporMiniSegmentedOption(id: $0, label: $0.label, accessibilityId: "vapor.appearance.mode.\($0.rawValue)")
                }
            )
        }
    }

    private func swatch(_ palette: VaporPalette) -> some View {
        let spec = palette.spec(dark: scheme == .dark)
        let selected = model.preference.palette == palette
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button {
            model.preference.palette = palette
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(Self.color(spec.accent)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.ok)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.warn)).frame(width: 9, height: 9)
                    Circle().fill(Self.color(spec.err)).frame(width: 9, height: 9)
                }
                Text(palette.label)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(Self.color(spec.ink))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Self.color(spec.black)))
            .overlay(shape.strokeBorder(selected ? VaporTheme.accent : VaporTheme.rule, lineWidth: selected ? 1.5 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(palette.label) palette")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("vapor.appearance.palette.\(palette.rawValue)")
    }

    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}
