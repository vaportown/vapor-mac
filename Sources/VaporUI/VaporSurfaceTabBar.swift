// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public enum VaporSurfaceTab: String, CaseIterable {
    case sessions, pool, forum, settings
}

public struct VaporSurfaceTabBar: View {
    private let selected: VaporSurfaceTab
    private let sessions: Int
    private let needsYou: Int
    private let questions: Int
    private let select: (VaporSurfaceTab) -> Void

    public init(selected: VaporSurfaceTab, sessions: Int, needsYou: Int, questions: Int = 0,
                select: @escaping (VaporSurfaceTab) -> Void) {
        self.selected = selected
        self.sessions = sessions
        self.needsYou = needsYou
        self.questions = questions
        self.select = select
    }

    public var body: some View {
        VStack(spacing: 0) {
            VaporHairline(subtle: true)
            HStack(spacing: 4) {
                ForEach(VaporSurfaceTab.allCases, id: \.self) { tab in
                    let glyph: VaporGlyph = switch tab {
                    case .sessions: .terminal
                    case .pool: .pulse
                    case .forum: .forum
                    case .settings: .gear
                    }
                    compactModeButton(id: tab.rawValue, title: tab.rawValue.capitalized, glyph: glyph,
                                      badge: tab == .sessions ? (needsYou > 0 ? needsYou : sessions) : (tab == .forum ? questions : 0),
                                      badgeWarn: tab == .sessions ? needsYou > 0 : tab == .forum && questions > 0,
                                      isSelected: selected == tab) { select(tab) }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(VaporTheme.footerBg)
        }
        .accessibilityIdentifier("vapor.compact.modeBar")
    }

    private func compactModeButton(
        id: String,
        title: String,
        glyph: VaporGlyph,
        badge: Int,
        badgeWarn: Bool,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if badge == 0 {
                    VaporGlyphIcon(glyph: glyph, size: 12.5)
                        .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                    .lineLimit(1)
                    .layoutPriority(1)
                if badge > 0 {
                    Text(TaskPresentation.badgeText(count: badge))
                        .font(VaporFont.regular(9.5))
                        .monospacedDigit()
                        .foregroundStyle(badgeWarn ? VaporTheme.panelBg : VaporTheme.inkMuted)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(badgeWarn ? VaporTheme.warn : VaporTheme.fieldBg)
                        )
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? VaporTheme.tabActiveBg : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("vapor.compact.tab.\(id)")
    }

}
