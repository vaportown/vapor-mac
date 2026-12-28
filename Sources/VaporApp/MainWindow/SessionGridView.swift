// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

/// Missions, pins, open work and finished sessions share one scroll document.
/// A new result changes the report in place. Navigation uses the same projection.
struct SessionGridView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator

    fileprivate static let padding: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let _ = model.observeReaderLayout?("gridPrepareBegin")
            let width = Self.contentWidth(geo.size.width)
            let snapshot = store.gridPresentation
            let rows = model.gridDocument(store)
            let pending = model.drawnPending(store)
            let fitted = model.showsArchive ? GridDensity.standard :
                GridDensity.fitting(count: rows.openCount, width: width, height: geo.size.height)
            let requested = model.chosenDensity ?? fitted
            let limit = GridDensity.largestCard(width: width)
            let density = model.displayedDensity(requested, limit: limit)
            let columns = density.fittedColumns(count: rows.openCount, width: width, height: geo.size.height)
            let missionDensity = model.compactLayout ? GridDensity.list :
                (density.isTile || model.chosenDensity == nil ? GridDensity.standard.effective(width: width) : density)
            let _ = model.observeReaderLayout?("gridPrepareEnd")
            SessionGridDocument(store: store, model: model, overlayCoordinator: overlayCoordinator, rows: rows,
                                pending: pending,
                                snapshot: PoolState(accounts: snapshot.accounts, leases: snapshot.leases,
                                                    hosts: snapshot.hosts, selectedHostId: snapshot.selectedHostId),
                                density: density, columns: columns, missionDensity: missionDensity, width: width)
                .onChange(of: missionDensity.columns(width: width), initial: true) { _, value in model.missionColumns = value }
                .onChange(of: fitted, initial: true) { _, value in model.fittedDensity = value }
                .onChange(of: limit, initial: true) { _, value in model.gridZoomLimit = value }
                .onChange(of: columns, initial: true) { _, value in
                    model.gridColumns = value
                    if model.selection != nil || model.missionCursor != nil { model.revealsSelection = true }
                }
        }
        .onChange(of: store.gridPresentation.filteredTasks.map(\.project)) { _, _ in
            store.marks.noteProjects(in: store.state.filteredTasks)
        }
        .onAppear { store.marks.noteProjects(in: store.state.filteredTasks) }
    }

    private static func contentWidth(_ width: CGFloat) -> CGFloat {
        max(0, width - padding * 2)
    }

    // spec[impl ui.chip.project-label]
    // Use the same names in both panes, sized for the narrower one.
    static func projectLabels(_ state: PoolState, marks: SessionMarks.Lookup, archived: Bool,
                              window: CGFloat, grid: CGFloat) -> [String: String] {
        let width: CGFloat
        if grid == 0 {
            width = window
        } else if grid == window {
            width = contentWidth(grid)
        } else {
            width = min(contentWidth(grid), window - grid - PaneDivider.thickness)
        }
        return VaporAppCoreBridge.shared.labels(for: state, marks: marks, archived: archived, width: Float(width))
    }

    /// Prompts own their controls. Finish their last row with ordinary
    /// session cells so the reusable grid starts on a column boundary.
    static func fixedPrefix(count: Int, lastPrompt: Int?, columns: Int, paginated: Bool = false) -> Int {
        let width = max(1, columns)
        let prefix = lastPrompt.map { ($0 / width + 1) * width } ?? 0
        // spec[impl session.grid.layout]
        // A second page used to replace every visible card with a recycled
        // one. Keep the same positions as the document grows.
        return paginated || count - prefix > SessionGrid.recentPage ? min(prefix, count) : count
    }
}

/// A return to the foreground asks for fresh chapters. Observe that
/// transition here so the grid keeps its cells while the reader checks.
private struct SessionMapRefresh: View {
    let store: PoolStore
    let model: MainWindowModel
    let rows: MainWindowModel.GridArrangement

    var body: some View {
        let sections = model.gridMembers(store, rows: rows)
        let request = model.sessionMap.request(store: store, sessions: sections.layout.sessions, rows: rows, model: model)
        ForegroundVisibility { model.sessionMap.visibilityChanged($0, store: store) }
            .onChange(of: model.sessionMap.accessToken(store: store), initial: true) { _, _ in
                model.sessionMap.invalidateAccess(store: store)
            }
            .task(id: request) { await model.sessionMap.resolve(request, store: store, model: model) }
            .onDisappear { model.sessionMap.suspend() }
    }
}

// spec[impl session.grid.activity] spec[impl session.grid.stable-order]
/// Only this section observes changes in activity order. Keep the document,
/// its scroll position and the panel beside it independent of the ranking.
private struct SessionActivityOrder<Content: View>: View {
    let sessions: [TaskRecord]
    let latest: MainWindowModel.GridArrangement?
    let content: ([TaskRecord]) -> Content

    var body: some View {
        content(latest?.latestOrder.applying(to: sessions) ?? sessions)
    }
}

/// A pending keyboard reveal should not invalidate the entire scroll document.
private struct SessionSelectionReveal: ViewModifier {
    let model: MainWindowModel
    let activity: SessionScrollActivity

    func body(content: Content) -> some View {
        content
            // Return to the idle value after each request. The next open
            // may target the same row after the person scrolled elsewhere.
            .transformPreference(SelectedSessionFrameKey.self) { [requested = model.revealsSelection] rect in
                if !requested { rect = .zero }
            }
            .onPreferenceChange(SelectedSessionFrameKey.self) { rect in
                // Only after a keyboard move or an open from the menu bar: the grid
                // never pulls the view away from where the person scrolled.
                guard rect != .zero, model.revealsSelection else { return }
                model.revealsSelection = false
                activity.controller.reveal(top: rect.minY - 6, bottom: rect.maxY + 6)
            }
    }
}

private struct SessionGridDocument: View {
    let store: PoolStore
    let model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let rows: MainWindowModel.GridArrangement
    let pending: [PendingDispatch]
    let snapshot: PoolState
    let density: GridDensity
    let columns: Int
    let missionDensity: GridDensity
    let width: CGFloat

    @State private var activity = SessionScrollActivity()
    @State private var renderWindow = SessionRenderWindow()
    /// Lets a cell slide between sections (pin, unpin) instead of fading.
    @Namespace private var cellSpace
    @State private var missionDrop = MissionDropSession()
    @State private var lastMissionRead: (next: MissionBoundary, displayed: Int)?
    @State private var settledMissionFilter = ""
    @Environment(\.layoutDirection) private var direction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let latest = model.sessionMap.order == .latest && rows.unplaced.count > 1
        let sections = latest ? model.gridMembers(store, rows: rows) : model.gridSections(store, rows: rows)
        VStack(spacing: 0) {
            if let path = store.marks.setAsidePath { setAsideNotice(path) }
            content(sections, latest: latest ? rows : nil)
        }
        .background(SessionMapRefresh(store: store, model: model, rows: rows))
    }

    private var cellSize: CGSize {
        let gaps = CGFloat(columns - 1) * CGFloat(GridDensity.gap)
        return CGSize(width: max(0, width - gaps) / CGFloat(columns), height: CGFloat(density.cellHeight))
    }

    @ViewBuilder
    private func content(_ sections: MissionGridSections, latest: MainWindowModel.GridArrangement?) -> some View {
        let layout = sections.layout
        let readers = model.showsArchive ? OlderSessionSource.targets(store, model: model) : []
        let empty = layout.isEmpty && pending.isEmpty && !sections.showsMissions && readers.isEmpty
        // Keep the viewport mounted for zero matches. A correction can match a
        // title that has no words in common with the original prompt.
        if !filtering && empty {
            emptyState
        } else {
            VaporSmoothScrollView(controller: activity.controller, onEmptyClick: emptyCanvasFocusAction) {
                VStack(alignment: .leading, spacing: 10) {
                    if sections.showsMissions {
                        missionSection(sections)
                    }
                    if empty {
                        emptyState
                    } else if model.showsArchive {
                        if !layout.archived.isEmpty {
                            section(.archived, tasks: Array(layout.archived.prefix(model.archiveShown)), total: layout.archived.count,
                                    pending: [])
                        }
                        ForEach(readers) { reader in
                            OlderSessionSection(source: reader, store: store, model: model, columns: columns,
                                                size: cellSize, renderWindow: renderWindow)
                        }
                    } else {
                        if !layout.pinned.isEmpty {
                            section(.pinned, tasks: layout.pinned, total: layout.pinned.count, pending: [])
                        }
                        if !layout.sessions.isEmpty || !pending.isEmpty {
                            SessionActivityOrder(sessions: layout.sessions, latest: latest) { ordered in
                                section(.sessions, tasks: ordered, total: ordered.count, pending: pending,
                                        map: sections.sessionMap)
                            }
                        }
                        if !layout.recent.isEmpty {
                            recentSection(layout.recent)
                        }
                    }
                }
                .padding(.horizontal, SessionGridView.padding)
                .padding(.top, 10)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .coordinateSpace(name: "vaporSessionGrid")
                .summaryDocument(store, grid: .init(archived: model.showsArchive, filtering: filtering), renderWindow: renderWindow)
                .backgroundPreferenceValue(SessionFrames.self) { frames in
                    if sections.sessionMap != nil {
                        SessionTopicJump(controller: model.sessionMap, activity: activity, frames: frames)
                    }
                }
                .environment(\.sessionScroll, activity)
                .animation(reduceMotion ? nil : SessionListMotion.spring, value: motionSignature(layout))
                .modifier(SessionSelectionReveal(model: model, activity: activity))
            }
            .background {
                SessionScrollObserver(store: store, activity: activity, isOpen: store.isMainWindowOpen,
                                      latestGrid: model.sessionMap.order == .latest ? rows : nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .modifier(SessionGridZoom(model: model, width: width))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(model.showsArchive ? "Archived sessions" : "Sessions")
            .accessibilityIdentifier("vapor.grid")
        }
    }

    private struct MissionBoundary: Hashable {
        let connection: UInt64
        let archived: Bool
        let filter: String
        var cursors: [Data: String]
    }

    private var missionBoundary: MissionBoundary {
        MissionBoundary(connection: store.connectionGeneration, archived: model.showsArchive,
                        filter: model.filter.trimmingCharacters(in: .whitespacesAndNewlines),
                        cursors: model.missionGrid.more)
    }

    /// spec[impl mission.grid.section]
    private func missionSection(_ sections: MissionGridSections) -> some View {
        let density = missionDensity
        let columns = density.columns(width: width)
        let cellSize = CGSize(width: max(0, width - CGFloat(columns - 1) * GridDensity.gap) / CGFloat(columns),
                              height: density.cellHeight)
        let missions = sections.missions
        let grid = model.missionGrid
        let actionScope = grid.dragScope
        let layout = MissionDropLayout(keys: missions.map(\.gridKey), columns: columns, size: cellSize, direction: direction)
        let isLocal = !store.connectionMode.isCloudRelay
        return VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader("Missions") {
                if grid.failed {
                    Button("Retry") { model.refreshMissions() }
                        .modifier(MissionReadAvailability(grid: grid)).buttonStyle(.plain)
                        .accessibilityIdentifier("vapor.grid.missions.retry")
                }
            }
            if grid.failed {
                Text("Some Missions could not be read from their host.").font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if let error = grid.placementError {
                Text(error).font(VaporFont.reading(11)).foregroundStyle(VaporTheme.warn)
            }
            FixedCellGrid(columns: columns, cell: cellSize, gap: CGFloat(GridDensity.gap)) {
                ForEach(missions, id: \.gridKey) { mission in
                    let host = isLocal ? nil : snapshot.uniqueHost(mission.gridKey.host)?.name ?? mission.gridKey.host
                    let manager = sections.manager(for: mission.gridKey, rows: rows)
                    // Like session rows, these positions belong to the grid. Moving the
                    // highlight or changing a status cannot resize the adjoining cards.
                    Color.clear.frame(width: cellSize.width, height: cellSize.height)
                        .overlay {
                            MissionGridCell(item: mission, host: host, density: density, manager: manager,
                                            scope: actionScope, store: store, model: model, overlayCoordinator: overlayCoordinator)
                        }
                }
            }
            .onDrop(of: [MissionGridDrag.contentType], delegate: MissionGridDestination(
                layout: layout, grid: grid, session: missionDrop))
            .onChange(of: layout) { _, _ in missionDrop.invalidate() }
            .onDisappear { missionDrop.invalidate() }
            if !grid.more.isEmpty, model.canPageSessionGrid(store), let source = grid.scope {
                // The host pages all Missions. Try one page even if none are
                // visible, then wait for a click if that page added no cards.
                let page = missionBoundary
                let displayed = missions.count
                let paused = lastMissionRead?.next == page && lastMissionRead?.displayed == displayed
                let automatic = store.isMainWindowOpen && store.allowConnections && !grid.failed
                    && !paused && page.filter == settledMissionFilter
                VaporNextPage("Show more Missions", id: page, failure: "Couldn’t read more Missions.",
                              automatic: automatic) {
                    guard store.isMainWindowOpen, store.allowConnections, model.canPageSessionGrid(store),
                          !grid.busy, !Task.isCancelled, source == MissionGridScope(store),
                          page == missionBoundary else { return }
                    let client = store.client
                    await grid.load(source, nextPage: true) { try await client.missions(host: $0, after: $1) }
                    guard !Task.isCancelled, source == grid.scope else { return }
                    if grid.failed, page.cursors == grid.more { throw MissionPageUnavailable() }
                    if page.cursors != grid.more {
                        var next = page
                        next.cursors = grid.more
                        lastMissionRead = (next, displayed)
                    }
                }
                .id(store.isMainWindowOpen)
                .modifier(MissionReadAvailability(grid: grid))
                .task(id: page.filter) {
                    // Match the archive's delay instead of reading on each keystroke.
                    if !page.filter.isEmpty { try? await Task.sleep(for: .milliseconds(180)) }
                    if !Task.isCancelled { settledMissionFilter = page.filter }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.grid.missions")
    }

    private struct MissionPageUnavailable: Error {}

    /// What the grid animates on: which cells, in which order, and where the sections split.
    private func motionSignature(_ layout: SessionGridLayout) -> [String] {
        var ids = layout.pinned.map(\.hostIdentity)
        ids.append("|")
        ids += layout.sessions.map(\.hostIdentity)
        ids.append("|")
        // Revealing the next batch changes the scroll range, not the order.
        ids += layout.recent.map(\.hostIdentity)
        ids.append("|")
        ids += layout.archived.map(\.hostIdentity)
        return ids
    }

    /// Shown once after the marks file could not be read: the arrangement started fresh
    /// and the old file is kept where this says.
    private func setAsideNotice(_ path: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VaporGlyphIcon(glyph: .warning, size: 12)
                .foregroundStyle(VaporTheme.warn)
            VStack(alignment: .leading, spacing: 3) {
                Text("Vapor couldn’t read your pins and session order. The grid opened with the default order.")
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.ink)
                Text("The old file is kept at \((path as NSString).abbreviatingWithTildeInPath).")
                    .font(VaporFont.reading(10.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Dismiss") { store.marks.setAsidePath = nil }
                .buttonStyle(.plain)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .accessibilityIdentifier("vapor.grid.marks-set-aside.dismiss")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.calloutBg))
        .padding(.horizontal, SessionGridView.padding)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.grid.marks-set-aside")
    }

    // MARK: - Sections

    @ViewBuilder
    private func section(_ section: GridSection, tasks: [TaskRecord], total: Int, pending: [PendingDispatch],
                         map: SessionMap? = nil) -> some View {
        let shown = tasks.filter { !store.pendingDispatches.hides($0) }
        let hidden = total - tasks.count
        VStack(alignment: .leading, spacing: 6) {
            // A prompt that did not start is listed, and is not a session to count.
            VaporSectionHeader(header(section.title, count: shown.count + pending.filter { !$0.isFailed }.count + hidden),
                               dotColor: section == .pinned ? VaporTheme.inkMuted : nil) {
                if (section == .sessions || (section == .pinned && rows.layout.sessions.isEmpty)),
                   rows.openCount > 0 || model.chosenDensity != nil {
                    SessionMapControls(store: store, model: model, overlay: overlayCoordinator, width: width,
                                       movable: section == .sessions ? rows.movableCount(in: tasks) : 0,
                                       rows: rows, sessions: section == .sessions ? shown : [], map: map)
                }
            }
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("vapor.grid.section.\(section.rawValue)")
                .dropDestination(for: String.self) { subjects, _ in
                    dropAtEnd(subjects, of: section, count: shown.count)
                }
            cells(items: pending.map(GridItem.queued) + shown.map { GridItem.task($0.hostIdentity) },
                  section: section, edges: .init(tasks), map: map,
                  paginated: section == .archived && total > SessionGrid.recentPage)
            if hidden > 0 {
                let count = model.archiveShown
                VaporPageFooter("More archived sessions", id: count) {
                    if count == model.archiveShown { model.archiveShown += SessionGrid.recentPage }
                }.accessibilityIdentifier("vapor.grid.archive.more")
            }
        }
    }

    @ViewBuilder
    private func recentSection(_ sessions: [TaskRecord]) -> some View {
        // A failed session drawn as its failed prompt has no second cell here.
        let shown = sessions.prefix(model.recentShown).filter { !store.pendingDispatches.hides($0) }
        let startOfToday = store.startOfTodaySecs
        let days = Dictionary(grouping: shown) { RecentDay.of($0.updatedAtSecs, startOfTodaySecs: startOfToday) }
        VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader(header(GridSection.recent.title, count: sessions.count)) {
                Text("By day · Project colors")
                    .font(VaporFont.regular(10.5)).foregroundStyle(VaporTheme.inkSubtle).lineLimit(1)
            }
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("vapor.grid.section.recent")
            ForEach([RecentDay.today, .yesterday, .earlier], id: \.self) { day in
                if let group = days[day], !group.isEmpty {
                    Text(day.title)
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .padding(.top, 2)
                        .padding(.leading, 2)
                    cells(items: group.map { GridItem.task($0.hostIdentity) }, section: .recent,
                          paginated: sessions.count > SessionGrid.recentPage)
                }
            }
            if sessions.count > model.recentShown {
                let count = model.recentShown
                VaporPageFooter("More recent sessions", id: count) {
                    if count == model.recentShown { model.recentShown += SessionGrid.recentPage }
                }.accessibilityIdentifier("vapor.grid.recent.more")
            }
        }
    }

    /// Lines a queued prompt's cell has for its state or its error, under the title.
    private static func pendingLines(_ density: GridDensity) -> Int {
        switch density {
        case .list, .tile, .overview: return 1
        case .compact: return 2
        case .standard: return 4
        case .large: return 6
        }
    }

    private func header(_ title: String, count: Int) -> String {
        count > 1 ? "\(title) · \(count)" : title
    }

    private enum GridItem: Identifiable {
        case queued(PendingDispatch)
        case task(String)

        var id: String {
            switch self {
            case .queued(let pending): return "queued:\(pending.id)"
            case .task(let id): return id
            }
        }
    }

    /// A queued prompt takes a place in the grid but has no summary.
    /// Keep the positions independent of edits and scroll movement.
    // spec[impl session.grid.layout]
    private struct FixedSessionFrames: View, Equatable {
        let grid: SessionGridBand.Document
        let index: [String: Int]

        init(items: ArraySlice<GridItem>, columns: Int, size: CGSize) {
            grid = .init(ids: items.map(\.id), columns: max(1, columns), size: size, gap: CGFloat(GridDensity.gap), keep: [])
            var positions: [String: Int] = [:]
            for (position, item) in items.enumerated() {
                if case .task(let id) = item { positions[id] = position }
            }
            index = positions
        }

        var body: some View {
            GeometryReader { geo in
                SessionDocumentFrames(grid: grid, index: index, origin: geo.frame(in: .named("summaryDocument")).origin)
                    .equatable()
            }
        }
    }

    @ViewBuilder
    private func cells(items: [GridItem], section: GridSection, edges: GridMenu.Edges? = nil,
                       map: SessionMap? = nil, paginated: Bool = false) -> some View {
        let size = cellSize
        let rowCount = (items.count + max(1, columns) - 1) / max(1, columns)
        let accounts = snapshot.accounts
        let leases = snapshot.leases
        let relay = store.connectionMode.isCloudRelay
        // SessionCellContent tracks this card’s highlight when it reads the row.
        let cell: (String, Bool) -> SessionCell? = { key, pooled in
            guard let task = rows[key] else { return nil }
            return SessionCell(input: .init(task: task), identity: key, store: store, model: model,
                               overlayCoordinator: overlayCoordinator, section: section, edges: edges?.forSession(key), density: density,
                               topic: map?.subject(for: key), cellSpace: cellSpace, accounts: accounts, leases: leases, relay: relay,
                               hostName: snapshot.showsSessionHost ? snapshot.hostName(for: task.hostId) : nil, pooled: pooled,
                               isSelected: model.pane == .sessions && model[highlighted: key])
        }
        let lastPrompt = items.lastIndex { item in
            if case .queued = item { return true }
            return false
        }
        let fixed = SessionGridView.fixedPrefix(count: items.count, lastPrompt: lastPrompt,
                                                columns: columns, paginated: paginated)
        VStack(alignment: .leading, spacing: CGFloat(GridDensity.gap)) {
            if fixed > 0 {
                let leading = items.prefix(fixed)
                FixedCellGrid(columns: columns, cell: size, gap: CGFloat(GridDensity.gap)) {
                    ForEach(leading) { item in
                        switch item {
                        case .queued(let pending):
                            QueuedDispatchRow(pending: pending, store: store, verticalPadding: density == .overview ? 4 : density.isTile ? 6 : 8,
                                              metaLines: Self.pendingLines(density), isCell: true, tile: density.isTile,
                                              overview: density == .overview,
                                              isSelected: model.pane == .sessions && model.pendingSelection == pending.id,
                                              onEditDraft: { model.request(.editFailed(pending), store: store) },
                                              onSelect: { model.request(.row(.pending(pending), fromMenu: false, reveal: false), store: store) })
                                .frame(width: size.width, height: size.height, alignment: .topLeading)
                                // Like a session's cell, so an arrow key that lands here scrolls it into view.
                                .background(
                                    GeometryReader { geo in
                                        Color.clear.preference(
                                            key: SelectedSessionFrameKey.self,
                                            value: model.pendingSelection == pending.id ? geo.frame(in: .named("vaporSessionGrid")) : .zero
                                        )
                                    }
                                )
                        case .task(let id):
                            SessionCellFrame(id: id, size: size) { cell($0, false) }
                        }
                    }
                }
                .background {
                    FixedSessionFrames(items: leading, columns: columns, size: size)
                        .equatable()
                }
            }
            if fixed < items.count {
                let list = items.dropFirst(fixed).compactMap { item -> String? in
                    guard case .task(let id) = item else { return nil }
                    return id
                }
                RecycledSessionRows(ids: list, size: size, model: model, columns: max(1, columns),
                                    window: renderWindow, overlay: overlayCoordinator, store: store, rows: rows) { cell($0, true) }
            }
        }
        .modifier(SessionSceneSection(
            grid: lastPrompt == nil ? .init(ids: items.map(\.id), columns: max(1, columns),
                                            size: size, gap: CGFloat(GridDensity.gap), keep: []) : nil,
            rows: rows, map: map, store: store, model: model, overlay: overlayCoordinator
        ))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.title), \(items.count) \(items.count == 1 ? "session" : "sessions"), \(rowCount) rows of \(max(1, columns))")
    }

    // MARK: - Dropping

    private func task(_ subject: String) -> TaskRecord? {
        store.state.filteredTasks.first { $0.hostIdentity == subject }
    }

    private func dropAtEnd(_ subjects: [String], of section: GridSection, count: Int) -> Bool {
        guard !model.showsArchive, section.isOrderedByPerson, let subject = subjects.first, let dragged = task(subject) else {
            return false
        }
        model.move(dragged, to: section, index: count, store: store)
        return true
    }

    // MARK: - Empty

    @ViewBuilder private var emptyState: some View {
        // The setup prompt owns the first step until there is a login.
        if filtering || model.showsArchive || !store.state.filteredTasks.isEmpty
            || snapshot.filteredAccounts.contains(where: { !$0.isPreviousLogin }) {
            emptySessionList
        } else {
            Spacer(minLength: 0)
        }
    }

    private var emptySessionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(emptyTitle)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(2)
            Text(emptyDetail)
                .font(VaporFont.reading(11))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            if !filtering, !model.showsArchive, !store.state.filteredTasks.isEmpty {
                Button("Show archived") { model.request(.archive, store: store) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .help(VaporShortcut.showArchived.labelling("Show archived"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            if let action = emptyCanvasFocusAction {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: action)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("vapor.main.sessions.empty")
    }

    private var emptyCanvasFocusAction: (() -> Void)? {
        guard !overlayCoordinator.isMenuOpen, model.pendingNavigation == nil else { return nil }
        if filtering {
            guard model.pane == .sessions, !model.needsNavigationConfirmation else { return nil }
            return { model.request(.filter, store: store) }
        }
        guard !model.showsArchive else { return nil }
        return { store.promptFocusRequest &+= 1 }
    }

    private var filtering: Bool { !model.filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var emptyTitle: String {
        if filtering { return "No matching sessions" }
        if model.showsArchive { return "Nothing archived" }
        return store.state.filteredTasks.isEmpty ? "No sessions yet" : "Every session is archived"
    }

    private var emptyDetail: String {
        if filtering {
            return "Try a project name, a folder, or a few words from a prompt."
        }
        if model.showsArchive { return "Archive a session from its menu to keep it here, out of the grid." }
        return store.state.filteredTasks.isEmpty
            ? "Send a prompt here or start a session in your terminal. Start with @project to choose where it runs."
            : "Open the archive to read or restore a session."
    }
}

// MARK: - Layout

/// spec[impl session.grid.layout]
/// Places equal cells left to right, top to bottom, from their count alone. Nothing is
/// measured, so a cell's place never depends on its text.
struct FixedCellGrid: Layout {
    var columns: Int
    var cell: CGSize
    var gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let perRow = max(1, columns)
        let rows = (subviews.count + perRow - 1) / perRow
        let used = min(perRow, subviews.count)
        return CGSize(width: CGFloat(used) * cell.width + CGFloat(max(0, used - 1)) * gap,
                      height: CGFloat(rows) * cell.height + CGFloat(max(0, rows - 1)) * gap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let perRow = max(1, columns)
        for (index, subview) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % perRow) * (cell.width + gap)
            let y = bounds.minY + CGFloat(index / perRow) * (cell.height + gap)
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(cell))
        }
    }
}

// Observe the read on the two buttons that depend on it.
private struct MissionReadAvailability: ViewModifier {
    let grid: MissionGrid

    func body(content: Content) -> some View { content.disabled(grid.busy) }
}

/// A second drag can enter while AppKit is still decoding the first.
/// Bind the release to its card before requesting the transfer.
@MainActor final class MissionDropSession {
    private var hovering = false
    private var revision: UInt64 = 0

    func enter() { hovering = true }
    func exit() { hovering = false }

    func invalidate() {
        hovering = false
        revision &+= 1
    }

    func release(on target: MissionGridKey, in grid: MissionGrid) -> (@MainActor @Sendable (MissionGridDrag) -> Bool)? {
        guard hovering else { return nil }
        hovering = false
        // A malformed second transfer must not cancel a valid first one.
        let released = revision
        var delivered = false
        return { [weak self, weak grid] drag in
            guard let self, let grid, released == revision, !delivered else { return false }
            delivered = true
            return grid.drop(drag, on: target)
        }
    }
}

private struct MissionGridDestination: DropDelegate {
    let layout: MissionDropLayout
    let grid: MissionGrid
    let session: MissionDropSession

    func dropEntered(info: DropInfo) { session.enter() }
    func dropExited(info: DropInfo) { session.exit() }

    func performDrop(info: DropInfo) -> Bool {
        defer { session.exit() }
        guard let target = layout.target(at: info.location),
              let provider = info.itemProviders(for: [MissionGridDrag.contentType]).first,
              let deliver = session.release(on: target, in: grid) else { return false }
        _ = provider.loadTransferable(type: MissionGridDrag.self) { result in
            guard case let .success(drag) = result else { return }
            Task { @MainActor in _ = deliver(drag) }
        }
        return true
    }
}

private struct MissionDropLayout: Equatable {
    let keys: [MissionGridKey]
    let columns: Int
    let size: CGSize
    let direction: LayoutDirection

    func target(at point: CGPoint) -> MissionGridKey? {
        let layout = SessionGridBand.Document(ids: keys.map(\.subject), columns: columns, size: size,
                                              gap: CGFloat(GridDensity.gap), keep: [])
        guard let subject = layout.key(at: point, direction: direction) else { return nil }
        return keys.first { $0.subject == subject }
    }
}

extension VaporOverlayCoordinator {
    /// A keyboard request can still be waiting for its row's anchor after
    /// the host removes the row. A replacement cannot claim that request.
    func dismissGridActions(_ id: String) {
        if isOpen(id: id) { dismiss() }
        if keyboardContextMenuID == id { keyboardContextMenuID = nil }
    }
}

/// The session stays reachable from its Mission through the same selection and summary paths as a session row.
private struct MissionGridCell: View {
    let item: MissionGridItem
    let host: String?
    let density: GridDensity
    let manager: TaskRecord?
    let scope: UUID
    let store: PoolStore
    let model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator

    var body: some View {
        let grid = model.missionGrid
        let mission = item.mission
        let key = item.gridKey
        let selected = model.highlightsMission(key, manager: manager, store: store)
        let details = manager.map { (task: $0, display: store.display($0)) }
        let card = VaporMissionCell(mission, host: host, density: density, selected: selected || model.pane == .mission(key),
                                    pinned: grid.isPinned(key), managerModel: manager?.model, needsYou: manager?.needsYou == true,
                                    managerStatus: details.map { status($0.task, display: $0.display) }, manager: details,
                                    openSession: manager.map { task in { open(task, on: key) } }) {
            model.request(.pane(.mission(key)), store: store)
        }
        Group {
            if let manager {
                card.summaryRow(manager)
            } else {
                card
            }
        }
        .background {
            if selected {
                GeometryReader { geo in
                    Color.clear.preference(key: SelectedSessionFrameKey.self, value: geo.frame(in: .named("vaporSessionGrid")))
                }
            }
        }
        .draggable(MissionGridDrag(window: scope, subject: key.subject))
        .vaporContextMenu(id: key.subject, coordinator: overlayCoordinator, minWidth: 180) {
            missionActions(key) + sessionActions(key)
        }
        .onChange(of: scope) { _, _ in overlayCoordinator.dismissGridActions(key.subject) }
        .onChange(of: manager?.hostIdentity) { _, _ in overlayCoordinator.dismissGridActions(key.subject) }
        .onDisappear { overlayCoordinator.dismissGridActions(key.subject) }
        .accessibilityActions {
            ForEach(sessionActions(key)) { item in
                Button(action: item.action) { Text(verbatim: item.title) }
            }
        }
        .accessibilityAction(named: grid.isPinned(key) ? "Unpin" : "Pin") { grid.togglePin(key, scope: scope) }
        .accessibilityAction(named: "Move earlier") { grid.step(key, by: -1, scope: scope) }
        .accessibilityAction(named: "Move later") { grid.step(key, by: 1, scope: scope) }
    }

    private func status(_ task: TaskRecord, display: SessionDisplay) -> String {
        switch TaskPresentation.mark(for: task) {
        case .launching: "Launching"
        case .working: display.progress ?? "Working"
        case .failed: "Failed"
        default: TaskPresentation.section(for: task).title
        }
    }

    private func open(_ task: TaskRecord, on key: MissionGridKey) {
        GridMenu.open(task, store: store, model: model, reveal: true, mission: .init(key: key, scope: scope))
    }

    private func sessionActions(_ key: MissionGridKey) -> [VaporMenuItem] {
        guard let manager else { return [] }
        return GridMenu.sessionActions(task: manager, store: store, model: model, mission: .init(key: key, scope: scope))
    }

    private func missionActions(_ key: MissionGridKey) -> [VaporMenuItem] {
        let grid = model.missionGrid
        let pin = grid.isPinned(key)
        let group = grid.group(for: key)
        var actions = [VaporMenuItem(id: "pin", title: pin ? "Unpin" : "Pin", glyph: .pin) { grid.togglePin(key, scope: scope) }]
        if key != group.first { actions.append(VaporMenuItem(id: "earlier", title: "Move earlier", glyph: .chevronLeft) { grid.step(key, by: -1, scope: scope) }) }
        if key != group.last { actions.append(VaporMenuItem(id: "later", title: "Move later", glyph: .chevronRight) { grid.step(key, by: 1, scope: scope) }) }
        return actions
    }
}

// MARK: - Cell

/// One session: its state mark and title, its project and model, and what it last said or
/// is waiting for. A click opens it in the panel; a drag moves it.
struct SessionCell: View {
    // SwiftUI must replace the action target even when two spellings of
    // a wrapper or a native conversation compare equal as Swift strings.
    struct Input: Equatable {
        let task: TaskRecord
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.task.sameSurfaceRecord(as: rhs.task) }
    }
    let input: Input
    var task: TaskRecord { input.task }
    // Explicit even for Swift strings that compare equal across distinct hosts.
    let identity: String
    let store: PoolStore
    let model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let section: GridSection
    let edges: GridMenu.Edges?
    let density: GridDensity
    var topic: SessionMap.Topic?
    let cellSpace: Namespace.ID
    let accounts: [AccountRecord]
    let leases: [Lease]
    let relay: Bool
    let hostName: String?
    let pooled: Bool
    let isSelected: Bool

    @State private var hovered: String?
    @State private var overActions = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var isHovering: Bool { hovered == identity }
    @Environment(\.sessionScroll) private var activity
    @Environment(\.vaporSessionSlotProjection) private var slots

    private var mark: TaskMark { TaskPresentation.mark(for: task) }
    // spec[impl session.grid.activity] spec[impl ui.motion.reduced]
    private func titleMotion(_ display: SessionDisplay) -> ActivitySweep {
        let active = isSelected && activity?.scrolling != true && model.filter.isEmpty && !model.showsArchive
            && store.isMainWindowOpen && !model.sessionsCovered && !overlayCoordinator.isMenuOpen
            && model.workspaceConnected(store) && store.canSweep(task, display: display)
        return ActivitySweep(task: task, active: active, controller: activity?.controller)
    }

    private func dismissActions(for id: String) {
        overlayCoordinator.dismissGridActions("main.session." + id)
    }

    private func updateActions(_ old: GridMenu.Target, _ new: GridMenu.Target) {
        let previous = old.task.hostIdentity
        let changed = !old.sameSession(as: new)
        if changed {
            activity?.cancelHover(id: previous)
            model.sessionMap.clearPointer(leaving: previous)
            hovered = nil
            overActions = false
        }
        dismissActions(for: previous)
    }

    private func setHover(_ inside: Bool) {
        if !inside && overActions { overActions = false }
        let id = identity
        let value = $hovered
        let controller = model.sessionMap, subject = topic?.id
        let target = Binding(get: { value.wrappedValue == id }, set: { enabled in
            if enabled {
                value.wrappedValue = id
                if let subject { controller.point(at: id, topic: subject) }
            } else if value.wrappedValue == id {
                value.wrappedValue = nil
                controller.clearPointer(leaving: id)
            }
        })
        if let activity {
            activity.hover(inside, id: id, target: target)
        } else {
            target.wrappedValue = inside
        }
    }

    private var showsHoverActions: Bool { isHovering }

    private var modelLabel: String? {
        TaskModelResolver.resolve(task: task, leases: leases, accounts: accounts, relay: relay).shortLabel
    }

    var body: some View {
#if DEBUG
        let _ = SessionGridMeasurement.active?.recordBody(identity)
        let _ = SessionGridMeasurement.active?.observeCard?(identity, isSelected)
#endif
        let display = store.display(task)
        Group {
            let view = cell(display)
            if pooled {
                // Rebinding a fixed slot isn't a move. Keep it out of the
                // matched geometry graph as the viewport advances.
                view
            } else {
                view.matchedGeometryEffect(id: identity, in: cellSpace, properties: .position)
                    .dropDestination(for: String.self) { subjects, _ in
                        GridMenu.drop(subjects, on: task, store: store, model: model)
                    }
            }
        }
        // Keep the drag source mounted when the pointer scrolls the grid.
        .draggable(identity) {
            VaporMarkdownPreview(display.titleSource, size: 12, role: .title)
                .lineLimit(1)
                .frame(maxWidth: 480, alignment: .leading)
                .privacySensitive()
                .foregroundStyle(VaporTheme.ink)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(VaporTheme.tabActiveBg))
        }
    }

    private func cell(_ display: SessionDisplay) -> some View {
        Button {
            GridMenu.open(task, store: store, model: model)
        } label: {
            content(display)
                .padding(.horizontal, density == .overview ? 5 : density.isTile ? 7 : 10)
                .padding(.vertical, density == .overview ? 4 : density.isTile ? 6 : density == .list ? 7 : 9)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .frame(height: CGFloat(density.cellHeight), alignment: .topLeading)
                .background(background)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) { hoverActions(title: display.title) }
        .flashOnChange(of: TaskPresentation.changeSignal(for: task),
                       key: store.sessionFlashKey(store.pendingDispatches.rowKey(for: task), inWindow: true),
                       current: store.sessionsCurrent && store.isMainWindowOpen,
                       tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .background {
            // The recycled grid already publishes its selected row's frame.
            if !pooled && isSelected {
                GeometryReader { geo in
                    Color.clear.preference(key: SelectedSessionFrameKey.self, value: geo.frame(in: .named("vaporSessionGrid")))
                }
            }
        }
        .help(density.isTile ? "" : helpText(display))
        .background {
            if density.isTile, isHovering, !overActions {
                SessionTileHint(store: store, model: model, target: .init(task: task), overlay: overlayCoordinator)
                    .id(identity)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(display))
        .accessibilityAction { GridMenu.open(task, store: store, model: model, reveal: true) }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("vapor.grid.cell.\(identity)")
        .modifier(SessionCellActions(task: task, store: store, model: model, section: section, edges: edges, onTargetChange: updateActions))
        .markdownRowActions()
        .onHover(perform: setHover)
        .onDisappear {
            activity?.cancelHover(id: identity)
            model.sessionMap.clearPointer(leaving: identity)
            dismissActions(for: identity)
        }
        .vaporContextMenu(id: "main.session.\(identity)", coordinator: overlayCoordinator, minWidth: 180) {
            let defaults = GridMenu.items(task: task, store: store, model: model, section: section)
            if model.showsArchive { return defaults }
            let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
            let menu = VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: defaults,
                                          hasPrompt: !task.prompt.isEmpty,
                                          onAction: { id in
                                              guard GridMenu.isCurrent(task, store: store, model: model) else { return }
                                              handleSlotAction(id)
                                          })
            // A custom menu can omit the default slot. Keep terminal actions reachable.
            return GridMenu.withTerminalActions(menu, defaults: defaults)
        }
    }

    @ViewBuilder
    private func content(_ display: SessionDisplay) -> some View {
        switch density {
        case .tile, .overview:
            tile(display)
        case .list:
            HStack(alignment: .top, spacing: 8) {
                markView
                VStack(alignment: .leading, spacing: 3) {
                    titleRow(display, lines: 1)
                    HStack(spacing: 6) {
                        chip
                        lineText(display, lines: 1)
                    }
                }
            }
        case .compact:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 7) {
                    markView
                    titleRow(display, lines: 2)
                }
                HStack(spacing: 6) {
                    chip
                    lineText(display, lines: 1)
                }
            }
        case .standard, .large:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 7) {
                    markView
                    titleRow(display, lines: 2)
                }
                HStack(spacing: 6) {
                    chip
                    modelView
                    progressText(display.progress ?? SessionMarkView.spokenState(mark))
                        .modifier(SessionSwitchTransition(switching: display.isSwitching))
                    if let hostName {
                        Text(hostName)
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .lineLimit(1)
                    }
                }
                if let extra = display.supplement {
                    let lines = density == .large ? 2 : 1
                    VStack(alignment: .leading, spacing: 2) {
                        if display.showingPreview, case .turn = extra {
                            SessionSummaryNote(note: extra, lines: lines)
                            lineText(display, lines: lines)
                        } else {
                            lineText(display, lines: lines)
                            SessionSummaryNote(note: extra, lines: lines)
                        }
                    }
                } else {
                    lineText(display, lines: density == .large ? 5 : 2)
                }
            }
        }
    }

    // spec[impl session.grid.cell-content+3]
    // Give a finished result the remaining line while a newer turn is
    // summarizing or waiting for an answer. Its state stays above the result.
    private func lastResult(_ display: SessionDisplay) -> SessionDisplay.Supplement? {
        display.latestTurn.map {
            SessionChapters.isStatus($0) ? .report($0) : .turn($0)
        } ?? display.replyExcerpt.map(SessionDisplay.Supplement.reply)
    }

    // spec[impl session.grid.identity]
    private func tile(_ display: SessionDisplay) -> some View {
        let state = display.progress ?? SessionMarkView.spokenState(mark)
        let result = lastResult(display)
        let overview = density == .overview
        let side: CGFloat = overview ? 16 : 18
        return VStack(alignment: .leading, spacing: overview ? 1 : 2) {
            HStack(spacing: overview ? 3 : 4) {
                markView.frame(width: side, height: side)
                let label = Text(verbatim: state).modifier(SessionSwitchTransition(switching: display.isSwitching))
                if (display.progress == nil || model.sessionMap.order == .latest) && !showsHoverActions {
                    let timestamp = model.sessionMap.order == .latest ? task.updatedAtSecs : since
                    LiveClock(store: store, relativeTo: timestamp) { now in
                        #if DEBUG
                        let _ = SessionGridMeasurement.active?.recordClock(now)
                        #endif
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 3) {
                                label
                                Spacer(minLength: 0)
                                Text(VaporTheme.relativeTime(since: timestamp, nowSecs: now))
                                    .foregroundStyle(VaporTheme.inkSubtle)
                            }
                            label
                        }
                    }
                } else {
                    label.padding(.trailing, showsHoverActions ? 20 : 0)
                }
            }
            .font(VaporFont.regular(10))
            .lineLimit(1)
            .minimumScaleFactor(0.9)
            .foregroundStyle(mark == .needsYou ? VaporTheme.warn : mark == .failed ? VaporTheme.err : VaporTheme.inkMuted)
            .modifier(SummaryShimmer(active: display.showingPreview && display.activity == nil))
            VaporMarkdownPreview(display.titleSource, size: 11, role: .heading)
                .lineLimit((result == nil ? 3 : 2) - (overview ? 1 : 0))
                .allowsTightening(overview)
                .minimumScaleFactor(overview ? 0.92 : 1)
                .truncationMode(overview && result != nil ? .middle : .tail)
                .foregroundStyle(VaporTheme.ink)
                .modifier(titleMotion(display))
                .privacySensitive()
            if let result { SessionSummaryNote(note: result, lines: 1) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var markView: some View {
        // Reuse the stateless avatar when a cell shows a different session.
        // Keep custom visuals and their image requests bound to one session.
        if case let .sessionAvatar(id, size, status) = slots.node(.sessionRowLeadingVisual, task: task) {
            let side: Double = switch density {
            case .large: 32
            case .standard: 24
            case .tile: 18
            case .overview: 16
            case .list, .compact: size
            }
            VaporSlotRenderer.sessionAvatar(id: id, size: side, status: status, topic: topic?.id,
                                            projectSlot: store.marks.slot(for: task.project))
            #if DEBUG
                .onAppear {
                    SessionGridMeasurement.active?.avatarMounts += 1
                    SessionGridMeasurement.active?.observeAvatarMount?(identity)
                }
            #endif
        } else {
            VaporSessionSlot(.sessionRowLeadingVisual, task: task, providerSlot: ProviderPaletteSlot.slot(for: task.provider).rawValue) {
                AnimatedSessionMark(kind: .session(mark))
                    .frame(width: 14, height: 15, alignment: .center)
            }
            .id(identity)
        }
    }

    @ViewBuilder
    private func titleRow(_ display: SessionDisplay, lines: Int) -> some View {
        // A native link view reports its bottom edge as its baseline.
        // Aligning that edge to the clock pushes a wrapped link into the next row.
        HStack(alignment: .top, spacing: 6) {
            VaporMarkdownPreview(display.titleSource, size: density == .large ? 14 : 12, role: .title)
                .privacySensitive()
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(lines)
                .truncationMode(.tail)
                .modifier(titleMotion(display))
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.marks.isPinned(task), section != .pinned {
                VaporGlyphIcon(glyph: .pin, size: 10).foregroundStyle(VaporTheme.inkSubtle)
            }
            if (density == .compact || density == .list),
               display.progress != nil || (task.needsYou && lastResult(display) != nil) {
                progressText(display.progress ?? SessionMarkView.spokenState(mark))
                    .modifier(SessionSwitchTransition(switching: display.isSwitching))
                    .modifier(SummaryShimmer(active: display.showingPreview && display.activity == nil && lastResult(display) != nil))
                    .frame(minWidth: 24, alignment: .trailing).opacity(showsHoverActions ? 0 : 1)
            } else {
                LiveClock(store: store, relativeTo: since) { now in
                    #if DEBUG
                    let _ = SessionGridMeasurement.active?.recordClock(now)
                    #endif
                    Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                        .font(VaporFont.regular(10.5))
                        .monospacedDigit()
                        .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                        .frame(minWidth: 24, alignment: .trailing).opacity(showsHoverActions ? 0 : 1)
                }
            }
        }
    }

    // spec[impl session.grid.activity]
    private func progressText(_ label: String) -> some View {
        Text(verbatim: label)
            .font(VaporFont.regular(10.5))
            .foregroundStyle(mark == .working ? VaporTheme.rexBlue : mark == .needsYou ? VaporTheme.warn : VaporTheme.inkMuted)
            .lineLimit(1)
            .layoutPriority(1)
    }

    private var since: UInt64 { (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs }

    @ViewBuilder
    private var chip: some View {
        if !task.project.isEmpty {
            VaporProjectChip(name: task.project, slot: store.marks.slot(for: task.project))
        }
    }

    @ViewBuilder
    private var modelView: some View {
        HStack(spacing: 4) {
            VaporProviderIcon(provider: task.provider, size: 10, tint: VaporTheme.providerColor(task.provider))
            if let modelLabel, !modelLabel.isEmpty {
                Text(modelLabel)
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    private func lineText(_ display: SessionDisplay, lines: Int) -> some View {
        let small = density == .compact || density == .list
        let shownState = display.progress ?? (small ? nil : SessionMarkView.spokenState(mark))
        if small, let result = lastResult(display) {
            SessionSummaryNote(note: result, lines: 1)
        } else if let line = display.status, !line.isEmpty, line != shownState {
            let ink = mark == .needsYou ? VaporTheme.ink.opacity(0.88) : (mark == .failed ? VaporTheme.err.opacity(0.9) : VaporTheme.inkMuted)
            display.rowText(line, task: task, ink: ink)
                .foregroundStyle(ink)
                .lineLimit(lines)
                .truncationMode(.tail)
                .lineSpacing(1.5)
                .modifier(SummaryShimmer(active: display.showingPreview))
                .id(display.showingPreview ? identity : nil)
                .privacySensitive()
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if small {
            modelView
        }
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill = isSelected ? VaporTheme.tabActiveBg : (isHovering ? VaporTheme.rowHover : VaporTheme.calloutBg)
        let tint = density == .list ? nil : topic.flatMap { EntityAvatar.topicTint($0.id) }
            ?? VaporProjectChip.tint(slot: store.marks.slot(for: task.project), scheme: scheme, contrast: contrast)
        shape.fill(mark == .needsYou ? VaporTheme.warn.opacity(isSelected ? 0.20 : 0.10) : fill)
            .overlay {
                if let tint, mark != .needsYou {
                    shape.fill(tint.opacity(isSelected ? 0.20 : density.isTile ? 0.10 : 0.045))
                }
            }
            .overlay {
                if mark == .needsYou || topic == nil {
                    shape.strokeBorder(mark == .needsYou ? VaporTheme.warn : VaporTheme.ruleSubtle,
                                       lineWidth: mark == .needsYou ? 2 : 0.5)
                }
                if let topic {
                    SessionTopicOutline(topic: topic.id, controller: model.sessionMap, inset: mark == .needsYou ? 2 : 0)
                }
            }
            .overlay {
                if isSelected {
                    shape.inset(by: (mark == .needsYou ? 3 : 0) + (topic == nil ? 0 : 2))
                        .strokeBorder(VaporTheme.selectionRing, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder
    private func hoverActions(title: String) -> some View {
        if showsHoverActions {
            Button {
                overlayCoordinator.keyboardContextMenuID = "main.session." + identity
            } label: {
                VaporGlyphIcon(glyph: .ellipsis, size: 16)
                    .foregroundStyle(VaporTheme.ink)
                    .frame(width: 28, height: 28)
                    .background(RoundedRectangle(cornerRadius: 6).fill(VaporTheme.fieldBg))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .vaporActionHint("Session actions", id: "vapor.grid.hint." + identity, in: overlayCoordinator)
            .onHover { overActions = $0 }
            .accessibilityLabel("Actions for " + title)
            .accessibilityIdentifier("vapor.grid.cell.\(identity).menu")
            .padding(.top, 3)
            .padding(.trailing, 4)
        }
    }

    private func helpText(_ display: SessionDisplay) -> String {
        var lines = [display.title]
        if let progress = display.progress { lines.append(progress) }
        if let line = display.status, !line.isEmpty { lines.append(line) }
        if let extra = display.supplement { lines.append(extra.text) }
        if !task.project.isEmpty { lines.append(task.project) }
        if let topic { lines.append("Topic · \(topic.name)") }
        if !SessionActions.canOpenInRex(task) { lines.append("Running in a terminal outside Rex") }
        return lines.joined(separator: "\n")
    }

    private func accessibilityText(_ display: SessionDisplay) -> String {
        let state = display.progress ?? SessionMarkView.spokenState(mark)
        return [display.title, task.project.isEmpty ? nil : "project \(task.project)", state,
                display.status == state ? nil : display.status, display.supplement?.text, modelLabel,
                topic.map { "topic \($0.name)" }, store.marks.isPinned(task) ? "pinned" : nil]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

/// The actions VoiceOver offers on a cell: the same as its menu and keys.
/// spec[impl ui.grid.assistive]
struct SessionCellActions: ViewModifier {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel
    let section: GridSection

    let edges: GridMenu.Edges?
    let onTargetChange: (GridMenu.Target, GridMenu.Target) -> Void

    func body(content: Content) -> some View {
        content.accessibilityActions {
            ForEach(GridMenu.assistiveItems(task: task, store: store, model: model, section: section, edges: edges)) { item in
                Button(action: item.action) { Text(verbatim: item.title) }
            }
        }
        .onChange(of: GridMenu.Target(task: task), onTargetChange)
    }
}

/// A cell's context menu. In the archive the only action is Unarchive.
@MainActor
/// spec[impl session.grid.context-menu+2]
enum GridMenu {
    /// The section already knows its boundaries. Rebuilding the whole layout
    /// for each cell's accessibility actions would make drawing quadratic.
    struct Edges: Equatable {
        let first: String?
        let last: String?

        init(_ tasks: [TaskRecord]) {
            first = tasks.first?.hostIdentity
            last = tasks.last?.hostIdentity
        }

        private init(first: String?, last: String?) {
            self.first = first
            self.last = last
        }

        // Changing the first or last session only affects move actions for
        // the old and new endpoints. Other cards keep the same input.
        func forSession(_ key: String) -> Self {
            Self(first: first == key ? key : nil, last: last == key ? key : nil)
        }
    }

    /// A menu or assistive action can outlive the row that offered it.
    /// Ignore it if the session left the grid or attached elsewhere.
    struct Target: Equatable {
        let task: TaskRecord
        var control: TaskRowControl? { TaskRowControl.control(for: task) }

        func sameSession(as other: Self) -> Bool {
            task.hasSameArchiveBinding(as: other.task) && task.provider == other.task.provider &&
                SessionIdentity.same(task.accountId, other.task.accountId) &&
                SessionIdentity.same(task.project, other.task.project) &&
                SessionIdentity.Native(task) == SessionIdentity.Native(other.task)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sameSession(as: rhs) && lhs.control == rhs.control && SessionIdentity.same(lhs.task.prompt, rhs.task.prompt)
        }
    }

    struct MissionBinding {
        let key: MissionGridKey
        let scope: UUID
    }

    static func isCurrent(_ task: TaskRecord, store: PoolStore, model: MainWindowModel, mission: MissionBinding? = nil) -> Bool {
        if let mission {
            guard mission.scope == model.missionGrid.dragScope,
                  let manager = model.gridSections(store, rows: model.arrangement(store)).managers[mission.key],
                  Target(task: task) == Target(task: manager) else { return false }
        }
        let id = task.hostIdentity
        guard let row = model.drawn(store).first(where: { $0.hostIdentity == id }),
              !store.pendingDispatches.hides(row) else { return false }
        return Target(task: task) == Target(task: row)
    }

    static func drop(_ subjects: [String], on task: TaskRecord, store: PoolStore, model: MainWindowModel) -> Bool {
        guard !model.showsArchive, let subject = subjects.first,
              isCurrent(task, store: store, model: model),
              let dragged = store.state.filteredTasks.first(where: { $0.hostIdentity == subject }) else { return false }
        model.drop(dragged, on: task, store: store)
        return true
    }

    static func open(_ task: TaskRecord, store: PoolStore, model: MainWindowModel, reveal: Bool = false,
                     mission: MissionBinding? = nil) {
        guard isCurrent(task, store: store, model: model, mission: mission) else { return }
        model.request(.row(.session(task), fromMenu: false, reveal: reveal), store: store)
    }

    static func perform(_ control: TaskRowControl, task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        Task {
            guard control == TaskRowControl.control(for: task), isCurrent(task, store: store, model: model) else { return }
            switch control {
            case .close: await store.closeTask(task)
            case .stop: await store.stopTask(task)
            }
        }
    }

    static func focus(_ task: TaskRecord, store: PoolStore, model: MainWindowModel, mission: MissionBinding? = nil) {
        Task {
            guard isCurrent(task, store: store, model: model, mission: mission) else { return }
            await store.focusTask(task)
        }
    }

    static func withTerminalActions(_ menu: [VaporMenuItem], defaults: [VaporMenuItem]) -> [VaporMenuItem] {
        let missing = defaults.filter { item in
            (item.isDestructive || item.id.hasPrefix("open.")) && !menu.contains { $0.id == item.id }
        }
        return menu + missing
    }

    static func assistiveItems(task: TaskRecord, store: PoolStore, model: MainWindowModel,
                               section: GridSection, edges: Edges?) -> [VaporMenuItem] {
        let select = VaporMenuItem(id: "select.\(task.id)", title: "Open",
                                   action: { open(task, store: store, model: model, reveal: true) })
        return [select] + items(task: task, store: store, model: model, section: section, edges: edges)
    }

    // spec[impl session.grid.context-menu+2] spec[impl ui.grid.assistive]
    static func sessionActions(task: TaskRecord, store: PoolStore, model: MainWindowModel,
                               mission: MissionBinding?) -> [VaporMenuItem] {
        var items: [VaporMenuItem] = []
        if SessionActions.canOpenInRex(task) {
            items.append(VaporMenuItem(id: "open.\(task.id)", title: "Open in Rex", shortcut: VaporShortcut.openInRex,
                                       glyph: .external, isDividerBefore: mission != nil) {
                focus(task, store: store, model: model, mission: mission)
            })
        }
        if mission == nil {
            let pinned = store.marks.isPinned(task)
            items.append(VaporMenuItem(id: "pin.\(task.id)", title: pinned ? "Unpin" : "Pin", shortcut: VaporShortcut.pin, glyph: .pin) {
                guard isCurrent(task, store: store, model: model), store.marks.isPinned(task) == pinned else { return }
                model.togglePin(task, store: store)
            })
        }
        items.append(VaporMenuItem(id: "archive.\(task.id)", title: mission == nil ? "Archive" : "Archive session",
                                   shortcut: VaporShortcut.archive, glyph: .archive, isDividerBefore: mission != nil && items.isEmpty,
                                   accessibilityId: "vapor.grid.menu.archive") {
            guard isCurrent(task, store: store, model: model, mission: mission) else { return }
            model.archive(task, store: store)
        })
        return items
    }

    static func items(task: TaskRecord, store: PoolStore, model: MainWindowModel,
                      section: GridSection, edges: Edges? = nil) -> [VaporMenuItem] {
        func command(_ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            {
                guard isCurrent(task, store: store, model: model) else { return }
                action()
            }
        }

        if model.showsArchive {
            return [VaporMenuItem(id: "unarchive.\(task.id)", title: "Unarchive", glyph: .refresh,
                                  accessibilityId: "vapor.grid.menu.unarchive",
                                  action: command { model.unarchive(task, store: store) })]
        }
        var items = sessionActions(task: task, store: store, model: model, mission: nil)
        if section.isOrderedByPerson {
            let earlier = edges.map { $0.first != task.hostIdentity } ?? model.canStep(task, by: -1, store: store)
            let later = edges.map { $0.last != task.hostIdentity } ?? model.canStep(task, by: 1, store: store)
            // Move to Start is left out so the menu fits without scrolling; dragging
            // and the keyboard cover it.
            if earlier {
                items.append(VaporMenuItem(id: "earlier.\(task.id)", title: "Move earlier", shortcut: VaporShortcut.moveEarlier, glyph: .chevronLeft, isDividerBefore: true,
                                           action: command { model.step(task, by: -1, store: store) }))
            }
            if later {
                items.append(VaporMenuItem(id: "later.\(task.id)", title: "Move later", shortcut: VaporShortcut.moveLater, glyph: .chevronRight, isDividerBefore: !earlier,
                                           action: command { model.step(task, by: 1, store: store) }))
            }
        }
        if !task.prompt.isEmpty {
            let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
            items.append(VaporMenuItem(id: "copy.\(task.id)", title: "Copy prompt", glyph: .copy, isDividerBefore: true,
                                       action: command { handleSlotAction("session.copy_prompt") }))
        }
        if let control = TaskRowControl.control(for: task) {
            items.append(VaporMenuItem(id: control == .stop ? "stop.\(task.id)" : "close.\(task.id)",
                                       title: control == .stop ? "Stop" : "Close in Rex",
                                       glyph: control == .stop ? .stop : .close,
                                       isDestructive: true, isDividerBefore: true) {
                perform(control, task: task, store: store, model: model)
            })
        }
        return items
    }
}

/// Reserve the entire document without mounting an empty view for every
/// offscreen session. The summary and reveal preferences use the full grid.
private struct RecycledSessionRows: View {
    let ids: [String]
    let size: CGSize
    let model: MainWindowModel
    let columns: Int
    let window: SessionRenderWindow
    let overlay: VaporOverlayCoordinator
    let store: PoolStore
    let rows: MainWindowModel.GridArrangement
    let make: (String) -> SessionCell?
    @Environment(\.layoutDirection) private var direction
    @State private var band = SessionGridBand()
    @State private var drop = SessionBandDrop.Hover()
    @Environment(\.accessibilityEnabled) private var accessibility
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    private func document(keeping keys: Set<String>) -> SessionGridBand.Document {
        .init(ids: ids, columns: columns, size: size, gap: CGFloat(GridDensity.gap), keep: keys)
    }

    var body: some View {
        let full = accessibility || voiceOver || switchControl
        let index = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let grid = document(keeping: [])
        Color.clear
            .frame(width: grid.extent.width, height: grid.extent.height)
            .background {
                GeometryReader { geo in
                    let origin = geo.frame(in: .named("summaryDocument")).origin
                    // Keep the selected card and open menu mounted. Their
                    // identities do not affect the document or row positions.
                    let menu = overlay.keyboardContextMenuID ?? overlay.activeMenu?.id
                    let prefix = "main.session."
                    let context = menu.flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
                    let selected = model.pane == .sessions ? model.selection : nil
                    let keep = Set([selected, context].compactMap { $0 })
                    let selection = selected.flatMap { index[$0] }
                    let frame = selection.map { grid.rect($0, origin: geo.frame(in: .named("vaporSessionGrid")).origin) }
                    SessionDocumentFrames(grid: grid, index: index, origin: origin)
                        .equatable()
                        .preference(key: SelectedSessionFrameKey.self, value: frame ?? .zero)
                        .onChange(of: document(keeping: keep), initial: true) { _, document in
                            window.attach(band, document: document)
                        }
                }
            }
            .overlay(alignment: .topLeading) {
                MountedSessionRows(index: index, grid: grid, band: band, all: full, make: make)
            }
            .onDrop(of: [.utf8PlainText], delegate: SessionBandDrop(
                grid: grid, direction: direction, store: store, model: model, hover: drop
            ) { key in
                guard full || band.keyboard || band.positions.contains(where: { $0.key == key }) else { return nil }
                return rows[key]
            })
            .onDisappear {
                drop.exit()
                window.detach(band)
            }
    }
}

/// The document stays put as its clip moves. Keep the full map of row
/// frames until the order, layout, or document origin changes.
struct SessionDocumentFrames: View, Equatable {
    let grid: SessionGridBand.Document
    let index: [String: Int]
    let origin: CGPoint

    var body: some View {
#if DEBUG
        let _ = SessionGridMeasurement.active?.recordFrames(index.count)
#endif
        Color.clear.preference(key: SessionFrames.self, value: index.mapValues { grid.rect($0, origin: origin) })
    }
}

/// One destination for the mounted rows. SwiftUI can replace the delegate
/// when the grid changes, before AppKit sends its final update at release.
struct SessionBandDrop: DropDelegate {
    @MainActor final class Hover {
        fileprivate var entered = false
        fileprivate var binding: (task: TaskRecord, frame: CGRect)?

        func exit() {
            entered = false
            binding = nil
        }
    }

    private let grid: SessionGridBand.Document
    private let direction: LayoutDirection
    private let store: PoolStore
    private let model: MainWindowModel
    private let row: (String) -> TaskRecord?
    private let hover: Hover

    init(grid: SessionGridBand.Document, direction: LayoutDirection, store: PoolStore,
         model: MainWindowModel, hover: Hover, row: @escaping (String) -> TaskRecord?) {
        self.grid = grid
        self.direction = direction
        self.store = store
        self.model = model
        self.hover = hover
        self.row = row
    }

    // spec[impl session.grid.reorder]
    func target(at point: CGPoint) -> TaskRecord? {
        let cell = model.showsArchive ? nil : grid.cell(at: point, direction: direction)
        if let cell, let task = hover.binding?.task, cell.key == task.hostIdentity {
            // Follow the card to its new location without adopting a
            // different session that reused its host identity.
            hover.binding?.frame = cell.frame
            return task
        }
        // A refresh can slide another card under the pointer. Wait until
        // the drag leaves the last known cell before retargeting.
        if hover.binding?.frame.contains(point) == true { return nil }
        hover.binding = cell.flatMap { cell in row(cell.key).map { ($0, cell.frame) } }
        return hover.binding?.task
    }

    func dropEntered(info: DropInfo) {
        hover.entered = true
        hover.binding = nil
        _ = target(at: info.location)
    }

    func dropExited(info: DropInfo) { hover.exit() }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: hover.entered && target(at: info.location) != nil ? .copy : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { hover.exit() }
        guard hover.entered, let target = hover.binding?.task,
              grid.key(at: info.location, direction: direction) == target.hostIdentity,
              !model.showsArchive, row(target.hostIdentity) != nil, GridMenu.isCurrent(target, store: store, model: model),
              let provider = info.itemProviders(for: [.utf8PlainText]).first else { return false }
        _ = provider.loadTransferable(type: String.self) { [weak store, weak model] result in
            guard case let .success(subject) = result else { return }
            Task { @MainActor in
                guard let store, let model else { return }
                _ = GridMenu.drop([subject], on: target, store: store, model: model)
            }
        }
        return true
    }
}

/// The frame belongs to the grid. Only its contents observe the current
/// session. A headline edit cannot move its neighbors or resize the scroll
/// document, even when the text wraps differently.
private struct SessionCellFrame: View {
    let id: String
    let size: CGSize
    let make: (String) -> SessionCell?

    var body: some View {
        Color.clear
            .frame(width: size.width, height: size.height)
            .overlay {
                SessionCellContent(id: id, make: make)
            }
    }
}

private struct SessionCellContent: View {
    let id: String
    let make: (String) -> SessionCell?

    var body: some View {
        make(id)
    }
}

private struct MountedSessionRows: View {
    let index: [String: Int]
    let grid: SessionGridBand.Document
    let band: SessionGridBand
    let all: Bool
    let make: (String) -> SessionCell?
    var body: some View {
        ZStack(alignment: .topLeading) {
            // Keep assistive and keyboard traversal in document order.
            if all || band.keyboard {
#if DEBUG
                let _ = SessionGridMeasurement.active?.mountsAllRows = true
#endif
                ForEach(grid.ids, id: \.self) { key in
                    row(key)
                }
            } else {
                // Resolve geometry in small groups when a position changes
                // occupants. Every card still has its own document offset.
                ForEach(band.groups) { group in
                    ZStack(alignment: .topLeading) {
                        ForEach(group.positions) { position in
                            MountedSessionEntry(position: position, rows: self)
                        }
                    }
                    .geometryGroup()
                }
            }
        }
    }

    @ViewBuilder func row(_ key: String) -> some View {
#if DEBUG
        let _ = SessionGridMeasurement.active?.recordPlacement()
#endif
        if let position = index[key] {
            let origin = grid.rect(position, origin: .zero).origin
            SessionCellFrame(id: key, size: grid.size, make: make)
                .offset(x: origin.x, y: origin.y)
        }
    }
}

/// Only the position whose occupant changed observes its replacement.
private struct MountedSessionEntry: View {
    let position: SessionGridBand.Position
    let rows: MountedSessionRows
    var body: some View { rows.row(position.key) }
}
