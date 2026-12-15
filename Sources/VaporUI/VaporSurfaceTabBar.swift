// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public enum VaporSurfaceTab: String, CaseIterable {
    case sessions, pool, forum, apps, settings

    public var title: String { self == .pool ? "Logins" : rawValue.capitalized }

    public var glyph: VaporGlyph {
        switch self {
        case .sessions: .terminal
        case .pool: .key
        case .forum: .forum
        case .apps: .apps
        case .settings: .gear
        }
    }

    /// Badges share the available space with the glyph on Mac and overlay it on
    /// iPhone. The spoken value always includes the full count and its meaning.
    public struct Badge {
        public let text: String?
        public let description: String
        public let attention: Bool

        fileprivate init(_ count: Int, _ description: String, attention: Bool = false) {
            text = count > 0 ? TaskPresentation.badgeText(count: count) : nil
            self.description = description
            self.attention = attention
        }
    }

    public func badge(sessions: Int = 0, needsYou: Int = 0, questions: Int = 0) -> Badge {
        switch self {
        case .sessions where needsYou > 0:
            Badge(needsYou, needsYou == 1 ? "1 session needs you" : "\(needsYou) sessions need you", attention: true)
        case .sessions:
            Badge(sessions, sessions == 1 ? "1 active session" : "\(sessions) active sessions")
        case .forum where questions > 0:
            Badge(questions, questions == 1 ? "1 unanswered question" : "\(questions) unanswered questions", attention: true)
        case .pool, .settings, .forum, .apps:
            Badge(0, "")
        }
    }
}

public struct VaporSurfaceTabBar: View {
    public static let destinations: [VaporSurfaceTab] = [.sessions, .forum, .settings]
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
                ForEach(Self.destinations, id: \.self) { tab in
                    compactModeButton(tab)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(VaporTheme.footerBg)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.compact.modeBar")
    }

    private func compactModeButton(_ tab: VaporSurfaceTab) -> some View {
        let badge = tab.badge(sessions: sessions, needsYou: needsYou, questions: questions)
        let isSelected = selected == tab
        return Button { select(tab) } label: {
            HStack(spacing: 5) {
                if let text = badge.text {
                    Text(text)
                        .font(VaporFont.regular(9.5))
                        .monospacedDigit()
                        .foregroundStyle(badge.attention ? VaporTheme.panelBg : VaporTheme.inkMuted)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(badge.attention ? VaporTheme.warn : VaporTheme.fieldBg)
                        )
                } else {
                    VaporGlyphIcon(glyph: tab.glyph, size: VaporFontRegistry.isRegularAvailable ? 20 : 15)
                        .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                        .accessibilityHidden(true)
                }
                Text(tab.title)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? VaporTheme.tabActiveBg : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(tab.title)
        .accessibilityLabel(tab.title)
        .accessibilityValue(badge.description)
        .accessibilityIdentifier("vapor.compact.tab.\(tab.rawValue)")
    }

}
