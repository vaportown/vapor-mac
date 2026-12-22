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
    case apps
    case sessions
    case mission(MissionGridKey)
    case newSession
}

enum MainSettingsSection: String, CaseIterable, Identifiable {
    case accounts
    case tools
    case intelligence
    case general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .accounts: return "Logins"
        case .tools: return "Tools"
        case .intelligence: return "Intelligence"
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

enum WorkspaceWait: Equatable {
    case hosts, sessions, projects

    func completes(on change: SurfaceFrame.Change) -> Bool {
        switch (self, change) {
        case (.hosts, .hosts), (.sessions, .tasks), (.projects, .projects), (_, .rejected), (_, .ignored): true
        default: false
        }
    }
}

/// The main window's own state: what is selected, what is being typed into the filter, and
/// what the right side shows. Session data stays in `PoolStore`.
@MainActor
@Observable
final class MainWindowModel {
    /// Exercise the complete session record in the same synthetic window as
    /// the new renderer. Live stores always follow normal UI routing.
    @ObservationIgnored private(set) var compatibilityFixture = false

    /// The synthetic window can observe the reader before its first host read.
    @ObservationIgnored var observeReaderMount: ((SessionReaderDriver, String) -> Void)?
    /// Only the display test supplies a clock. Layout can also run off the main thread.
    @ObservationIgnored var observeReaderLayout: (@Sendable (String) -> Void)?

    func useCompatibilityFixture(_ store: PoolStore) {
        precondition(!store.allowConnections)
        compatibilityFixture = true
    }

    var apps = NativeAppsModel()
    @ObservationIgnored weak var chapterAccess: SharedChapterAccess?
    // A fast switch away and back can finish before SwiftUI draws a frame.
    private(set) var forumImageVisit: UInt64 = 0
    let missionGrid: MissionGrid
    let sessionMissions = SessionMissions()
    private var selectedMissionMode: RelayConnectionMode?
    private var missionRefresh: UInt = 0
    var showsMissions = false {
        didSet {
            if showsMissions != oldValue { forumImageVisit &+= 1 }
            if showsMissions { chapterAccess?.revoke(); sessionMissions.close() }
            else { missionAnswer = nil }
        }
    }
    private(set) var missionAnswer: MissionAnswerReview?
    var hasMissionInput = false
    var fieldDrafts = Set<UUID>() {
        didSet {
            guard oldValue != fieldDrafts else { return }
            pendingNavigation = nil
            if oldValue.isEmpty, !fieldDrafts.isEmpty {
                // A delayed keyboard selection must not replace a newly edited passage.
                panelDelay?.cancel()
                if !showsMissions, pane == .sessions { selection = panelSelection }
            }
        }
    }
    var pendingNavigation: Navigation? {
        didSet {
            if pendingNavigation != nil {
                forumImageVisit &+= 1
                chapterAccess?.revoke()
                sessionMissions.close()
            }
        }
    }

    /// SwiftUI can combine a complete wake and refresh into one frame. Give the
    /// editor using the stopped connection one interruption before reattaching.
    private var displayedConnection: UInt64?
    func workspaceConnected(_ store: PoolStore) -> Bool {
        store.isConnected && (displayedConnection == nil || displayedConnection == store.connectionGeneration)
    }

    func workspaceWait(_ store: PoolStore, restoringField: Bool) -> WorkspaceWait? {
        guard store.isConnected, !store.gridPresentation.subscriptionRequired else { return nil }
        let mission = showsMissions || isMissionPane
        if (mission || restoringField || store.wakeHosts != nil) && !store.canReadMissions { return .hosts }
        if !mission && store.wakeHosts != nil && !store.sessionsCurrent { return .sessions }
        if restoringField && !store.projectsCurrent { return .projects }
        return nil
    }

    func didDisplayConnection(_ store: PoolStore) {
        displayedConnection = store.connectionGeneration
        if pendingNavigation?.connectionGeneration != displayedConnection { pendingNavigation = nil }
    }

    var sessionsCovered: Bool {
        showsMissions || pendingNavigation != nil
    }
    enum PromptLayout: Equatable {
        case grid
        case expanded
        case reading(returnToExpanded: Bool)

        var togglingHistory: Self {
            switch self {
            case .grid: .reading(returnToExpanded: false)
            case .expanded: .reading(returnToExpanded: true)
            case .reading(let expanded): expanded ? .expanded : .grid
            }
        }
    }

    var forumBack: VaporForumBack?
    var promptLayout: PromptLayout = .grid
    var pane: MainPane = .sessions {
        didSet {
            if pane != oldValue { forumImageVisit &+= 1 }
            if oldValue == .settings && pane != .settings { generalSettingsVisit &+= 1 }
            if pane != .forum { forumBack = nil }
            if pane != .sessions {
                missionCursor = nil
                sessionMissions.close()
                chapterAccess?.revoke()
                filterFocusRequest = nil
            }
            if oldValue != pane { promptLayout = .grid; sizing = nil }
            if case .mission = oldValue, pane != oldValue { refreshMissions() }
        }
    }
    // General can disappear and return before SwiftUI draws another frame.
    private(set) var generalSettingsVisit: UInt64 = 0
    var settingsSection: MainSettingsSection = .accounts {
        didSet {
            if oldValue == .general && settingsSection != .general { generalSettingsVisit &+= 1 }
        }
    }
    // A card reads only its own highlight. Observing selection here would
    // rebuild the inputs for every mounted card on each arrow press.
    subscript(highlighted id: String) -> Bool {
        access(keyPath: \.[highlighted: id])
        return currentSelection == id
    }

    private func changingHighlight(_ id: String?, _ apply: () -> Void) {
        guard let id else { return apply() }
        withMutation(keyPath: \.[highlighted: id], apply)
    }

    /// When a grid is visible, the panel follows an arrow after 150 ms without
    /// movement. Clicks, Return and navigation within compact detail take effect at once.
    var selection: String? {
        get {
            access(keyPath: \.selection)
            return currentSelection
        }
        set {
            if SessionIdentity.same(currentSelection, newValue) {
                if newValue != nil { missionCursor = nil }
                return
            }
            withMutation(keyPath: \.selection) {
                changingHighlight(currentSelection) {
                    changingHighlight(newValue) { currentSelection = newValue }
                }
            }
        }
    }

    @ObservationIgnored private var currentSelection: String? {
        didSet {
            if currentSelection != nil { missionCursor = nil }
            forumImageVisit &+= 1
            sessionMissions.close()
            chapterAccess?.revoke()
            preferredColumn = nil
            panelFocusRequest = nil
            if currentSelection == nil {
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
            if pendingSelection != nil { missionCursor = nil }
            if pendingSelection != oldValue {
                preferredColumn = nil
                panelFocusRequest = nil
            }
        }
    }
    /// The grid column's width after the person dragged the divider; nil follows the
    /// window. A drag changes it many times a second: `keepGridWidth` stores it once the
    /// drag ends.
    var chosenGridWidth: Double?
    let panelSizes: PanelSizes
    private var sizing: (key: PanelSizes.Key?, width: Double?, start: Double)?
    /// The session the panel shows.
    private(set) var panelSelection: String? {
        didSet { if oldValue != panelSelection { sizing = nil } }
    }
    /// A compact panel mounts after Return. Only the requested panel can take focus.
    enum PanelFocus: Equatable {
        case session(String)
        case pending(String)
    }
    var panelFocusRequest: PanelFocus?
    @ObservationIgnored private var panelDelay: Task<Void, Never>?
    /// The rest the arrow keys wait for before the panel follows (150 ms); tests inject it.
    @ObservationIgnored var panelWait: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(150)) }
    var filter = "" {
        didSet { if !SessionIdentity.same(filter, oldValue) { missionCursor = nil } }
    }
    private(set) var filterFocusRequest: UUID?
    var isFilterFocused = false
    /// In `Compact` (`< 620pt`) single-column mode, tracks whether a session's detail view is pushed onto the root list.
    var compactShowsDetail = false {
        didSet { if !compactShowsDetail && oldValue { forumImageVisit &+= 1 } }
    }

    /// Height of the strip that shares the title bar, and the room the window buttons
    /// take at its leading edge. Measured from the real window.
    var titlebarHeight: CGFloat = 38
    var windowButtonsInset: CGFloat = 78

    /// The grid shows archived sessions instead of the live ones.
    var showsArchive = false {
        didSet { if oldValue != showsArchive { missionCursor = nil } }
    }
    /// Number of finished sessions revealed by scrolling or keyboard navigation.
    var recentShown = SessionGrid.recentPage
    /// How many archived sessions the archive draws.
    var archiveShown = SessionGrid.recentPage
    let sessionMap = SessionMapController()
    /// An explicit zoom level persists. Fitting a window never writes a preference.
    private(set) var chosenDensity: GridDensity? {
        didSet { layoutDefaults?.set(chosenDensity?.rawValue, forKey: Self.densityKey) }
    }
    var fittedDensity: GridDensity = .standard
    var density: GridDensity {
        get { chosenDensity ?? fittedDensity }
        set { chooseDensity(newValue) }
    }

    func chooseDensity(_ size: GridDensity?) {
        chosenDensity = size
        if selection != nil || missionCursor != nil { revealsSelection = true }
    }

    /// Keep the last width breakpoint for keyboard and trackpad actions.
    /// Resizing a split pane never overwrites the person's preferred size.
    var gridZoomLimit: GridDensity = .large

    func displayedDensity(_ requested: GridDensity, limit: GridDensity) -> GridDensity {
        if limit == .list || compactLayout && (!requested.isTile || showsArchive) { return .list }
        if requested == .large { return limit }
        return showsArchive && requested.isTile ? .compact : requested
    }

    var zoomDensity: GridDensity { displayedDensity(density, limit: gridZoomLimit) }

    func zoomTarget(_ delta: Int) -> GridDensity {
        let size = zoomDensity.stepped(delta, narrow: compactLayout, archived: showsArchive)
        return displayedDensity(size, limit: gridZoomLimit)
    }

    func zoom(_ delta: Int) {
        let target = zoomTarget(delta)
        guard target != zoomDensity else { return }
        chooseDensity(target)
    }

    func chooseOrder(_ order: SessionMap.Order) {
        chooseGrouping(order == .latest ? .latest : .projects)
    }

    func chooseGrouping(_ choice: SessionMapController.Choice) {
        guard sessionMap.choice != choice else {
            if choice == .topics { sessionMap.retryIfUnavailable() }
            return
        }
        preferredColumn = nil
        if choice == .projects { sessionMap.clear() }
        sessionMap.choice = choice
        if selection != nil || missionCursor != nil { revealsSelection = true }
    }
    /// Columns the grid drew last, so up and down move a row.
    var gridColumns = 1 {
        didSet { if oldValue != gridColumns { preferredColumn = nil } }
    }
    var missionColumns = 1 {
        didSet { if oldValue != missionColumns { preferredColumn = nil } }
    }
    // Remember an overshoot only for the short row that borrowed a column.
    // A live update can move the selection without changing its identity.
    @ObservationIgnored private var preferredColumn: (target: Int, row: [GridStop])?
    @ObservationIgnored private var currentMissionCursor: MissionGridCursor?

    private(set) var missionCursor: MissionGridCursor? {
        get {
            access(keyPath: \.missionCursor)
            return currentMissionCursor
        }
        set {
            guard currentMissionCursor != newValue else { return }
            withMutation(keyPath: \.missionCursor) {
                changingMissionHighlight(currentMissionCursor?.key) {
                    changingMissionHighlight(newValue?.key) { currentMissionCursor = newValue }
                }
            }
            preferredColumn = nil
            panelFocusRequest = nil
        }
    }

    // A manager follows its session. A standalone Mission must keep a
    // separate highlight even when a session has the same identifier.
    func highlightsMission(_ key: MissionGridKey, manager: TaskRecord?, store: PoolStore) -> Bool {
        if let manager { return pane == .sessions && self[highlighted: manager.hostIdentity] }
        return self[highlightedMission: key] && focusedMission(store) == key
    }

    private subscript(highlightedMission key: MissionGridKey) -> Bool {
        access(keyPath: \.[highlightedMission: key])
        return currentMissionCursor?.key == key
    }

    private func changingMissionHighlight(_ key: MissionGridKey?, _ apply: () -> Void) {
        guard let key else { return apply() }
        withMutation(keyPath: \.[highlightedMission: key], apply)
    }
    @ObservationIgnored var onGridPress: (() -> Void)?
    /// On a narrow window the reader replaces the grid while a session is open.
    var compactLayout = false {
        didSet {
            // A resize can hide the grid in the middle of the panel delay.
            if compactLayout, !oldValue, pane == .sessions, !fieldDrafts.isEmpty { compactShowsDetail = true }
            if compactLayout, !oldValue, compactShowsDetail, pane == .sessions { openPanelNow() }
        }
    }

    var keepsDetailAtCompactWidth: Bool {
        isMissionPane || (pane == .sessions && panelSelection != nil &&
            (compactShowsDetail || (!compactLayout && !fieldDrafts.isEmpty)))
    }

    /// The prompt and grid share a column. Narrow windows replace that column
    /// only when the person chooses a detail, never when the first row arrives.
    func showsPanel(compact: Bool, store: PoolStore) -> Bool {
        switch pane {
        case .newSession: return false
        case .sessions:
            if compact { return compactShowsDetail || keepsDetailAtCompactWidth }
            return panelSelection != nil || panelPending(store) != nil
        case .forum, .apps, .pool, .settings, .mission: return true
        }
    }

    /// In a split window another pane can be selected beside the grid.
    /// In a narrow window that same pane can replace the grid entirely.
    func canPageSessionGrid(_ store: PoolStore) -> Bool {
        !sessionsCovered && (!compactLayout || !showsPanel(compact: true, store: store))
    }

    @ObservationIgnored private let layoutDefaults: UserDefaults?
    private static let densityKey = "vapor.grid.density"
    private static let gridWidthKey = "vapor.main.gridWidth"

    /// Offscreen journeys pass nil so they always start with automatic sizing.
    init(defaults: UserDefaults? = .standard) {
        let directory = defaults.flatMap { _ in SessionMarksStore.appURL()?.deletingLastPathComponent().appendingPathComponent("MissionMarks", isDirectory: true) }
        missionGrid = MissionGrid(marksDirectory: directory)
        layoutDefaults = defaults
        panelSizes = PanelSizes(defaults: defaults)
        chosenDensity = defaults?.string(forKey: Self.densityKey).flatMap(GridDensity.init(rawValue:))
        chosenGridWidth = (defaults?.object(forKey: Self.gridWidthKey) as? NSNumber)?.doubleValue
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
        let order: SessionMap.Order
        let host: Data?
        let marksRevision: UUID
        let archived: Bool
        let query: Data
        let titleRevision: UUID?
    }

    /// A stable scroll document and one observation per session. The presenter
    /// replaces the document for structural changes. While the order stays
    /// fixed, the grid reads a record only when it draws that cell.
    @MainActor @Observable
    final class GridArrangement {
        @ObservationIgnored private(set) var inputs: GridInputs
        @ObservationIgnored private(set) var layout: SessionGridLayout
        let openCount: Int
        let unplaced: Set<String>
        let groupsBySubject: Bool
        private(set) var activityRevision = 0
        @ObservationIgnored private var latest: (map: SessionMap, indices: [Int])?
        @ObservationIgnored private var scrollingLatest = false
        @ObservationIgnored private var latestChanged = false
        private(set) var bindingRevision = 0
        @ObservationIgnored var hasMapRequest = false
        private(set) var requests: Set<String>
        private let positions: [String: (section: GridSection, offset: Int)]
        @ObservationIgnored private var drawn: [String: TaskRecord] = [:]
        @ObservationIgnored private var activityPaint: [String: ContinuousClock.Instant] = [:]
        @ObservationIgnored private var pendingActivity: Set<String> = []
        @ObservationIgnored private var activityWake: Task<Void, Never>?

        // A Mission manager owns a separate cell. A search narrows the map
        // without changing the membership on which it was computed.
        func movableCount(in sessions: [TaskRecord]) -> Int {
            guard inputs.query.isEmpty, sessions.count != layout.sessions.count else { return unplaced.count }
            return sessions.lazy.filter { self.unplaced.contains($0.hostIdentity) }.count
        }

        // A held arrow key must not sort thousands of records for each step.
        var latestOrder: SessionMap {
            _ = activityRevision
            if let latest { return latest.map }
            let rows = layout.sessions
            let indices = rows.indices.filter { unplaced.contains(rows[$0].hostIdentity) }
                .sorted { SessionMap.precedesInLatest(rows[$0], rows[$1]) }
            let map = SessionMap(order: indices.map { rows[$0].hostIdentity })
            latest = (map, indices)
            return map
        }

        // Hold just the permutation during a live scroll. Each slot still
        // reads the current record, including a new question or failure.
        func setScrollingLatest(_ scrolling: Bool) {
            scrollingLatest = scrolling
            guard !scrolling, latestChanged else { return }
            latestChanged = false
            invalidateIfReordered()
        }

        // refresh preserves base positions. The newest row getting another
        // message rarely changes rank. Keep the existing document in that case.
        private func invalidateIfReordered() {
            guard let indices = latest?.indices else { return }
            let rows = layout.sessions
            for (left, right) in zip(indices, indices.dropFirst()) {
                if SessionMap.precedesInLatest(rows[right], rows[left]) {
                    latest = nil
                    activityRevision &+= 1
                    return
                }
            }
        }

        init(inputs: GridInputs, layout: SessionGridLayout, openCount: Int, unplaced: Set<String>, groupsBySubject: Bool) {
            self.inputs = inputs
            self.layout = layout
            self.openCount = openCount
            self.unplaced = unplaced
            self.groupsBySubject = groupsBySubject
            requests = Set(layout.sessions.lazy.filter(\.needsYou).map(\.hostIdentity))
            var positions: [String: (GridSection, Int)] = [:]
            for section in GridSection.allCases {
                for (offset, row) in layout.tasks(in: section).enumerated() {
                    positions[row.hostIdentity] = (section, offset)
                }
            }
            self.positions = positions
        }

        subscript(_ id: String) -> TaskRecord? {
            guard let position = positions[id] else { return nil }
            access(keyPath: \.[id])
            if let row = drawn[id] { return row }
            let row = layout.tasks(in: position.section)[position.offset]
            drawn[id] = row
            return row
        }

        // A query also depends on rows outside the results. Keep just the
        // current bounded input, so an edit to a hidden row can add it back.
        @ObservationIgnored private var searchRows: [String: TaskRecord]?
        @ObservationIgnored private var stableSearchCount: Int?

        // Sessions on another Mac or on the other side of the Archive
        // can move in the activity feed. Their identities also determine
        // which older sessions are already present in the grid.
        @ObservationIgnored private var hiddenRows: [String: TaskRecord]? = [:]

        func updateHiddenRows(_ tasks: [TaskRecord]) -> Bool {
            guard tasks.count <= SessionGridLayout.retainedRowLimit else { return false }
            if inputs.titleRevision != nil {
                return tasks.count == positions.count || stableSearchCount == tasks.count
            }
            if tasks.count == positions.count {
                if hiddenRows?.isEmpty == true { return true }
                hiddenRows = [:]
                return false
            }
            var next: [String: TaskRecord] = [:]
            var unchanged = true
            for task in tasks {
                let key = task.hostIdentity
                guard positions[key] == nil else { continue }
                guard next[key] == nil else {
                    hiddenRows = nil
                    return false
                }
                next[key] = task
                guard unchanged, let old = hiddenRows?[key] else {
                    unchanged = false
                    continue
                }
                // With a Mac selected, a local row without a host ID can
                // still own a visible Mission. Observe all of its fields.
                if inputs.host != nil && (old.hostId == nil || task.hostId == nil) {
                    unchanged = old.sameSurfaceRecord(as: task)
                } else {
                    unchanged = old.hasSameArchiveBinding(as: task)
                        && SessionIdentity.same(old.hostId, task.hostId)
                        && SessionIdentity.same(old.project, task.project)
                }
            }
            guard next.count + positions.count == tasks.count else {
                hiddenRows = nil
                return false
            }
            defer { hiddenRows = next }
            return unchanged && next.count == hiddenRows?.count
        }

        func rememberSearch(_ tasks: [TaskRecord]) {
            guard !tasks.isEmpty, tasks.count <= SessionGridLayout.retainedRowLimit else { return }
            let rows = Dictionary(tasks.map { ($0.hostIdentity, $0) }, uniquingKeysWith: { first, _ in first })
            if rows.count == tasks.count { searchRows = rows }
        }

        /// The SDK matches each session independently. Ask it about just the
        /// edited records, then apply the same local chapter rule as a new
        /// search. A change of membership goes through the full presenter.
        func refreshingSearch(_ tasks: [TaskRecord], lookup: SessionMarks.Lookup,
                              summaries: SessionSummaryCache) -> SessionGridLayout? {
            guard let searchRows, searchRows.count == tasks.count,
                  inputs.titleRevision == summaries.titleRevision else { return nil }
            var next: [String: TaskRecord] = [:]
            next.reserveCapacity(tasks.count)
            var changed: [TaskRecord] = []
            var shown: [TaskRecord] = []
            var hiddenChanged = false
            for task in tasks {
                let key = task.hostIdentity
                guard let old = searchRows[key], next[key] == nil else { return nil }
                next[key] = task
                let visible = positions[key] != nil
                if visible { shown.append(task) }
                if !task.sameSurfaceRecord(as: old) {
                    // A hidden row can still affect sizing and grouping.
                    guard old.canRefreshSubject(with: task, groupsBySubject: groupsBySubject),
                          old.state.isActive == task.state.isActive else { return nil }
                    changed.append(task)
                    hiddenChanged = hiddenChanged || !visible
                }
            }
            if !changed.isEmpty {
                let query = String(decoding: inputs.query, as: UTF8.self)
                let groups = VaporAppCoreBridge.shared.sessionGroups(changed, query: query)
                let matched = Set(SessionBrowser.ordered(groups).map(\.hostIdentity))
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = SessionGrid.filter(changed, query: trimmed, matched: matched) { summaries.chapterTitle($0) }
                let keys = Set(matches.map(\.hostIdentity))
                for task in changed {
                    let key = task.hostIdentity
                    let matches = keys.contains(key) && !lookup.isArchived(task)
                    guard matches == (positions[key] != nil) else { return nil }
                }
            }
            guard let refreshed = shown.isEmpty ? layout : refreshingActivity(shown, lookup: lookup) else { return nil }
            self.searchRows = next
            // Hidden sessions can still own a visible Mission outside the filter.
            stableSearchCount = hiddenChanged ? nil : tasks.count
            return refreshed
        }

        // The position index already proves uniqueness. When every task is
        // open and in grid order, keep the incoming array instead of indexing
        // and copying the same records. A moved row uses the normal join.
        func refreshingActivity(_ tasks: [TaskRecord], lookup: SessionMarks.Lookup) -> SessionGridLayout? {
            if !tasks.isEmpty, tasks.count <= SessionGridLayout.retainedRowLimit,
               layout.pinned.isEmpty, layout.recent.isEmpty, layout.archived.isEmpty,
               tasks.count == positions.count, tasks.count == layout.sessions.count,
               layout.sessions.elementsEqual(tasks, by: { old, next in
                   old.canRefreshSubject(with: next, groupsBySubject: groupsBySubject) && old.state.isActive && next.state.isActive
                       && SessionIdentity.same(old.id, next.id) && SessionIdentity.same(old.hostId, next.hostId)
               }) {
                return SessionGridLayout(sessions: tasks)
            }
            return layout.refreshingActivity(tasks, lookup: lookup, groupsBySubject: groupsBySubject,
                                             showingArchive: inputs.archived)
        }

        // spec[impl session.grid.stable-order]
        // The reducer proved that exactly this host and task changed. Keep
        // search, archive changes, and section moves on the full join.
        func replaceOpenSession(_ task: TaskRecord, inputs: GridInputs) -> TaskRecord? {
            guard inputs.titleRevision == nil, !inputs.archived, task.state.isActive,
                  positions.count == openCount + layout.recent.count,
                  let position = positions[task.hostIdentity], position.section == .sessions else { return nil }
            let old = layout.sessions[position.offset]
            guard old.state.isActive, SessionIdentity.same(old.id, task.id), SessionIdentity.same(old.hostId, task.hostId),
                  old.canRefreshSubject(with: task, groupsBySubject: groupsBySubject) else { return nil }
            var next = layout
            next.sessions[position.offset] = task
            refresh(inputs: inputs, layout: next, only: position.offset)
            return old
        }

        // refreshingActivity proved membership and order. Compare only
        // rows a cell has requested. An offscreen change withdraws the
        // snapshot until the row next comes into view.
        func refresh(inputs: GridInputs, layout: SessionGridLayout, at now: ContinuousClock.Instant = .now, only: Int? = nil) {
            self.inputs = inputs
            let previous = self.layout.sessions
            let next = layout.sessions
            // Observe public timestamps only in Latest. A new conversation
            // can take over a wrapper without moving that row or its neighbors.
            var activity = false, attention = false, binding = false
            let canEmbed = hasMapRequest || (3...SessionMap.embeddingLimit).contains(unplaced.count)
            let indices = only.map { $0..<($0 + 1) } ?? previous.indices
            for i in indices {
                if previous[i].updatedAtSecs != next[i].updatedAtSecs { activity = true }
                if previous[i].needsYou != next[i].needsYou { attention = true }
                if canEmbed, !binding,
                   previous[i].provider != next[i].provider || previous[i].pid != next[i].pid
                    || !SessionIdentity.same(previous[i].accountId, next[i].accountId)
                    || !SessionIdentity.same(previous[i].sessionId, next[i].sessionId)
                    || SessionIdentity.Native(previous[i]) != SessionIdentity.Native(next[i]) {
                    binding = true
                }
            }
            self.layout = layout
            if attention {
                requests = Set(layout.sessions.lazy.filter(\.needsYou).map(\.hostIdentity))
            }
            if activity, latest != nil {
                if scrollingLatest {
                    latestChanged = true
                } else {
                    invalidateIfReordered()
                }
            }
            if binding { bindingRevision &+= 1 }
            if let only {
                let task = next[only]
                let key = task.hostIdentity
                if let old = drawn[key] { refreshCell(key, from: old, to: task, at: now) }
            } else {
                for (id, old) in drawn {
                    guard let position = positions[id] else { continue }
                    let next = layout.tasks(in: position.section)[position.offset]
                    refreshCell(id, from: old, to: next, at: now)
                }
            }
        }

        private func refreshCell(_ id: String, from old: TaskRecord, to next: TaskRecord, at now: ContinuousClock.Instant) {
            guard !old.sameSurfaceRecord(as: next) else { return }
            if deferActivity(id, from: old, to: next, at: now) {
                // A drag or keyboard action can read the new record before the next paint.
                drawn[id] = next
                return
            }
            if pendingActivity.remove(id) != nil && pendingActivity.isEmpty {
                activityWake?.cancel()
                activityWake = nil
            }
            withMutation(keyPath: \.[id]) { drawn[id] = nil }
        }

        // spec[impl session.grid.activity]
        // Show the first activity immediately. Group subsequent updates to
        // those labels at 60 Hz while active, or 30 Hz in the background.
        private func deferActivity(_ id: String, from old: TaskRecord, to next: TaskRecord,
                                   at now: ContinuousClock.Instant) -> Bool {
            guard next.state == .working, next.attention == nil, TaskPresentation.isActivityHeadline(next.headline) else {
                activityPaint[id] = nil
                return false
            }
            let interval = Duration.nanoseconds(NSApp?.isActive == true ? 16_666_667 : 33_333_333)
            guard let last = activityPaint[id], now < last + interval, Self.onlyActivityChanged(old, next) else {
                activityPaint[id] = now
                return false
            }
            pendingActivity.insert(id)
            // A single wake holds no records or reference to the old document.
            if activityWake == nil {
                activityWake = Task { @MainActor [weak self] in
                    do { try await Task.sleep(until: last + interval, clock: .continuous) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    self?.activityWake = nil
                    self?.flushActivity()
                }
            }
            return true
        }

        func flushActivity(at now: ContinuousClock.Instant = .now) {
            activityWake?.cancel()
            activityWake = nil
            let pending = pendingActivity
            pendingActivity.removeAll(keepingCapacity: true)
            for id in pending {
                activityPaint[id] = now
                withMutation(keyPath: \.[id]) { drawn[id] = nil }
            }
        }

        private static func onlyActivityChanged(_ old: TaskRecord, _ next: TaskRecord) -> Bool {
            let updated = TaskRecord(
                id: old.id, prompt: old.prompt, title: old.title, provider: old.provider, cwd: old.cwd,
                project: old.project, rexSession: old.rexSession, rexWindow: old.rexWindow,
                rexBlock: old.rexBlock, accountId: old.accountId, sessionId: old.sessionId, pid: old.pid,
                state: old.state, headline: next.headline, createdAtSecs: old.createdAtSecs,
                updatedAtSecs: next.updatedAtSecs, hostId: old.hostId, tier: old.tier, model: old.model,
                attention: old.attention, origin: old.origin, facets: old.facets
            )
            return updated.sameSurfaceRecord(as: next)
        }
    }

    /// Includes local chapter titles alongside matches from the session list.
    func layout(_ store: PoolStore) -> SessionGridLayout {
        gridSections(store, rows: arrangement(store)).layout
    }

    func gridMembers(_ store: PoolStore, rows: GridArrangement) -> MissionGridSections {
        missionGrid.sections(store, layout: rows.layout, archived: showsArchive, filter: filter)
    }

    func gridSections(_ store: PoolStore, rows: GridArrangement) -> MissionGridSections {
        var sections = gridMembers(store, rows: rows)
        if let projection = sessionMap.projection(store: store, rows: rows) {
            sections.layout.sessions = projection.applying(to: sections.layout.sessions)
            if projection.embeddingCount > 0 { sections.sessionMap = projection }
        }
        return sections
    }

    func arrangement(_ store: PoolStore) -> GridArrangement {
        arrangement(store, state: store.state)
    }

    func gridDocument(_ store: PoolStore) -> GridArrangement {
        arrangement(store, state: store.gridPresentation)
    }

    // Retain only the order of public identities. A late name, a search or
    // a chapter publication cannot move an existing group. Pins and saved
    // positions stay outside this permutation.
    @ObservationIgnored private var projectOrder: (host: Data?, members: Set<String>, order: SessionMap)?

    private func projects(_ rows: [TaskRecord], members: Set<String>, host: Data?) -> SessionMap {
        // A blank snapshot during reconnect has no ordering information.
        // Retain only public identities, keyed to the previously selected host.
        guard !members.isEmpty else { return SessionMap(order: []) }
        let prior = projectOrder.flatMap { $0.host == host ? $0 : nil }
        if let prior, prior.members == members { return prior.order }
        let order: SessionMap
        if let prior, !prior.members.isDisjoint(with: members) {
            let existing = prior.order.applying(to: rows.filter { prior.members.contains($0.hostIdentity) })
            let fresh = rows.filter { !prior.members.contains($0.hostIdentity) }
            let added = SessionMap(order: SessionMap.localOrder(fresh)).applying(to: fresh)
            // A changed project can split a group. Never gather its old
            // members again when another session arrives.
            let last = Dictionary(existing.indices.map { (existing[$0].project, $0) },
                                  uniquingKeysWith: { _, next in next })
            let additions = Dictionary(grouping: added, by: \.project)
            var ids: [String] = []
            ids.reserveCapacity(rows.count)
            for (index, row) in existing.enumerated() {
                ids.append(row.hostIdentity)
                if last[row.project] == index, let new = additions[row.project] {
                    ids.append(contentsOf: new.map(\.hostIdentity))
                }
            }
            for row in added where last[row.project] == nil { ids.append(row.hostIdentity) }
            order = SessionMap(order: ids)
        } else {
            order = SessionMap(order: SessionMap.localOrder(rows))
        }
        projectOrder = (host, members, order)
        return order
    }

    private func arrangement(_ store: PoolStore, state: PoolState) -> GridArrangement {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputs = GridInputs(revision: state.sessionListRevision, order: sessionMap.order,
                                host: state.selectedHostId.map { Data($0.utf8) },
                                marksRevision: store.marks.revision, archived: showsArchive, query: Data(filter.utf8),
                                titleRevision: query.isEmpty ? nil : store.summaries.titleRevision)
        if let arrangement = store.sessionArrangement, arrangement.inputs == inputs { return arrangement }
        // A cold grid must observe the same inputs as a warm one. Reading
        // store.state here would subscribe the whole grid to the first edit.
        let all = state.visibleSessionGroups(query: "")
        // spec[impl session.grid.keep-finished] spec[impl session.grid.semantic]
        // Ready is still open. A client exit belongs in Recent and never creates
        // an archive mark. Filter the finished arrangement so a search cannot
        // change which subjects belong together or change the zoom level.
        let lookup = store.marks.lookup
        var layout = SessionGrid.arrange(open: all.needsYou + all.working + all.ready, ended: all.done,
                                         lookup: lookup, archived: showsArchive)
        let floating = layout.sessions.filter { lookup.mark(for: $0)?.hasManualPosition != true }
        let unplaced = Set(floating.map(\.hostIdentity))
        let openCount = layout.pinned.count + layout.sessions.count
        // Latest ranks every movable card by activity. With manual slots,
        // preserve Map's groups before a filter or Mission removes rows:
        // which cards disappear on either side of a fixed slot matters.
        let groupsBySubject = inputs.order == .map || floating.count != layout.sessions.count
        if groupsBySubject, !showsArchive {
            let fallback = projects(floating, members: unplaced, host: inputs.host)
            layout.sessions = fallback.applying(to: layout.sessions)
        }
        if !query.isEmpty {
            let matched = Set(SessionBrowser.ordered(state.visibleSessionGroups(query: filter)).map(\.hostIdentity))
            func matching(_ tasks: [TaskRecord]) -> [TaskRecord] {
                SessionGrid.filter(tasks, query: query, matched: matched) { store.summaries.chapterTitle($0) }
            }
            layout.pinned = matching(layout.pinned)
            layout.sessions = matching(layout.sessions)
            layout.recent = matching(layout.recent)
            layout.archived = matching(layout.archived)
            layout.pinnedEnded.formIntersection(layout.pinned.map(\.hostIdentity))
        }
        let arrangement = GridArrangement(inputs: inputs, layout: layout, openCount: openCount,
                                          unplaced: unplaced, groupsBySubject: groupsBySubject)
        store.sessionArrangement = arrangement
        if query.isEmpty {
            _ = arrangement.updateHiddenRows(state.tasks)
        } else if !showsArchive {
            arrangement.rememberSearch(state.filteredTasks)
        }
        return arrangement
    }

    func ordered(_ store: PoolStore) -> [TaskRecord] {
        drawn(store)
    }

    /// Go to a question in this section without narrowing the grid or
    /// acknowledging anything. Check against live rows before opening it.
    func openNextRequest(_ store: PoolStore) {
        let waiting = layout(store).sessions.filter { $0.needsYou && !store.pendingDispatches.hides($0) }
        guard !waiting.isEmpty else { return }
        let next = waiting.firstIndex { $0.hostIdentity == selection }.map { ($0 + 1) % waiting.count } ?? 0
        GridMenu.open(waiting[next], store: store, model: self, reveal: true)
    }

    /// The open panel only needs to know when a session enters or leaves the grid.
    func selectionMembership(_ store: PoolStore) -> Set<String> {
        Set(drawn(gridMembers(store, rows: gridDocument(store))).map(\.hostIdentity))
    }

    /// The cells on screen, in the order the keyboard walks them.
    func drawn(_ store: PoolStore) -> [TaskRecord] { drawn(gridSections(store, rows: arrangement(store))) }

    func drawn(_ sections: MissionGridSections) -> [TaskRecord] {
        sections.orderedManagers + SessionGrid.drawnOrder(sections.layout, archived: showsArchive,
                                                        recentShown: showsArchive ? archiveShown : recentShown)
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
        return store.panelTask(panelSelection)
    }

    /// The detail can trail the keyboard cursor. Name the detail that owns
    /// the divider so a late pointer-up cannot save to a different row.
    // spec[impl ui.panel.resizable]
    var splitKey: PanelSizes.Key? {
        switch pane {
        case .sessions: panelSelection.map(PanelSizes.Key.session)
        case .mission(let key): .mission(host: key.host, id: key.id)
        default: nil
        }
    }

    func splitWidth(for key: PanelSizes.Key?) -> Double? {
        if let sizing, sizing.key == key { return sizing.width }
        guard let key else { return chosenGridWidth }
        return panelSizes.points(for: key, fallback: chosenGridWidth)
    }

    func resizeSplit(_ width: Double?, from rendered: Double, for key: PanelSizes.Key?) {
        guard key == splitKey else { return }
        sizing = (key, width, sizing?.start ?? rendered)
    }

    func commitSplit(for key: PanelSizes.Key?) {
        guard key == splitKey else { return }
        guard let sizing, sizing.key == key else { return }
        self.sizing = nil
        // A narrow window may have temporarily clamped the initial width.
        guard sizing.width != sizing.start else { return }
        if let key { panelSizes.remember(sizing.width, for: key) }
        else { chosenGridWidth = sizing.width; keepGridWidth() }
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

    /// Display order for layout comparisons. Keyboard actions keep typed
    /// destinations so a Mission placement can never dispatch to a session.
    func walkOrder(_ store: PoolStore, onlyDrawn: Bool = true) -> [String] {
        gridOrder(store, onlyDrawn: onlyDrawn).map(\.label)
    }

    private func gridOrder(_ store: PoolStore, onlyDrawn: Bool) -> [GridStop] {
        let sections = gridSections(store, rows: arrangement(store))
        let shown = showsArchive ? archiveShown : recentShown
        let cells = SessionGrid.walkOrder(sections.layout, archived: showsArchive, recentShown: onlyDrawn ? shown : .max,
                                          pending: drawnPending(store).map(\.id), hidden: store.pendingDispatches.hiddenTasks)
        return sections.missionStops + cells.map(GridStop.row)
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
        selectedMissionMode == source.mode && source.keepsVisit(key.host, hasEdits: needsNavigationConfirmation)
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
        guard !Task.isCancelled else { return }
        reconcileMission(on: request.scope)
        guard allowed, !request.workspaceOpen else { return }
        await missionGrid.reload(request.scope, read: read)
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
        if missionCursor != nil, focusedMission(store) == nil { missionCursor = nil }
        if let pending = pendingSelection, panelPending(store) == nil {
            // A late launch may replace its own panel. Leave other panes and their edits in place.
            if pane == .sessions, !sessionsCovered,
               let task = store.state.filteredTasks.first(where: { store.pendingDispatches.rowKey(for: $0) == pending }) {
                select(task.hostIdentity, store: store, pushCompactDetail: compactShowsDetail)
            } else {
                closePending()
            }
        }
        guard let current = selection, store.wakeHosts == nil else { return }
        if !store.state.filteredTasks.contains(where: { $0.hostIdentity == current }) {
            selection = nil
        } else if fieldDrafts.isEmpty, !filter.isEmpty, !drawn(store).contains(where: { $0.hostIdentity == current }) {
            selection = nil
        }
    }

    func followDispatch(_ store: PoolStore) {
        guard pane == .newSession, !sessionsCovered, store.canFollowDispatchedSession, let sent = store.lastDispatch,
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
            revealPage(for: id, store: store)
        }
        revealsSelection = reveal
        selection = id
        openPanelNow()
        pane = .sessions
        if pushCompactDetail {
            compactShowsDetail = true
        }
    }

    private func revealPage(for id: String, store: PoolStore) {
        let placed = layout(store)
        if showsArchive {
            let limit = SessionGrid.pageLimit(for: id, in: placed.archived, shown: archiveShown)
            if limit != archiveShown { archiveShown = limit }
        } else {
            let limit = SessionGrid.pageLimit(for: id, in: placed.recent, shown: recentShown)
            if limit != recentShown { recentShown = limit }
        }
    }

    /// Build logical rows before clipping to the current page. A page can
    /// end in the middle of a row or before a new day's section.
    /// Match the separate grids in SessionGridDocument, including the restart
    /// at each Recent day and the queued prompts sharing the first Sessions row.
    func navigationRows(_ store: PoolStore) -> [[String]] {
        gridStops(store).map { $0.map(\.label) }
    }

    private func gridStops(_ store: PoolStore) -> [[GridStop]] {
        let sections = gridSections(store, rows: arrangement(store))
        let layout = sections.layout
        let width = max(1, gridColumns)
        func cells(_ tasks: [TaskRecord]) -> [String] {
            tasks.filter { !store.pendingDispatches.hides($0) }.map(\.hostIdentity)
        }
        func rows(_ ids: [String]) -> [[GridStop]] {
            SpatialNavigation.rows(ids.map(GridStop.row), columns: width)
        }
        var result = SpatialNavigation.rows(sections.missionStops, columns: missionColumns)
        if showsArchive { return result + rows(cells(layout.archived)) }
        result += rows(cells(layout.pinned))
        result += rows(drawnPending(store).map(\.id) + cells(layout.sessions))
        let recent = Dictionary(grouping: layout.recent) {
            RecentDay.of($0.updatedAtSecs, startOfTodaySecs: store.startOfTodaySecs)
        }
        for day in [RecentDay.today, .yesterday, .earlier] {
            if let group = recent[day] { result += rows(cells(group)) }
        }
        return result
    }

    private var gridPosition: GridStop? {
        if let missionCursor { return .mission(missionCursor.key) }
        return (pendingSelection ?? selection).map(GridStop.row)
    }

    func moveSelection(by delta: Int, store: PoolStore, across: Bool = false) {
        let current = gridPosition
        let direction: SpatialNavigation.Direction = across ? (delta < 0 ? .left : .right) : (delta < 0 ? .up : .down)
        // Preserve sequential browsing in single-column lists and compact detail.
        let rows = across && gridColumns == 1 ? [gridOrder(store, onlyDrawn: false)] : gridStops(store)
        let preferred = preferredColumn.flatMap { rows.contains($0.row) ? $0.target : nil }
        guard let move = SpatialNavigation.move(rows: rows, current: current, direction: direction,
                                                preferredColumn: preferred) else { return }
        let next = move.id
        guard next != current else { return }
        browse(next, store: store)
        if gridPosition == next, let target = move.preferredColumn,
           let short = rows.first(where: { $0.count <= target && $0.last == next }) {
            preferredColumn = (target, short)
        }
    }

    func moveToBoundary(last: Bool, store: PoolStore) {
        let order = gridOrder(store, onlyDrawn: false)
        guard let next = last ? order.last : order.first, next != gridPosition else { return }
        browse(next, store: store)
    }

    private func browse(_ stop: GridStop, store: PoolStore) {
        switch stop {
        case .row(let id): browseRow(id, store: store)
        case .mission(let key):
            // A full-width detail replaces the list. Otherwise keep the grid
            // focused until Return, so another arrow can reach the next card.
            if needsNavigationConfirmation || (compactLayout && compactShowsDetail) {
                request(.pane(.mission(key)), store: store)
                return
            }
            panelDelay?.cancel()
            selection = nil
            pendingSelection = nil
            pane = .sessions
            missionCursor = MissionGridCursor(key: key, connection: store.connectionGeneration, placement: missionGrid.dragScope)
            revealsSelection = true
        }
    }

    private func browseRow(_ next: String, store: PoolStore) {
        if !fieldDrafts.isEmpty {
            if let pending = store.visiblePendingDispatches.first(where: { $0.id == next }) {
                request(.row(.pending(pending), fromMenu: false, reveal: true), store: store)
            } else if let task = store.state.filteredTasks.first(where: { $0.hostIdentity == next }) {
                request(.row(.session(task), fromMenu: false, reveal: true), store: store)
            }
            return
        }
        if store.visiblePendingDispatches.contains(where: { $0.id == next }) {
            panelDelay?.cancel()
            selectPending(next, reveal: true)
            return
        }
        revealPage(for: next, store: store)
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

    // spec[impl mission.grid.section]
    /// Keyboard commands follow the visible card. Opening a session in Rex
    /// and steering it continue to use the selected session itself.
    func cellMenuID(_ task: TaskRecord, store: PoolStore) -> String {
        let sections = gridSections(store, rows: arrangement(store))
        return sections.owner(of: task)?.subject ?? "main.session.\(task.hostIdentity)"
    }

    /// Moves a cell to `index` of `section` (rules in `SessionGrid.move`).
    func move(_ task: TaskRecord, to section: GridSection, index: Int, store: PoolStore) {
        apply(SessionGrid.move(task.hostIdentity, to: section, index: index, layout: layout(store), marks: store.marks.marks), store)
    }

    /// Moves a cell `delta` places within its section (a row is `gridColumns` places).
    func step(_ task: TaskRecord, by delta: Int, store: PoolStore) {
        guard !showsArchive else { return }
        let sections = gridSections(store, rows: arrangement(store))
        if let key = sections.owner(of: task) {
            missionGrid.step(key, by: delta, scope: missionGrid.dragScope)
        } else {
            apply(SessionGrid.step(task.hostIdentity, by: delta, layout: sections.layout, marks: store.marks.marks), store)
        }
    }

    /// A dragged cell dropped on `target` takes its place.
    func drop(_ task: TaskRecord, on target: TaskRecord, store: PoolStore) {
        apply(SessionGrid.drop(task.hostIdentity, on: target.hostIdentity, layout: layout(store), marks: store.marks.marks), store)
    }

    func canStep(_ task: TaskRecord, by delta: Int, store: PoolStore) -> Bool {
        guard !showsArchive else { return false }
        let sections = gridSections(store, rows: arrangement(store))
        if let key = sections.owner(of: task) { return missionGrid.neighbor(of: key, by: delta) != nil }
        return SessionGrid.canStep(task.hostIdentity, by: delta, layout: sections.layout)
    }

    /// Pin puts the cell at the end of Pinned; Unpin returns it to the end of Sessions,
    /// or to Recent when it has finished.
    func togglePin(_ task: TaskRecord, store: PoolStore) {
        guard !showsArchive else { return }
        let sections = gridSections(store, rows: arrangement(store))
        if let key = sections.owner(of: task) {
            missionGrid.togglePin(key, scope: missionGrid.dragScope)
            return
        }
        let layout = sections.layout
        let change = store.marks.isPinned(task)
            ? SessionGrid.unpin(task.hostIdentity, layout: layout, marks: store.marks.marks)
            : SessionGrid.pin(task.hostIdentity, layout: layout, marks: store.marks.marks)
        apply(change, store)
    }

    private func apply(_ change: GridChange?, _ store: PoolStore) {
        guard !showsArchive, let change else { return }
        let before = RexGridRefresh.snapshot(store, model: self)
        store.marks.apply(change, tasks: store.state.tasks)
        guard let before, let after = RexGridRefresh.snapshot(store, model: self) else { return }
        Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            await RexGridRefresh.send(change.subject, from: before, to: after, current: {
                RexGridRefresh.snapshot(store, model: self)
            }, write: RexGridRefresh.write)
        }
    }

    func archive(_ task: TaskRecord, store: PoolStore) {
        store.archive(task) { [weak self] in
            self?.archiveChanged(task, archived: true)
        }
    }

    func unarchive(_ task: TaskRecord, store: PoolStore) {
        store.marks.unarchive(task)
        archiveChanged(task, archived: false)
    }

    private func archiveChanged(_ task: TaskRecord, archived: Bool) {
        guard selection == task.hostIdentity else { return }
        // A Field edit can start while Archive waits for the host. Keep its
        // panel mounted and let the list and its commands follow the row.
        if pane == .sessions, !showsMissions, panelSelection == selection, !fieldDrafts.isEmpty {
            showsArchive = archived
            return
        }
        selection = nil
        if pane == .sessions { compactShowsDetail = false }
    }

    private func toggleArchive() {
        promptLayout = .grid
        filter = ""
        compactShowsDetail = false
        showsArchive.toggle()
        pendingSelection = nil
        selection = nil
        pane = .sessions
    }

    /// Commands from the menu bar can arrive while a separate workspace
    /// covers the grid. Raising the window alone preserves the current page.
    struct Navigation {
        enum Row {
            case session(TaskRecord)
            case pending(PendingDispatch)

            /// A queued prompt can become a session during confirmation.
            /// Only its own row alias can take its place.
            @MainActor func current(in store: PoolStore) -> Row? {
                let tasks = store.state.filteredTasks
                switch self {
                case .session(let original):
                    guard let task = tasks.first(where: { SessionIdentity.same($0.hostIdentity, original.hostIdentity) }),
                          !store.pendingDispatches.hides(task),
                          GridMenu.Target(task: original).sameSession(as: GridMenu.Target(task: task)) else { return nil }
                    return .session(task)
                case .pending(let original):
                    if let pending = store.visiblePendingDispatches.first(where: { SessionIdentity.same($0.id, original.id) }) {
                        guard SessionIdentity.same(original.connection, pending.connection),
                              original.sentAtSecs == pending.sentAtSecs,
                              original.prompt.utf8.elementsEqual(pending.prompt.utf8) else { return nil }
                        return .pending(pending)
                    }
                    let matches = tasks.filter {
                        !store.pendingDispatches.hides($0) && !SessionIdentity.same($0.hostIdentity, original.id) &&
                        SessionIdentity.same(store.pendingDispatches.rowKey(for: $0), original.id)
                    }
                    guard matches.count == 1, let task = matches.first,
                          original.hostId == nil || SessionIdentity.same(original.hostId, task.hostId) else { return nil }
                    return .session(task)
                }
            }
        }

        enum Destination {
            case row(Row, fromMenu: Bool, reveal: Bool)
            case reuse(TaskRecord)
            case editFailed(PendingDispatch)
            case compose(AccountActionTarget)
            case write(PromptLayout)
            case host(String?)
            case page(WorkspacePageHandoff)
            case pane(MainPane)
            case settings(MainSettingsSection)
            case list(clearSelection: Bool)
            case filter
            case archive
            case newMission
            case answerMission(MissionAnswerReview, connection: UInt64)
            case closeMissions
        }
        let id = UUID()
        let destination: Destination
        let origin: SessionHistoryScope
        let connectionGeneration: UInt64
        let previousPane: MainPane
        let workspace: Bool
    }

    func navigate(pane: MainPane? = nil, selecting taskId: String? = nil, store: PoolStore) {
        guard let taskId else {
            if let pane { request(.pane(pane), store: store) }
            return
        }
        if let pending = store.visiblePendingDispatches.first(where: { SessionIdentity.same($0.id, taskId) }) {
            request(.row(.pending(pending), fromMenu: true, reveal: true), store: store)
            return
        }
        let matches = store.state.filteredTasks.filter {
            !store.pendingDispatches.hides($0) && (SessionIdentity.same($0.hostIdentity, taskId)
                || SessionIdentity.same(store.pendingDispatches.rowKey(for: $0), taskId))
        }
        if matches.count == 1, let task = matches.first {
            request(.row(.session(task), fromMenu: true, reveal: true), store: store)
        }
    }

    enum WorkspaceTab: Hashable {
        case sessions, archived, forum
    }

    var workspaceTab: WorkspaceTab {
        if pane == .forum { return .forum }
        return showsArchive ? .archived : .sessions
    }

    /// Pick a destination explicitly. Returning from a side panel must not
    /// toggle the underlying grid to the opposite collection.
    func selectTab(_ tab: WorkspaceTab, store: PoolStore) {
        if tab == .forum {
            if pane != .forum { request(.pane(.forum), store: store) }
        } else if (tab == .archived) != showsArchive {
            request(.archive, store: store)
        } else if pane != .sessions || compactShowsDetail || promptLayout != .grid {
            request(.list(clearSelection: false), store: store)
        }
    }

    /// Focusing the composer above a split grid does not leave the record.
    private var canComposeBesideRecord: Bool {
        !compactLayout && !showsArchive && !showsMissions &&
            (pane != .sessions || panelSelection != nil || pendingSelection != nil)
    }

    func request(_ destination: Navigation.Destination, store: PoolStore) {
        guard pendingNavigation == nil else { return }
        if canComposeBesideRecord {
            switch destination {
            case .pane(.newSession):
                showNewSession(store: store)
                return
            case .write(let layout):
                showNewSession(store: store)
                promptLayout = layout
                return
            default: break
            }
        }
        if case .host(let id) = destination, SessionIdentity.same(id, store.state.selectedHostId) { return }
        if case .pane(.mission(let key)) = destination, pane == .mission(key), !showsMissions { return }
        if !fieldDrafts.isEmpty, !showsMissions, pane == .sessions,
           case .row(.session(let task), _, _) = destination, SessionIdentity.same(panelSelection, task.hostIdentity) { return }
        if needsNavigationConfirmation {
            pendingNavigation = Navigation(destination: destination, origin: navigationScope(store),
                                           connectionGeneration: store.connectionGeneration,
                                           previousPane: pane, workspace: showsMissions)
            return
        }
        present(destination, store: store)
    }

    var needsNavigationConfirmation: Bool {
        !fieldDrafts.isEmpty || (hasMissionInput && (showsMissions || isMissionPane))
    }

    var isMissionPane: Bool {
        if case .mission = pane { return true }
        return false
    }

    private func navigationScope(_ store: PoolStore) -> SessionHistoryScope {
        SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts)
    }

    func leaveMission(_ request: Navigation, store: PoolStore) {
        guard request.id == pendingNavigation?.id else { return }
        pendingNavigation = nil
        guard request.connectionGeneration == store.connectionGeneration,
              request.origin == navigationScope(store), request.workspace == showsMissions,
              request.previousPane == pane, showsMissions || isMissionPane || !fieldDrafts.isEmpty else { return }
        // The source and destination must both survive the confirmation.
        switch request.destination {
        case .row(let row, let menu, let reveal):
            guard let current = row.current(in: store) else { return }
            present(.row(current, fromMenu: menu, reveal: reveal), store: store)
        case .reuse(let task):
            guard DispatchBar.canRecoverDraft(store), GridMenu.isCurrent(task, store: store, model: self) else { return }
            present(request.destination, store: store)
        case .pane(.mission(let key)):
            guard missionGrid.scope == MissionGridScope(store), missionGrid.rows.contains(where: { $0.gridKey == key }) else { return }
            present(request.destination, store: store)
        default:
            present(request.destination, store: store)
        }
    }

    private func uncoverSessions() {
        filterFocusRequest = nil
        showsMissions = false
        hasMissionInput = false
        // Ordinary card clicks have no exit prompt. Assigning nil again
        // would wake every reader of this non-Equatable request.
        if pendingNavigation != nil { pendingNavigation = nil }
    }

    private func present(_ destination: Navigation.Destination, store: PoolStore) {
        // Resolve the target again before changing the editor, draft, or selected Mac.
        switch destination {
        case .answerMission(let review, let connection):
            guard pane == .sessions, !showsMissions,
                  connection == store.connectionGeneration, store.isMainWindowOpen, store.allowConnections,
                  store.sessionsCurrent, !store.selectionNeedsSessionList, selection == panelSelection,
                  review.canOpen(panelTask(store), in: store.state, mode: store.connectionMode) else { return }
        case .editFailed(let attempt):
            guard store.editFailedDispatch(ifCurrent: attempt) else { return }
        case .compose(let target):
            guard target.canUseHost(in: store.state),
                  let account = target.current(in: store.state, mode: store.connectionMode),
                  account.readiness.isReady, !store.state.subscriptionRequired,
                  DispatchBar.providers.contains(account.provider),
                  !AccountAvailability.ordinaryQuotaExhausted(account, now: store.nowSecs) else { return }
            if store.connectionMode.isCloudRelay, let host = target.hostID { store.selectHost(host) }
            store.selectedProvider = account.provider
        case .host(let host):
            guard store.canSelectHost(host) else { return }
            if isMissionPane {
                pane = .sessions
                compactShowsDetail = false
            }
            hasMissionInput = false
            store.selectHost(host)
            return
        case .page(let handoff):
            guard handoff.mode == store.client.mode, !store.state.subscriptionRequired else { return }
            if let host = handoff.link.hostID, store.state.hasCurrentHosts, !store.canSelectHost(host) { return }
            // Keep the verified page destination while the socket restores its host list.
            store.workspacePageHandoff = handoff
            if handoff.mode.isCloudRelay, let host = handoff.link.hostID { store.selectHost(host) }
        default: break
        }
        let inWorkspace = showsMissions
        uncoverSessions()
        switch destination {
        case .row(let row, let menu, let reveal):
            if menu { filter = "" }
            else if !reveal { onGridPress?() }
            switch row {
            case .pending(let pending):
                selectPending(pending.id, reveal: reveal, pushCompactDetail: menu || compactLayout)
            case .session(let task):
                select(task.hostIdentity, store: store, reveal: reveal, pushCompactDetail: menu || compactLayout)
            }
        case .host: break
        case .page: showForum()
        case .compose: showNewSession(store: store)
        case .write(let layout):
            showNewSession(store: store)
            promptLayout = layout
        case .editFailed: openComposer()
        case .reuse(let task):
            SessionActions.reusePrompt(task, store: store, model: self)
        case .pane(let pane):
            switch pane {
            case .mission(let key): selectMission(key)
            case .newSession: showNewSession(store: store)
            case .pool: showPool()
            case .forum: showForum()
            case .apps:
                compactShowsDetail = false
                self.pane = .apps
            case .settings: showSettings()
            case .sessions:
                compactShowsDetail = false
                self.pane = .sessions
            }
        case .settings(let section): showSettings(section)
        case .list(let clearSelection):
            promptLayout = .grid
            closePending()
            compactShowsDetail = false
            if clearSelection { selection = nil }
            pane = .sessions
        case .archive: toggleArchive()
        case .newMission: showsMissions = true
        case .answerMission(let review, _):
            missionAnswer = review
            showsMissions = true
        case .filter: focusFilter()
        case .closeMissions:
            if !inWorkspace {
                pane = .sessions
                compactShowsDetail = false
            }
        }
    }

    func showNewSession(store: PoolStore) {
        openComposer()
        store.promptFocusRequest &+= 1
    }

    private func openComposer() {
        guard !canComposeBesideRecord else { return }
        showsArchive = false
        pendingSelection = nil
        compactShowsDetail = false
        pane = .newSession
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
        promptLayout = .grid
        compactShowsDetail = false
        pane = .sessions
        filterFocusRequest = UUID()
    }

    /// A hidden sidebar can mount after the shortcut that opened it.
    func consumeFilterFocus(_ request: UUID?) -> Bool {
        guard let request, request == filterFocusRequest, !sessionsCovered, pane == .sessions else { return false }
        filterFocusRequest = nil
        return true
    }

    // A workspace link can arrive before the previous reader leaves the screen.
    func back(store: PoolStore) {
        if pane == .forum, store.workspacePageHandoff == nil, let forumBack {
            self.forumBack = nil
            forumBack.perform()
            return
        }
        // Leaving a separate workspace keeps a pending launch intact.
        request(pane == .sessions ? .list(clearSelection: false) : .pane(.sessions), store: store)
    }

    /// Escape leaves the innermost panel first, then the filter and archive.
    /// A side pane goes first: leaving New session or Settings should not also clear a
    /// filter typed earlier.
    /// Returns false when there was nothing to back out of.
    func handleEscape(store: PoolStore) -> Bool {
        if pendingNavigation != nil {
            pendingNavigation = nil
            return true
        }
        switch promptLayout {
        case .reading:
            promptLayout = promptLayout.togglingHistory
            return true
        case .expanded:
            promptLayout = .grid
            return true
        case .grid: break
        }
        if showsMissions || isMissionPane {
            request(.closeMissions, store: store)
            return true
        }
        if !fieldDrafts.isEmpty {
            request(.list(clearSelection: true), store: store)
            return true
        }
        if pane == .forum {
            back(store: store)
            return true
        }
        if compactShowsDetail {
            compactShowsDetail = false
            selection = nil
            pendingSelection = nil
            return true
        }
        if pane != .sessions {
            pane = .sessions
            return true
        }
        if missionCursor != nil {
            missionCursor = nil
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
