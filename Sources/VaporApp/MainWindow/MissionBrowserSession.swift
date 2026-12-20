// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Resolve the same local pass identity as the host's panel context.
/// A matching project, tab number or wrapper alone cannot identify it.
@MainActor
struct MissionBrowserSession {
    let task: TaskRecord
    let tab: SessionBrowserTab

    init?(mission: VaporMission, target: String, host: String, rows: [TaskRecord], browser: any SessionTabSource) {
        guard mission.status == .active, let run = mission.activeRunId,
              MissionWire.accepts(id: run), MissionWire.accepts(id: mission.id),
              SessionIdentity.same(mission.host, host), target.hasPrefix("tab_"),
              (5...64).contains(target.utf8.count), target.utf8.dropFirst(4).allSatisfy({ (48...57).contains($0) })
        else { return nil }
        let matches = rows.lazy.filter { row in
            SessionIdentity.same(row.hostId, host) &&
                (SessionIdentity.same(row.id, run) || SessionIdentity.same(row.sessionId, run))
        }
        guard let row = matches.first, matches.dropFirst().isEmpty,
              row.state.isActive, row.origin == nil || row.origin == .dispatch, (row.pid ?? 0) > 0,
              SessionIdentity.same(row.id, run), SessionIdentity.same(row.sessionId, run),
              SessionIdentity.same(row.project, mission.brief.project),
              let facet = row.facets["vapor.mission"],
              SessionIdentity.same(facet["mission_id"]?.stringValue, mission.id),
              SessionIdentity.same(facet["run_id"]?.stringValue, run),
              let link = browser.link(for: row), link == BrowserSessionLink(sessionId: run, taskId: run),
              let page = SessionBrowserPanel.selection(in: browser.tabs(for: row), link: link,
                                                       pinned: target, selected: nil, requested: nil),
              page.link == link, page.wellFormed else { return nil }
        task = row
        tab = page
    }

    func matches(_ other: Self) -> Bool {
        FieldQuoteRecord.session(task) == .session(other.task) && SessionIdentity.same(task.cwd, other.task.cwd)
            && task.origin == other.task.origin && tab == other.tab
    }

    static func open(_ task: TaskRecord, in window: MainWindowModel, store: PoolStore) {
        window.request(.row(.session(task), fromMenu: false, reveal: true), store: store)
    }

    /// Retain the identity shown before the host and panel reads. A late
    /// receipt cannot authorize a different process or a replacement page.
    static func review(_ resolve: @escaping () -> Self?, open: @escaping (TaskRecord) -> Void)
        -> MissionBrowserSource.Review? {
        guard let first = resolve() else { return nil }
        return {
            guard let current = resolve(), first.matches(current) else { return false }
            open(current.task)
            return true
        }
    }
}

extension MainWindowView {
    var missionBrowser: MissionBrowserSource? {
        guard model.isMissionPane || model.showsMissions, let host = store.sessionBrowserHost else { return nil }
        let visit = store.missionVisit
        let generation = store.connectionGeneration
        func available(_ mission: VaporMission) -> Bool {
            guard store.isMainWindowOpen, store.allowConnections, store.sessionsCurrent,
                  store.state.selectedHostId == nil || SessionIdentity.same(store.state.selectedHostId, host),
                  store.missionVisit == visit, store.connectionGeneration == generation,
                  SessionIdentity.same(store.sessionBrowserHost, host), SessionIdentity.same(mission.host, host),
                  model.pendingNavigation == nil, !model.needsNavigationConfirmation else { return false }
            return model.showsMissions || model.pane == .mission(MissionGridKey(mission))
        }
        func resolve(_ mission: VaporMission, _ target: String) -> MissionBrowserSession? {
            guard available(mission) else { return nil }
            return MissionBrowserSession(mission: mission, target: target, host: host,
                                         rows: store.state.tasks, browser: store.sessionBrowser)
        }
        return MissionBrowserSource { mission, target in
            MissionBrowserSession.review({ resolve(mission, target) }) { task in
                MissionBrowserSession.open(task, in: model, store: store)
            }
        } refresh: { mission in
            guard available(mission), let latest = try? await store.client.mission(host: host, id: mission.id),
                  latest.status == .active, latest.revision == mission.revision,
                  FieldSubject(latest) == FieldSubject(mission),
                  SessionIdentity.same(latest.activeRunId, mission.activeRunId),
                  available(mission), !Task.isCancelled else { return false }
            return await store.sessionBrowser.refresh()
        }
    }
}
