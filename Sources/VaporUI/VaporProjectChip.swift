// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUITokens

private struct ProjectLabelsKey: EnvironmentKey {
    static let defaultValue: [String: String] = [:]
}

public extension EnvironmentValues {
    var vaporProjectLabels: [String: String] {
        get { self[ProjectLabelsKey.self] }
        set { self[ProjectLabelsKey.self] = newValue }
    }
}

/// A project's name in a capsule with a swatch of its colour. The name is always written,
/// so the colour never identifies a project alone.
/// spec[impl ui.chip.not-colour-alone]
public struct VaporProjectChip: View {
    let name: String
    let slot: Int?
    let maxWidth: CGFloat
    @Environment(\.vaporProjectLabels) private var labels
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    public init(name: String, slot: Int?, maxWidth: CGFloat = 150) {
        self.name = name
        self.slot = slot
        self.maxWidth = maxWidth
    }

    package static func tint(slot: Int?, scheme: ColorScheme, contrast: ColorSchemeContrast) -> Color? {
        guard let slot, let role = VaporColorRole.project(slot: slot) else { return nil }
        let appearance: VaporUITokens.VaporAppearance = scheme == .dark
            ? (contrast == .increased ? .darkContrast : .dark)
            : (contrast == .increased ? .lightContrast : .light)
        return Color(cgColor: role.color(in: appearance).cgColor)
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let tint = Self.tint(slot: slot, scheme: scheme, contrast: contrast) {
                Circle().fill(tint).frame(width: 6, height: 6)
            }
            Text(labels[name] ?? name.lowercased())
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 6)
        .frame(height: 18)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .background(Capsule().fill(VaporTheme.fieldBg))
        .overlay(Capsule().strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
        .help(name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Project \(name)")
    }
}
