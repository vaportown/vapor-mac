// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import SwiftUI
import VaporMacCore
import VaporUI

/// What the right-hand side (or active compact mode) of the main window shows.
enum MainPane: Equatable {
    case settings
    case pool
    case forum
    case sessions
    case mission(MissionGridKey)
    case newSession
}

enum MainSettingsSection: String, CaseIterable, Identifiable {
    case accounts
    case browser
    case extensions
    case general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accounts: return "Harnesses"
        case .browser: return "Browser"
        case .extensions: return "Extensions"
        case .general: return "General"
        }
    }
}

enum MainWindowMetrics {
    static let defaultSize = CGSize(width: 960, height: 620)
    /// Lowered to `360×520` so Narrow Mac (`< 620pt`) transitions seamlessly into the iOS `Compact` stack.
    static let minimumSize = CGSize(width: CGFloat(VaporSurfaceTokens.minimumWidthPoints), height: 520)
    /// Narrowest two-column `Regular` split size (`>= 620pt`) preserved for split-view invariants.
    static let regularNarrowSize = CGSize(width: 700, height: 440)
    /// Synthetic Compact Narrow-Mac (`== iPhone`) verification viewport.
    static let compactPreviewSize = CGSize(width: 390, height: 780)
    static let sidebarWidth = CGFloat(VaporSurfaceTokens.sidebarPoints)
    /// Text columns stop growing here so lines stay readable in a wide window.
    static let readableWidth: CGFloat = 640
    static let detailPadding: CGFloat = 24
}

/// The main window's own state: what is selected, what is being typed into the filter, and
/// what the right side shows. Session data stays in `PoolStore`.
@MainActor
@Observable
final class MainWindowModel {
    let missionGrid: MissionGrid
    private var selectedMissionMode: RelayConnectionMode?
    private var missionRefresh: UInt = 0
    var showsMissions = false
    var missionSeed: TaskRecord?
    var hasMissionInput = false
    var pendingNavigation: Navigation?
    var sessionsCovered: Bool {
        showsMissions || showsSessionHistory || showsSessionTable || pendingNavigation != nil
    }
    var showsSessionTable = false
    let tableSelectionPreparer = SessionTableSelectionPreparer()
    private(set) var sessionTableInstance = UUID()
    var savedTableSelection: Data?
    private(set) var sessionTableLayout: SessionTableLayout
    private(set) var canEditSessionTable: Bool
    var showsSessionHistory = false
    var pane: MainPane = .sessions {
        didSet {
            if case .mission = oldValue, pane != oldValue { refreshMissions() }
        }
    }
    var settingsSection: MainSettingsSection = .accounts
    /// When a grid is visible, the panel follows an arrow after 150 ms without
    /// movement. Clicks, Return and navigation within compact detail take effect at once.
    var selection: String? {
        didSet {
            guard selection != oldValue else { return }
            panelFocusRequest = nil
            if selection == nil {
                panelDelay?.cancel()
                panelSelection = nil
            } else {
                pendingSelection = nil
            }
        }
    }
    /// The queued or failed prompt the panel shows in place of a session (`PendingDispatch.id`).
    private(set) var pendingSelection: String? {
        didSet {
            if pendingSelection != oldValue { panelFocusRequest = nil }
        }
    }
    /// The grid column's width after the person dragged the divider; nil follows the
    /// window. A drag changes it many times a second: `keepGridWidth` stores it once the
    /// drag ends.
    var chosenGridWidth: Double?
    /// The session the panel shows.
    private(set) var panelSelection: String?
    /// A compact panel mounts after Return. Only the requested panel can take focus.
    enum PanelFocus: Equatable {
        case session(String)
        case pending(String)
    }
    var panelFocusRequest: PanelFocus?
    @ObservationIgnored private var panelDelay: Task<Void, Never>?
    /// The rest the arrow keys wait for before the panel follows (150 ms); tests inject it.
    @ObservationIgnored var panelWait: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(150)) }
    var filter = ""
    var filterFocusRequest = 0
    var isFilterFocused = false
    /// In `Compact` (`< 620pt`) single-column mode, tracks whether a session's detail view is pushed onto the root list.
    var compactShowsDetail = false

    /// Height of the strip that shares the title bar, and the room the window buttons
    /// take at its leading edge. Measured from the real window.
    var titlebarHeight: CGFloat = 38
    var windowButtonsInset: CGFloat = 78

    /// The grid shows archived sessions instead of the live ones.
    var showsArchive = false
    /// How many finished sessions Recent draws; "Show more" adds a page.
    var recentShown = SessionGrid.recentPage
    /// How many archived sessions the archive draws.
    var archiveShown = SessionGrid.recentPage
    /// Cell size, kept on this Mac.
    var density: GridDensity {
        didSet { layoutDefaults?.set(density.rawValue, forKey: Self.densityKey) }
    }
    /// Columns the grid drew last, so up and down move a row.
    var gridColumns = 1
    /// The window is narrower than the two-column layout: the grid is one column of rows
    /// and a session pushes over it.
    var compactLayout = false {
        didSet {
            // A resize can hide the grid in the middle of the panel delay.
            if compactLayout, !oldValue, compactShowsDetail, pane == .sessions { openPanelNow() }
        }
    }

    @ObservationIgnored private let layoutDefaults: UserDefaults?
    private static let densityKey = "vapor.grid.density"
    private static let tableColumnsKey = "vapor.sessions.table.columns"
    private static let gridWidthKey = "vapor.main.gridWidth"

    /// Read the one existing display preference without constructing the owner window or its store.
    static func scopedSessionsPresentation(defaults: UserDefaults?) -> ScopedSessionsLayoutSource {
        SessionTableLayout.scopedPresentation(defaults?.object(forKey: Self.tableColumnsKey))
    }

    /// `defaults == nil` (journeys) starts at the standard size and remembers nothing.
    init(defaults: UserDefaults? = .standard) {
        let directory = defaults.flatMap { _ in SessionMarksStore.appURL()?.deletingLastPathComponent().appendingPathComponent("MissionMarks", isDirectory: true) }
        missionGrid = MissionGrid(marksDirectory: directory)
        let layout = SessionTableLayout.load(defaults?.object(forKey: Self.tableColumnsKey))
        sessionTableLayout = layout ?? SessionTableLayout()
        canEditSessionTable = layout != nil
        layoutDefaults = defaults
        density = defaults?.string(forKey: Self.densityKey).flatMap(GridDensity.init(rawValue:)) ?? .standard
        chosenGridWidth = (defaults?.object(forKey: Self.gridWidthKey) as? NSNumber)?.doubleValue
    }

    struct TableEditReview: Equatable {
        let before: SessionTableLayout
        let after: SessionTableLayout
    }

    func forgetWindowTableSelections() {
        savedTableSelection = nil
        sessionTableInstance = UUID()
    }

    var currentTableLayout: SessionTableLayout? {
        guard canEditSessionTable else { return nil }
        if let layoutDefaults { return SessionTableLayout.load(layoutDefaults.object(forKey: Self.tableColumnsKey)) }
        return sessionTableLayout
    }

    func reviewTableEdit(_ proposal: SessionTableLayout.Proposal) -> TableEditReview? {
        // Separate windows can have different cached models but share the same defaults.
        if let defaults = layoutDefaults {
            guard let current = SessionTableLayout.load(defaults.object(forKey: Self.tableColumnsKey)) else {
                canEditSessionTable = false
                return nil
            }
            sessionTableLayout = current
            canEditSessionTable = true
        }
        guard canEditSessionTable else { return nil }
        return .init(before: sessionTableLayout, after: proposal.applying(to: sessionTableLayout))
    }

    func applyTableEdit(_ proposal: SessionTableLayout.Proposal, reviewed: TableEditReview) -> Bool {
        guard let current = reviewTableEdit(proposal), current == reviewed, current.before != current.after else { return false }
        saveSessionTableLayout(current.after)
        return canEditSessionTable && sessionTableLayout == current.after
    }

    func saveSessionTableLayout(_ layout: SessionTableLayout) {
        guard canEditSessionTable, let valid = layout.validated else { return }
        guard SessionTableLayout.load(layoutDefaults?.object(forKey: Self.tableColumnsKey)) != nil else {
            canEditSessionTable = false
            return
        }
        sessionTableLayout = valid
        if let saved = valid.savedPreference { layoutDefaults?.set(saved, forKey: Self.tableColumnsKey) }
        else { layoutDefaults?.removeObject(forKey: Self.tableColumnsKey) }
    }

    /// Set by a keyboard move so the grid scrolls the new selection into view once.
    var revealsSelection = false

    /// Sessions in list order, after the filter.
    func visibleGroups(_ store: PoolStore) -> TaskGroups {
        store.state.visibleSessionGroups(query: filter)
    }

    // The menu, grid, and search share one Rust presenter. Retain the grid's
    // arrangement across redraws and keyboard moves, with no summary text in
    // the key or result. Evaluate every input even on hits for Observation.
    struct GridInputs: Equatable {
        let revision: SessionListRevision
        let host: Data?
        let marksRevision: UUID
        let archived: Bool
        let query: Data
        let titleRevision: UUID?
    }

    /// Includes local chapter titles alongside matches from the session list.
    func layout(_ store: PoolStore) -> SessionGridLayout {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputs = GridInputs(revision: store.state.sessionListRevision, host: store.state.selectedHostId.map { Data($0.utf8) },
                                marksRevision: store.marks.revision, archived: showsArchive, query: Data(filter.utf8),
                                titleRevision: query.isEmpty ? nil : store.summaries.titleRevision)
        if let arrangement = store.sessionArrangement, arrangement.inputs == inputs { return arrangement.layout }
        let all = store.state.visibleSessionGroups(query: "")
        var open = all.needsYou + all.working + all.ready
        var ended = all.done
        if !query.isEmpty {
            let matched = Set(SessionBrowser.ordered(visibleGroups(store)).map(\.hostIdentity))
            open = SessionGrid.filter(open, query: query, matched: matched) { store.summaries.chapterTitle($0) }
            ended = SessionGrid.filter(ended, query: query, matched: matched) { store.summaries.chapterTitle($0) }
        }
        let layout = SessionGrid.arrange(open: open, ended: ended, lookup: store.marks.lookup, archived: showsArchive)
        store.sessionArrangement = (inputs, layout)
        return layout
    }

    func ordered(_ store: PoolStore) -> [TaskRecord] {
        drawn(store)
    }

    /// The cells on screen, in the order the keyboard walks them.
    func drawn(_ store: PoolStore) -> [TaskRecord] {
        SessionGrid.drawnOrder(layout(store), archived: showsArchive, recentShown: showsArchive ? archiveShown : recentShown)
    }

    func selectedTask(_ store: PoolStore) -> TaskRecord? {
        guard !sessionsCovered, let selection else { return nil }
        // Only the panel is visible here. Key equivalents can arrive while
        // the grid and the panel are settling on different rows.
        if compactLayout, compactShowsDetail { return panelTask(store) }
        return store.state.filteredTasks.first { $0.hostIdentity == selection }
    }

    /// The session the panel shows, if it is still in the list.
    func panelTask(_ store: PoolStore) -> TaskRecord? {
        guard let panelSelection else { return nil }
        return store.state.filteredTasks.first { $0.hostIdentity == panelSelection }
    }

    /// Stores the divider's place on this Mac, when a drag ends or a double click resets it.
    func keepGridWidth() {
        if let chosenGridWidth {
            layoutDefaults?.set(chosenGridWidth, forKey: Self.gridWidthKey)
        } else {
            layoutDefaults?.removeObject(forKey: Self.gridWidthKey)
        }
    }

    /// The queued and failed prompts the grid draws at the head of Sessions: none in the
    /// archive, and only the ones the filter text matches.
    func drawnPending(_ store: PoolStore) -> [PendingDispatch] {
        guard !showsArchive else { return [] }
        let pending = store.visiblePendingDispatches
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return pending }
        return pending.filter { $0.prompt.localizedCaseInsensitiveContains(query) }
    }

    /// Every cell on screen by row key, in the order the arrow keys walk them: sessions
    /// by `hostIdentity`, queued and failed prompts by row id.
    func walkOrder(_ store: PoolStore) -> [String] {
        SessionGrid.walkOrder(layout(store), archived: showsArchive, recentShown: showsArchive ? archiveShown : recentShown,
                              pending: drawnPending(store).map(\.id), hidden: store.pendingDispatches.hiddenTasks)
    }

    /// The queued or failed prompt the panel shows, while its row is listed.
    func panelPending(_ store: PoolStore) -> PendingDispatch? {
        guard let pendingSelection else { return nil }
        return store.visiblePendingDispatches.first { $0.id == pendingSelection }
    }

    /// Opens a queued or failed prompt in the panel: its full text, its state, and why it
    /// has no session.
    func selectPending(_ id: String, reveal: Bool = false, pushCompactDetail: Bool = false) {
        showsArchive = false
        revealsSelection = reveal
        selection = nil
        pendingSelection = id
        pane = .sessions
        if pushCompactDetail {
            compactShowsDetail = true
        }
    }

    func closePending() {
        guard pendingSelection != nil else { return }
        pendingSelection = nil
        compactShowsDetail = false
    }

    func selectMission(_ key: MissionGridKey) {
        panelDelay?.cancel()
        selection = nil
        pendingSelection = nil
        selectedMissionMode = missionGrid.scope?.mode
        pane = .mission(key)
        compactShowsDetail = true
    }

    func canShowMission(_ key: MissionGridKey, on source: MissionGridScope) -> Bool {
        selectedMissionMode == source.mode && source.includes(key.host)
    }

    func reconcileMission(on source: MissionGridScope) {
        guard case .mission(let key) = pane, !canShowMission(key, on: source) else { return }
        compactShowsDetail = false
        pane = .sessions
    }

    func refreshMissions() { missionRefresh &+= 1 }

    func missionGridRead(on scope: MissionGridScope) -> MissionGridRead {
        MissionGridRead(scope: scope, refresh: missionRefresh, workspaceOpen: showsMissions)
    }

    func readMissionGrid(_ request: MissionGridRead, allowed: Bool, read: @escaping MissionGrid.Read) async {
        reconcileMission(on: request.scope)
        guard allowed, !request.workspaceOpen else { return }
        await missionGrid.load(request.scope, read: read)
    }

    func gridHasMissions(_ store: PoolStore) -> Bool {
        missionGrid.scope == MissionGridScope(store) && !missionGrid.rows.isEmpty
    }

    /// A pending prompt has its own panel. In a narrow window, keep its list
    /// reachable even when the current filter hides the last match.
    func showsInitialComposer(_ store: PoolStore, compact: Bool) -> Bool {
        guard pane == .sessions, store.isConnected, store.state.filteredTasks.isEmpty,
              !gridHasMissions(store), panelPending(store) == nil else { return false }
        return !compact || store.visiblePendingDispatches.isEmpty
    }

    /// Opens the panel on the selected cell without waiting.
    func openPanelNow(focus: Bool = false) {
        panelDelay?.cancel()
        panelSelection = selection
        guard focus else { return }
        panelFocusRequest = selection.map(PanelFocus.session) ?? pendingSelection.map(PanelFocus.pending)
        if compactLayout, panelFocusRequest != nil { compactShowsDetail = true }
    }

    /// Closes the session panel when its session leaves the list or the filter hides it.
    /// The grid itself never moves a cell to follow a selection.
    func syncSelection(_ store: PoolStore) {
        if let pending = pendingSelection, panelPending(store) == nil {
            // The prompt got its session: the panel follows the row it turned into.
            if let task = store.state.filteredTasks.first(where: { store.pendingDispatches.rowKey(for: $0) == pending }) {
                select(task.hostIdentity, store: store, pushCompactDetail: compactShowsDetail)
            } else {
                closePending()
            }
        }
        guard let current = selection else { return }
        if !store.state.filteredTasks.contains(where: { $0.hostIdentity == current }) {
            selection = nil
        } else if !filter.isEmpty, !drawn(store).contains(where: { $0.hostIdentity == current }) {
            selection = nil
        }
    }

    func followDispatch(_ store: PoolStore) {
        guard pane == .newSession, store.canFollowDispatchedSession, let sent = store.lastDispatch,
              sent.connection == store.connectionMode.connectionKey,
              let task = store.state.filteredTasks.first(where: { $0.hostIdentity == sent.session }),
              store.pendingDispatches.rowKey(for: task) == sent.row else { return }
        filter = ""
        select(task.hostIdentity, store: store, pushCompactDetail: true)
    }

    /// Opens a session in the panel. An archived session switches the grid to the
    /// archive, and a finished one far down Recent opens enough pages to show it.
    func select(_ requestedId: String, store: PoolStore? = nil, reveal: Bool = false, pushCompactDetail: Bool = false) {
        let matches = store?.state.filteredTasks.filter { $0.id == requestedId || $0.hostIdentity == requestedId } ?? []
        let id = matches.count == 1 ? matches[0].hostIdentity : requestedId
        if let store, let task = matches.first(where: { $0.hostIdentity == id }) {
            let archived = store.marks.isArchived(task)
            if archived != showsArchive {
                showsArchive = archived
                filter = ""
            }
            let placed = layout(store)
            if !archived, let index = placed.recent.firstIndex(where: { $0.hostIdentity == id }), index >= recentShown {
                recentShown = (index / SessionGrid.recentPage + 1) * SessionGrid.recentPage
            }
            if archived, let index = placed.archived.firstIndex(where: { $0.hostIdentity == id }), index >= archiveShown {
                archiveShown = (index / SessionGrid.recentPage + 1) * SessionGrid.recentPage
            }
        }
        revealsSelection = reveal
        selection = id
        openPanelNow()
        pane = .sessions
        if pushCompactDetail {
            compactShowsDetail = true
        }
    }

    /// Up and down move by a row of cells, left and right by one. Queued and failed
    /// prompts are cells like any other: landing on one opens its panel.
    func moveSelection(by delta: Int, store: PoolStore, across: Bool = false) {
        let step = across ? delta : delta * max(1, gridColumns)
        let current = pendingSelection ?? selection
        guard let next = SessionBrowser.move(selection: current, by: step, among: walkOrder(store)), next != current else { return }
        if store.visiblePendingDispatches.contains(where: { $0.id == next }) {
            panelDelay?.cancel()
            selectPending(next, reveal: true)
            return
        }
        revealsSelection = true
        selection = next
        pane = .sessions
        // Compact detail is the only visible target for Open in Rex and Archive.
        if compactLayout && compactShowsDetail {
            openPanelNow()
            return
        }
        // A visible grid can move ahead of its panel while an arrow is held.
        panelDelay?.cancel()
        panelDelay = Task { @MainActor [weak self] in
            guard let wait = self?.panelWait else { return }
            await wait()
            guard let self, !Task.isCancelled, self.selection == next else { return }
            self.panelSelection = next
        }
    }

    // MARK: - Arranging cells

    /// Moves a cell to `index` of `section` (rules in `SessionGrid.move`).
    func move(_ task: TaskRecord, to section: GridSection, index: Int, store: PoolStore) {
        apply(SessionGrid.move(task.hostIdentity, to: section, index: index, layout: layout(store), marks: store.marks.marks), store)
    }

    /// Moves a cell `delta` places within its section (a row is `gridColumns` places).
    func step(_ task: TaskRecord, by delta: Int, store: PoolStore) {
        apply(SessionGrid.step(task.hostIdentity, by: delta, layout: layout(store), marks: store.marks.marks), store)
    }

    /// A dragged cell dropped on `target` takes its place.
    func drop(_ task: TaskRecord, on target: TaskRecord, store: PoolStore) {
        apply(SessionGrid.drop(task.hostIdentity, on: target.hostIdentity, layout: layout(store), marks: store.marks.marks), store)
    }

    func canStep(_ task: TaskRecord, by delta: Int, store: PoolStore) -> Bool {
        !showsArchive && SessionGrid.canStep(task.hostIdentity, by: delta, layout: layout(store))
    }

    /// Pin puts the cell at the end of Pinned; Unpin returns it to the end of Sessions,
    /// or to Recent when it has finished.
    func togglePin(_ task: TaskRecord, store: PoolStore) {
        let layout = layout(store)
        let change = store.marks.isPinned(task)
            ? SessionGrid.unpin(task.hostIdentity, layout: layout, marks: store.marks.marks)
            : SessionGrid.pin(task.hostIdentity, layout: layout, marks: store.marks.marks)
        apply(change, store)
    }

    private func apply(_ change: GridChange?, _ store: PoolStore) {
        guard !showsArchive, let change else { return }
        store.marks.apply(change, tasks: store.state.tasks)
    }

    func archive(_ task: TaskRecord, store: PoolStore) {
        store.archive(task) { [weak self] in
            guard let self else { return }
            if self.selection == task.hostIdentity { self.selection = nil }
        }
    }

    func unarchive(_ task: TaskRecord, store: PoolStore) {
        store.marks.unarchive(task)
        if selection == task.hostIdentity { selection = nil }
    }

    func toggleArchive() {
        compactShowsDetail = false
        showsArchive.toggle()
        pendingSelection = nil
        selection = nil
        pane = .sessions
    }

    /// Commands from the menu bar can arrive while a separate workspace
    /// covers the grid. Raising the window alone preserves the current page.
    struct Navigation {
        enum Destination {
            case session(String)
            case pane(MainPane)
            case filter
            case closeMissions
        }
        let id = UUID()
        let destination: Destination
        let origin: SessionHistoryScope
        let previousPane: MainPane
        let workspace: Bool
    }

    func navigate(pane: MainPane? = nil, selecting taskId: String? = nil, store: PoolStore) {
        if let taskId { request(.session(taskId), store: store) }
        else if let pane { request(.pane(pane), store: store) }
    }

    func request(_ destination: Navigation.Destination, store: PoolStore) {
        if hasMissionInput && (showsMissions || isMissionPane) {
            guard pendingNavigation == nil else { return }
            pendingNavigation = Navigation(destination: destination, origin: navigationScope(store),
                                           previousPane: pane, workspace: showsMissions)
            return
        }
        present(destination, store: store)
    }

    private var isMissionPane: Bool {
        if case .mission = pane { return true }
        return false
    }

    private func navigationScope(_ store: PoolStore) -> SessionHistoryScope {
        SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts)
    }

    func leaveMission(_ request: Navigation, store: PoolStore) {
        guard request.id == pendingNavigation?.id else { return }
        pendingNavigation = nil
        guard request.origin == navigationScope(store), request.workspace == showsMissions,
              request.previousPane == pane, showsMissions || isMissionPane else { return }
        present(request.destination, store: store)
    }

    private func uncoverSessions() {
        showsSessionTable = false
        showsSessionHistory = false
        showsMissions = false
        missionSeed = nil
        hasMissionInput = false
        pendingNavigation = nil
    }

    private func present(_ destination: Navigation.Destination, store: PoolStore) {
        let inWorkspace = showsMissions
        uncoverSessions()
        switch destination {
        case .session(let id):
            filter = ""
            if store.visiblePendingDispatches.contains(where: { $0.id == id }) {
                selectPending(id, pushCompactDetail: true)
            } else {
                select(id, store: store, reveal: true, pushCompactDetail: true)
            }
        case .pane(let pane):
            switch pane {
            case .mission(let key): selectMission(key)
            case .newSession: showNewSession(store: store)
            case .pool: showPool()
            case .forum: showForum()
            case .settings: showSettings()
            case .sessions:
                compactShowsDetail = false
                self.pane = .sessions
            }
        case .filter: focusFilter()
        case .closeMissions:
            if !inWorkspace {
                pane = .sessions
                compactShowsDetail = false
            }
        }
    }

    func showNewSession(store: PoolStore) {
        pendingSelection = nil
        compactShowsDetail = false
        pane = .newSession
        store.promptFocusRequest &+= 1
    }

    func showForum() {
        compactShowsDetail = false
        pane = .forum
    }

    func showPool() {
        compactShowsDetail = false
        pane = .pool
    }

    func showSettings(_ section: MainSettingsSection? = nil) {
        compactShowsDetail = false
        if let section {
            settingsSection = section
        }
        pane = .settings
    }

    /// The filter belongs to the session list, so asking for it from another pane goes
    /// back to the list, where its arrows and Return work.
    func focusFilter() {
        uncoverSessions()
        compactShowsDetail = false
        pane = .sessions
        filterFocusRequest &+= 1
    }

    /// Escape leaves the innermost panel first, then the filter and archive.
    /// A side pane goes first: leaving New session or Settings should not also clear a
    /// filter typed earlier.
    /// Returns false when there was nothing to back out of.
    func handleEscape() -> Bool {
        if compactShowsDetail {
            compactShowsDetail = false
            if case .mission = pane { pane = .sessions }
            selection = nil
            pendingSelection = nil
            return true
        }
        if pane != .sessions {
            pane = .sessions
            return true
        }
        if selection != nil {
            selection = nil
            return true
        }
        if pendingSelection != nil {
            pendingSelection = nil
            return true
        }
        if !filter.isEmpty {
            filter = ""
            return true
        }
        if showsArchive {
            showsArchive = false
            return true
        }
        return false
    }
}
