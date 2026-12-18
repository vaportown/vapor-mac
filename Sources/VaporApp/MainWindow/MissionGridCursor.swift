// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// A standalone Mission has no session identity. Its placement must never
/// become a session command, even if a task has the very same spelling.
enum GridStop: Equatable {
    case row(String)
    case mission(MissionGridKey)

    var label: String {
        switch self {
        case .row(let id): id
        case .mission(let key): key.subject
        }
    }
}

struct MissionGridCursor: Equatable {
    let key: MissionGridKey
    let connection: UInt64
    let placement: UUID
}

extension MissionGridSections {
    /// An active manager already owns the Mission card's position. Include
    /// the other cards in those same visual columns, including the archive.
    var missionStops: [GridStop] {
        missions.map { item in
            if let manager = managers[item.gridKey] { return .row(manager.hostIdentity) }
            return .mission(item.gridKey)
        }
    }
}

extension MainWindowModel {
    // spec[impl list.one] spec[impl ui.focus.navigation]
    func focusedMission(_ store: PoolStore) -> MissionGridKey? {
        guard let cursor = missionCursor, !sessionsCovered, pane == .sessions,
              cursor.placement == missionGrid.dragScope, cursor.connection == store.connectionGeneration else { return nil }
        // The session map changes ordering only. Check the same members that
        // the grid drew without projecting their positions on each key event.
        let visible = gridMembers(store, rows: gridDocument(store))
        guard visible.managers[cursor.key] == nil,
              visible.missions.contains(where: { $0.gridKey == cursor.key }) else { return nil }
        return cursor.key
    }

    func focusGridPanel(_ store: PoolStore) {
        if missionCursor != nil {
            guard let key = focusedMission(store) else { return }
            request(.pane(.mission(key)), store: store)
        } else {
            openPanelNow(focus: true)
        }
    }
}
