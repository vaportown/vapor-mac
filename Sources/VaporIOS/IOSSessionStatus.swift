// Copyright 2027 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Paused updates have no current status. A saved request must not
/// reappear as a live "Needs you" result when narrowing the list.
enum IOSSessionStatus: Hashable {
    case all
    case group(TaskSection)
    case paused

    static var choices: [Self] {
        [.all, .group(.needsYou), .group(.working), .group(.ready), .paused, .group(.done)]
    }

    var label: String {
        switch self {
        case .all: "All sessions"
        case .group(let section): section.title
        case .paused: "Updates paused"
        }
    }

    var identifier: String {
        switch self {
        case .all: "all"
        case .group(let section): section.rawValue
        case .paused: "paused"
        }
    }

    static func code(_ id: TaskSection?) -> IOSHomeStyle.Section? {
        switch id {
        case .needsYou: .needsYou
        case .working: .working
        case .ready: .idle
        case .done: .closed
        case nil: nil
        }
    }

    func includes(_ group: TaskSection?) -> Bool {
        guard let section = Self.code(group) else { return self == .all || self == .paused }
        switch self {
        case .all: return IOSHomeStyle.includes(section, filter: nil)
        case .group(let selected): return IOSHomeStyle.includes(section, filter: Self.code(selected))
        case .paused: return false
        }
    }
}

/// Search once. The keyboard, accessibility rotor, paging and the visible
/// cells all consume this same result, in the order supplied by Home.
// spec[impl session.grid.layout] spec[impl ui.focus.navigation]
struct IOSSessionResults {
    let groups: TaskGroups
    let list: CompanionMissionGrid.Projection
    let sections: [CompanionSessionActivity.Section]
    let counts: [IOSSessionStatus: Int]

    init(source: CompanionMissionGrid.Projection, groups: TaskGroups,
         activity: CompanionSessionActivity, status: IOSSessionStatus) {
        self.groups = groups
        let ranked = activity.sections(groups)
        var counts: [IOSSessionStatus: Int] = [:]
        func count(_ id: TaskSection?, _ n: Int) {
            counts[id.map(IOSSessionStatus.group) ?? .paused, default: 0] += n
            counts[.all, default: 0] += n
        }
        for section in ranked { count(section.id, section.rows.count) }
        for manager in source.rows.compactMap(\.manager) { count(activity.currentSection(manager), 1) }
        self.counts = counts
        sections = ranked.filter { status.includes($0.id) }
        // A Mission heading stays with its manager. A Mission without
        // a manager remains available in All sessions and in Missions.
        list = status == .all ? source : source.withManagers { status.includes(activity.currentSection($0)) }
    }
}

struct IOSSessionStatusControl: View {
    @Binding var choice: IOSSessionStatus
    let counts: [IOSSessionStatus: Int]
    @State private var presented = false
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        Button {
            presented = true
        } label: {
            HStack(spacing: 4) {
                Text("Filter").font(IOSType.body).fixedSize(horizontal: false, vertical: true)
                if !size.isAccessibilitySize {
                    VaporGlyphIcon(glyph: .chevronDown, size: 19).accessibilityHidden(true)
                }
            }
            .foregroundStyle(choice == .all ? VaporTheme.ink : VaporTheme.accent)
            .iosTouchTarget(minHeight: VaporTheme.actionTouch)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter sessions")
        .accessibilityValue(choice.label)
        .accessibilityIdentifier("ios.sessions.filter")
        .sheet(isPresented: $presented) {
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Filter sessions", cancelTitle: "Close", onCancel: close,
                               minimumTouch: IOSMetric.sheetTouch) { EmptyView() }
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(IOSSessionStatus.choices, id: \.self) { item in
                            if item == .all || item == choice || counts[item, default: 0] > 0 {
                                option(item)
                            }
                        }
                    }
                }
            }
            .padding(.top, 10)
            .background(VaporTheme.panelBg)
            .accessibilityAction(.escape, close)
            .presentationDetents(size.isAccessibilitySize ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private func close() { presented = false }

    private func option(_ item: IOSSessionStatus) -> some View {
        let count = counts[item, default: 0]
        return Button {
            choice = item
            close()
        } label: {
            HStack(spacing: 10) {
                Text(item.label).font(IOSType.body).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text(count.formatted()).font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted)
                VaporGlyphIcon(glyph: .check, size: 22)
                    .foregroundStyle(VaporTheme.accent)
                    .opacity(choice == item ? 1 : 0).accessibilityHidden(true)
            }
            .foregroundStyle(VaporTheme.ink)
            .padding(.horizontal, IOSMetric.gutter)
            .iosTouchTarget(minHeight: IOSMetric.sheetTouch)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.label)
        .accessibilityValue(count == 1 ? "1 session" : "\(count) sessions")
        .accessibilityAddTraits(choice == item ? .isSelected : [])
        .accessibilityIdentifier("ios.sessions.filter." + item.identifier)
    }
}
