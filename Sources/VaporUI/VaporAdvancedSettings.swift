// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// A device's troubleshooting and developer controls stay collapsed until requested.
public struct VaporAdvancedSettings<Content: View>: View {
    let detail: String
    @ViewBuilder let content: () -> Content
    @Binding private var expanded: Bool

    public init(_ detail: String, expanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        _expanded = expanded
        self.detail = detail
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Advanced").font(VaporFont.regular(14)).foregroundStyle(VaporTheme.ink)
                        Text(detail).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 14)
                        .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("vapor.settings.advanced")
            if expanded { content() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
