// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Every session as a cell in a grid: Pinned, then open sessions in the order the person
/// set, then finished ones newest first. A change of state changes a cell's mark, line,
/// and rim, never its place. Cells have one fixed size per density, so the grid lays out
/// from the count alone.
struct SessionGridView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator

    @State private var scrollController = VaporScrollController()
    /// Lets a cell slide between sections (pin, unpin) instead of fading.
    @Namespace private var cellSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let padding: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width - Self.padding * 2)
            let density = model.compactLayout ? GridDensity.list : model.density.effective(width: Double(width))
            let columns = model.compactLayout ? 1 : model.density.columns(width: Double(width))
            let layout = model.layout(store)
            VStack(spacing: 0) {
                if let path = store.marks.setAsidePath { setAsideNotice(path) }
                content(layout: layout, density: density, columns: columns, width: width)
            }
                .onAppear { model.gridColumns = columns }
                .onChange(of: columns) { _, value in model.gridColumns = value }
        }
        .onChange(of: store.state.filteredTasks.map(\.project)) { _, _ in
            store.marks.noteProjects(in: store.state.filteredTasks)
        }
        .onAppear { store.marks.noteProjects(in: store.state.filteredTasks) }
    }

    @ViewBuilder
    private func content(layout: SessionGridLayout, density: GridDensity, columns: Int, width: CGFloat) -> some View {
        let pending = model.drawnPending(store)
        let grid = model.missionGrid
        let source = MissionGridScope(store)
        let showMissions = !model.showsArchive && !source.targets.isEmpty && grid.scope == source
        let query = model.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let missions = showMissions ? grid.rows.filter { query.isEmpty || $0.brief.title.localizedCaseInsensitiveContains(query) || $0.brief.project.localizedCaseInsensitiveContains(query) } : []
        if layout.isEmpty && pending.isEmpty && missions.isEmpty && !showMissions {
            emptyState
        } else {
            VaporSmoothScrollView(controller: scrollController) {
                VStack(alignment: .leading, spacing: 10) {
                    if model.showsArchive {
                        section(.archived, tasks: Array(layout.archived.prefix(model.archiveShown)), total: layout.archived.count,
                                pending: [], density: density, columns: columns, width: width)
                    } else {
                        if showMissions {
                            missionSection(missions, columns: columns, density: density)
                        }
                        if layout.isEmpty && pending.isEmpty && missions.isEmpty && grid.more.isEmpty && !grid.failed {
                            emptyState
                        }
                        if !layout.pinned.isEmpty {
                            section(.pinned, tasks: layout.pinned, total: layout.pinned.count, pending: [],
                                    density: density, columns: columns, width: width)
                        }
                        if !layout.sessions.isEmpty || !pending.isEmpty {
                            section(.sessions, tasks: layout.sessions, total: layout.sessions.count, pending: pending,
                                    density: density, columns: columns, width: width)
                        }
                        if !layout.recent.isEmpty {
                            recentSection(layout.recent, density: density, columns: columns, width: width)
                        }
                    }
                }
                .padding(.horizontal, Self.padding)
                .padding(.top, 10)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .coordinateSpace(name: "vaporSessionGrid")
                .animation(reduceMotion ? nil : SessionListMotion.spring, value: motionSignature(layout))
                .onPreferenceChange(SelectedSessionFrameKey.self) { rect in
                    // Only after a keyboard move or an open from the menu bar: the grid
                    // never pulls the view away from where the person scrolled.
                    guard rect != .zero, model.revealsSelection else { return }
                    model.revealsSelection = false
                    scrollController.reveal(top: rect.minY - 6, bottom: rect.maxY + 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(model.showsArchive ? "Archived sessions" : "Sessions")
            .accessibilityIdentifier("vapor.grid")
        }
    }

    /// spec[impl mission.grid.section]
    private func missionSection(_ missions: [VaporMission], columns: Int, density: GridDensity) -> some View {
        let grid = model.missionGrid
        let actionScope = grid.dragScope
        let isLocal = !store.connectionMode.isCloudRelay
        return VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader("Missions") {
                Button(grid.failed ? "Retry" : "Refresh") { model.refreshMissions() }
                    .disabled(grid.busy).buttonStyle(.plain)
            }
            if grid.failed {
                Text("Some Missions could not be read from their host.").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if let error = grid.placementError {
                Text(error).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.warn)
            }
            LazyVGrid(columns: Array(repeating: SwiftUI.GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
                ForEach(missions, id: \.gridKey) { mission in
                    let host = isLocal ? nil : store.state.hosts.first { $0.hostId == mission.host }?.name ?? mission.host
                    let manager = mission.activeRunId.flatMap { id in
                        store.state.tasks.first { $0.id == id && ($0.hostId == mission.host || (isLocal && $0.hostId == nil)) }
                    }
                    VaporMissionCell(mission, host: host, density: density, selected: model.pane == .mission(mission.gridKey),
                                     pinned: grid.isPinned(mission.gridKey), managerModel: manager?.model, needsYou: manager?.needsYou == true) {
                        model.selectMission(mission.gridKey)
                    }
                    .draggable(MissionGridDrag(window: actionScope, subject: mission.gridKey.subject))
                    .dropDestination(for: MissionGridDrag.self) { dragged, _ in
                        guard let first = dragged.first else { return false }
                        return grid.drop(first, on: mission.gridKey)
                    }
                    .vaporContextMenu(id: mission.gridKey.subject, coordinator: overlayCoordinator, minWidth: 170) {
                        missionActions(mission.gridKey, scope: actionScope)
                    }
                    .accessibilityAction(named: grid.isPinned(mission.gridKey) ? "Unpin" : "Pin") { grid.togglePin(mission.gridKey, scope: actionScope) }
                    .accessibilityAction(named: "Move earlier") { grid.step(mission.gridKey, by: -1, scope: actionScope) }
                    .accessibilityAction(named: "Move later") { grid.step(mission.gridKey, by: 1, scope: actionScope) }
                }
            }
            if !grid.more.isEmpty {
                Button("Show more Missions") { loadMoreMissions() }
                    .buttonStyle(.plain).disabled(grid.busy)
            }
        }
        .accessibilityIdentifier("vapor.grid.missions")
    }

    private func missionActions(_ key: MissionGridKey, scope: UUID) -> [VaporMenuItem] {
        let grid = model.missionGrid
        let pin = grid.isPinned(key)
        let group = grid.rows.map(\.gridKey).filter { grid.isPinned($0) == pin }
        var actions = [VaporMenuItem(id: "pin", title: pin ? "Unpin" : "Pin", glyph: .pin) { grid.togglePin(key, scope: scope) }]
        if key != group.first { actions.append(VaporMenuItem(id: "earlier", title: "Move earlier") { grid.step(key, by: -1, scope: scope) }) }
        if key != group.last { actions.append(VaporMenuItem(id: "later", title: "Move later") { grid.step(key, by: 1, scope: scope) }) }
        return actions
    }

    private func loadMoreMissions() {
        let source = MissionGridScope(store), client = store.client
        Task {
            guard source == MissionGridScope(store) else { return }
            await model.missionGrid.load(source, nextPage: true) { try await client.missions(host: $0, after: $1) }
        }
    }

    /// What the grid animates on: which cells, in which order, and where the sections split.
    private func motionSignature(_ layout: SessionGridLayout) -> [String] {
        var ids = layout.pinned.map(\.hostIdentity)
        ids.append("|")
        ids += layout.sessions.map(\.hostIdentity)
        ids.append("|")
        ids += layout.recent.prefix(model.recentShown).map(\.hostIdentity)
        ids.append("|")
        ids += layout.archived.prefix(model.archiveShown).map(\.hostIdentity)
        return ids
    }

    /// Shown once after the marks file could not be read: the arrangement started fresh
    /// and the old file is kept where this says.
    private func setAsideNotice(_ path: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VaporGlyphIcon(glyph: .warning, size: 12)
                .foregroundStyle(VaporTheme.warn)
            VStack(alignment: .leading, spacing: 3) {
                Text("Your pins, order, and names could not be read, so the grid started fresh.")
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.ink)
                Text("The old file is kept at \((path as NSString).abbreviatingWithTildeInPath).")
                    .font(VaporFont.regular(10.5))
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
        .padding(.horizontal, Self.padding)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.grid.marks-set-aside")
    }

    // MARK: - Sections

    @ViewBuilder
    private func section(_ section: GridSection, tasks: [TaskRecord], total: Int, pending: [PendingDispatch],
                         density: GridDensity, columns: Int, width: CGFloat) -> some View {
        let shown = tasks.filter { !store.pendingDispatches.hides($0) }
        let hidden = total - tasks.count
        VStack(alignment: .leading, spacing: 6) {
            // A prompt that did not start is listed, and is not a session to count.
            VaporSectionHeader(header(section.title, count: shown.count + pending.filter { !$0.isFailed }.count + hidden),
                               dotColor: section == .pinned ? VaporTheme.inkMuted : nil) {
                // The archive pages like Recent, so the grid never draws more than a page
                // of cells it does not need.
                if hidden > 0 {
                    Button("Show more") { model.archiveShown += SessionGrid.recentPage }
                        .buttonStyle(.plain)
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .accessibilityIdentifier("vapor.grid.archive.more")
                }
            }
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("vapor.grid.section.\(section.rawValue)")
                .dropDestination(for: String.self) { subjects, _ in
                    dropAtEnd(subjects, of: section, count: shown.count)
                }
            cells(items: pending.map(GridItem.queued) + shown.map(GridItem.task), section: section,
                  density: density, columns: columns, width: width)
        }
    }

    @ViewBuilder
    private func recentSection(_ tasks: [TaskRecord], density: GridDensity, columns: Int, width: CGFloat) -> some View {
        // A failed session drawn as its failed prompt has no second cell here.
        let shown = tasks.prefix(model.recentShown).filter { !store.pendingDispatches.hides($0) }
        let startOfToday = UInt64(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(store.nowSecs))).timeIntervalSince1970)
        let days = Dictionary(grouping: shown) { RecentDay.of($0.updatedAtSecs, startOfTodaySecs: startOfToday) }
        VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader(header(GridSection.recent.title, count: tasks.count)) {
                if tasks.count > shown.count {
                    Button("Show more") { model.recentShown += SessionGrid.recentPage }
                        .buttonStyle(.plain)
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .accessibilityIdentifier("vapor.grid.recent.more")
                }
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
                    cells(items: group.map(GridItem.task), section: .recent, density: density, columns: columns, width: width)
                }
            }
        }
    }

    /// Lines a queued prompt's cell has for its state or its error, under the title.
    private static func pendingLines(_ density: GridDensity) -> Int {
        switch density {
        case .list: return 1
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
        case task(TaskRecord)

        var id: String {
            switch self {
            case .queued(let pending): return "queued:\(pending.id)"
            case .task(let task): return task.hostIdentity
            }
        }
    }

    /// One `ForEach` keyed by subject inside a fixed-cell layout: a cell that moves to
    /// another row keeps its identity (hover, rename focus, and its mark's animation), and
    /// a new session shifts the others without rebuilding them.
    private func cells(items: [GridItem], section: GridSection, density: GridDensity, columns: Int, width: CGFloat) -> some View {
        let cellWidth = density.cellWidth.map { CGFloat($0) } ?? width
        let size = CGSize(width: cellWidth, height: CGFloat(density.cellHeight))
        let rows = (items.count + max(1, columns) - 1) / max(1, columns)
        return FixedCellGrid(columns: columns, cell: size, gap: CGFloat(GridDensity.gap)) {
            ForEach(items) { item in
                switch item {
                case .queued(let pending):
                    QueuedDispatchRow(pending: pending, store: store, verticalPadding: 8,
                                      metaLines: Self.pendingLines(density), isCell: true,
                                      isSelected: model.pane == .sessions && model.pendingSelection == pending.id,
                                      onSelect: { model.selectPending(pending.id, pushCompactDetail: model.compactLayout) })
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
                case .task(let task):
                    SessionCell(task: task, store: store, model: model, overlayCoordinator: overlayCoordinator,
                                section: section, density: density)
                        .frame(width: size.width, height: size.height)
                        .matchedGeometryEffect(id: task.hostIdentity, in: cellSpace, properties: .position)
                        .dropDestination(for: String.self) { subjects, _ in
                            drop(subjects, on: task)
                        }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.title), \(items.count) \(items.count == 1 ? "session" : "sessions"), \(rows) rows of \(max(1, columns))")
    }

    // MARK: - Dropping

    private func task(_ subject: String) -> TaskRecord? {
        store.state.filteredTasks.first { $0.hostIdentity == subject }
    }

    private func drop(_ subjects: [String], on target: TaskRecord) -> Bool {
        guard !model.showsArchive, let subject = subjects.first, let dragged = task(subject) else { return false }
        model.drop(dragged, on: target, store: store)
        return true
    }

    private func dropAtEnd(_ subjects: [String], of section: GridSection, count: Int) -> Bool {
        guard !model.showsArchive, section.isOrderedByPerson, let subject = subjects.first, let dragged = task(subject) else {
            return false
        }
        model.move(dragged, to: section, index: count, store: store)
        return true
    }

    // MARK: - Empty

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(emptyTitle)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(2)
            Text(emptyDetail)
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkSubtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("vapor.main.sessions.empty")
    }

    private var emptyTitle: String {
        if !model.filter.isEmpty { return "No sessions match “\(model.filter)”" }
        if model.showsArchive { return "Nothing archived" }
        return store.state.filteredTasks.isEmpty ? "No sessions yet" : "Every session is archived"
    }

    private var emptyDetail: String {
        if !model.filter.isEmpty {
            return "The filter looks at names, prompts, projects, folders and what a session last said."
        }
        if model.showsArchive { return "Archive a session from its menu to keep it here, out of the grid." }
        return store.state.filteredTasks.isEmpty
            ? "Start one with New session, or run vapor claude or vapor codex in any terminal."
            : "\(VaporShortcut.showArchived.labelling("Show archived")) lists them."
    }
}

// MARK: - Layout

/// spec[impl session.grid.layout]
/// Places equal cells left to right, top to bottom, from their count alone. Nothing is
/// measured, so a cell's place never depends on its text. Every child is built: Pinned and
/// Sessions hold the open sessions, and Recent and the archive draw 24 at a time.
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

// MARK: - Cell

/// One session: its state mark and title, its project and model, and what it last said or
/// is waiting for. A click opens it in the panel; a drag moves it.
struct SessionCell: View {
    let task: TaskRecord
    let store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let section: GridSection
    let density: GridDensity

    @State private var isHovering = false
    @State private var controlChangedAt: Date?
    @FocusState private var renameFocused: Bool
    @Environment(\.vaporSessionSlotProjection) private var slots

    private var mark: TaskMark { TaskPresentation.mark(for: task) }
    private var isSelected: Bool { model.pane == .sessions && model.selection == task.hostIdentity }
    private var isRenaming: Bool { model.renameInCell && model.renamingTaskId == task.hostIdentity }
    private var title: String { store.marks.title(for: task) }
    private var control: TaskRowControl? { TaskRowControl.control(for: task) }
    private var showsHoverActions: Bool {
        isHovering && !isRenaming
    }

    /// The request while one is open, else what the session last reported.
    private var line: String {
        TaskPresentation.statusText(task) ?? TaskPresentation.oneLine(task.headline)
    }

    private var modelLabel: String? {
        TaskModelResolver.resolve(task: task, leases: store.state.leases, accounts: store.state.accounts).shortLabel
    }

    private var hostName: String? {
        store.state.hosts.count > 1 && store.state.selectedHostId == nil ? store.state.hostName(for: task.hostId) : nil
    }

    var body: some View {
        Button {
            model.select(task.hostIdentity, store: store, pushCompactDetail: model.compactLayout)
        } label: {
            content
                .padding(.horizontal, 10)
                .padding(.vertical, density == .list ? 7 : 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(background)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) { hoverActions }
        .flashOnChange(of: TaskPresentation.changeSignal(for: task), key: store.pendingDispatches.rowKey(for: task),
                       tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SelectedSessionFrameKey.self,
                    value: isSelected ? geo.frame(in: .named("vaporSessionGrid")) : .zero
                )
            }
        )
        .onHover { isHovering = $0 }
        .onChange(of: control) { _, _ in controlChangedAt = Date() }
        .draggable(task.hostIdentity) {
            Text(title)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(VaporTheme.tabActiveBg))
        }
        .help(helpText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("vapor.grid.cell.\(task.hostIdentity)")
        .modifier(CellActions(task: task, store: store, model: model, section: section))
        .vaporContextMenu(id: "main.session.\(task.hostIdentity)", coordinator: overlayCoordinator, minWidth: 180) {
            let defaults = GridMenu.items(task: task, store: store, model: model, section: section)
            if model.showsArchive { return defaults }
            return VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: defaults,
                                          hasPrompt: !task.prompt.isEmpty,
                                          onAction: { SessionActions.handleSlotAction($0, task: task, store: store) })
        }
    }

    @ViewBuilder
    private var content: some View {
        switch density {
        case .list:
            HStack(alignment: .top, spacing: 8) {
                markView
                VStack(alignment: .leading, spacing: 3) {
                    titleRow(lines: 1)
                    HStack(spacing: 6) {
                        chip
                        lineText(lines: 1)
                    }
                }
            }
        case .compact:
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 7) {
                    markView
                    titleRow(lines: 1)
                }
                HStack(spacing: 6) {
                    chip
                    lineText(lines: 1)
                }
            }
        case .standard, .large:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 7) {
                    markView
                    titleRow(lines: 2)
                }
                HStack(spacing: 6) {
                    chip
                    modelView
                    if let hostName {
                        Text(hostName)
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .lineLimit(1)
                    }
                }
                lineText(lines: density == .large ? 5 : 2)
            }
        }
    }

    private var markView: some View {
        VaporSessionSlot(.sessionRowLeadingVisual, task: task, providerSlot: ProviderPaletteSlot.slot(for: task.provider).rawValue) {
            AnimatedSessionMark(kind: .session(mark))
                .frame(width: 14, height: 15, alignment: .center)
        }
    }

    @ViewBuilder
    private func titleRow(lines: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if isRenaming {
                TextField("Session name", text: $model.renameDraft)
                    .textFieldStyle(.plain)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)
                    .focused($renameFocused)
                    .onSubmit { model.commitRename(store: store) }
                    .onAppear { renameFocused = true }
                    .onChange(of: renameFocused) { _, focused in
                        if !focused, isRenaming { model.commitRename(store: store) }
                    }
                    .padding(.horizontal, 4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(VaporTheme.fieldBg))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(VaporTheme.focusRing, lineWidth: 1))
                    .accessibilityIdentifier("vapor.grid.rename")
            } else {
                Text(title)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(lines)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if store.marks.isPinned(task), section != .pinned {
                VaporGlyphIcon(glyph: .pin, size: 10).foregroundStyle(VaporTheme.inkSubtle)
            }
            LiveClock(store: store) { now in
                Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                    .opacity(showsHoverActions ? 0 : 1)
            }
        }
    }

    private var since: UInt64 { (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs }

    @ViewBuilder
    private var chip: some View {
        if !task.project.isEmpty {
            ProjectChip(name: task.project, slot: store.marks.slot(for: task.project))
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
    private func lineText(lines: Int) -> some View {
        if !line.isEmpty {
            Text(line)
                .font(VaporFont.regular(11))
                .foregroundStyle(mark == .needsYou ? VaporTheme.ink.opacity(0.88) : (mark == .failed ? VaporTheme.err.opacity(0.9) : VaporTheme.inkMuted))
                .lineLimit(lines)
                .truncationMode(.tail)
                .lineSpacing(1.5)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let fill = isSelected ? VaporTheme.tabActiveBg : (isHovering ? VaporTheme.rowHover : VaporTheme.calloutBg)
        shape.fill(mark == .needsYou ? VaporTheme.warn.opacity(isSelected ? 0.20 : 0.10) : fill)
            .overlay(
                shape.strokeBorder(
                    mark == .needsYou ? VaporTheme.warn : (isSelected ? VaporTheme.focusRing : VaporTheme.ruleSubtle),
                    lineWidth: mark == .needsYou ? 2 : (isSelected ? 1 : 0.5)
                )
            )
    }

    @ViewBuilder
    private var hoverActions: some View {
        if showsHoverActions {
            HStack(spacing: 3) {
                switch density == .list ? nil : control {
                case .stop:
                    hoverButton(.stop, help: "Stop", label: "Stop \(title)", id: "stop") {
                        guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                        Task { await store.stopTask(task) }
                    }
                case .close:
                    hoverButton(.close, help: "Close in Rex", label: "Close \(title)", id: "close") {
                        guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                        Task { await store.closeTask(task) }
                    }
                case nil:
                    EmptyView()
                }
                if density != .list && SessionActions.canOpenInRex(task) {
                    hoverButton(.external, help: "Open in Rex", label: "Open \(title) in Rex", id: "open") {
                        Task { await store.focusTask(task) }
                    }
                }
                hoverButton(.ellipsis, help: "Session actions", label: "Actions for " + title, id: "menu") {
                    overlayCoordinator.keyboardContextMenuID = "main.session." + task.hostIdentity
                }
            }
            .padding(.top, 6)
            .padding(.trailing, 7)
        }
    }

    private func hoverButton(_ glyph: VaporGlyph, help: String, label: String, id: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VaporGlyphIcon(glyph: glyph, size: 12)
                .foregroundStyle(VaporTheme.ink)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(VaporTheme.fieldBg))
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier("vapor.grid.cell.\(task.hostIdentity).\(id)")
    }

    private var helpText: String {
        var lines = [title]
        if !line.isEmpty { lines.append(line) }
        if !task.project.isEmpty { lines.append(task.project) }
        if !SessionActions.canOpenInRex(task) { lines.append("Running in a terminal outside Rex") }
        return lines.joined(separator: "\n")
    }

    private var accessibilityText: String {
        [title, task.project.isEmpty ? nil : "project \(task.project)", SessionMarkView.spokenState(mark),
         line.isEmpty ? nil : line, modelLabel, store.marks.isPinned(task) ? "pinned" : nil]
            .compactMap { $0 }
            .joined(separator: ", ")
    }
}

/// The actions VoiceOver offers on a cell: the same as its menu and keys.
/// spec[impl ui.grid.assistive]
private struct CellActions: ViewModifier {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel
    let section: GridSection

    func body(content: Content) -> some View {
        if model.showsArchive {
            content
                .accessibilityAction(named: "Open") { model.select(task.hostIdentity, store: store) }
                .accessibilityAction(named: "Unarchive") { model.unarchive(task, store: store) }
        } else {
            content
                .accessibilityAction(named: "Open") { model.select(task.hostIdentity, store: store) }
                .accessibilityAction(named: "Open in Rex") {
                    guard SessionActions.canOpenInRex(task) else { return }
                    Task { await store.focusTask(task) }
                }
                .accessibilityAction(named: "Rename") { model.beginRename(task, store: store, inCell: true) }
                .accessibilityAction(named: store.marks.isPinned(task) ? "Unpin" : "Pin") { model.togglePin(task, store: store) }
                .accessibilityAction(named: "Archive") { model.archive(task, store: store) }
                .accessibilityAction(named: "Move earlier") { model.step(task, by: -1, store: store) }
                .accessibilityAction(named: "Move later") { model.step(task, by: 1, store: store) }
                .accessibilityAction(named: "Copy Prompt") {
                    if !task.prompt.isEmpty { SessionActions.copy(task.prompt) }
                }
                .modifier(ControlAction(task: task, store: store))
        }
    }
}

/// The cell's Stop or Close in Rex button, as a VoiceOver action when it shows.
private struct ControlAction: ViewModifier {
    let task: TaskRecord
    let store: PoolStore

    func body(content: Content) -> some View {
        switch TaskRowControl.control(for: task) {
        case .stop: content.accessibilityAction(named: "Stop") { Task { await store.stopTask(task) } }
        case .close: content.accessibilityAction(named: "Close in Rex") { Task { await store.closeTask(task) } }
        case nil: content
        }
    }
}

/// A cell's context menu. In the archive the only action is Unarchive.
@MainActor
/// spec[impl session.grid.context-menu]
enum GridMenu {
    static func items(task: TaskRecord, store: PoolStore, model: MainWindowModel, section: GridSection) -> [VaporMenuItem] {
        if model.showsArchive {
            return [VaporMenuItem(id: "unarchive.\(task.id)", title: "Unarchive", glyph: .refresh,
                                  accessibilityId: "vapor.grid.menu.unarchive",
                                  action: { model.unarchive(task, store: store) })]
        }
        var items: [VaporMenuItem] = [
            VaporMenuItem(id: "rename.\(task.id)", title: "Rename…", glyph: .edit,
                          action: { model.beginRename(task, store: store, inCell: true) }),
        ]
        if SessionActions.canOpenInRex(task) {
            items.append(VaporMenuItem(id: "open.\(task.id)", title: "Open in Rex", detail: VaporShortcut.openInRex.symbols, glyph: .external,
                                       action: { Task { await store.focusTask(task) } }))
        }
        let pinned = store.marks.isPinned(task)
        items.append(VaporMenuItem(id: "pin.\(task.id)", title: pinned ? "Unpin" : "Pin", detail: VaporShortcut.pin.symbols, glyph: .pin,
                                   action: { model.togglePin(task, store: store) }))
        items.append(VaporMenuItem(id: "archive.\(task.id)", title: "Archive", detail: VaporShortcut.archive.symbols, glyph: .archive,
                                   accessibilityId: "vapor.grid.menu.archive",
                                   action: { model.archive(task, store: store) }))
        if section.isOrderedByPerson {
            let earlier = model.canStep(task, by: -1, store: store)
            let later = model.canStep(task, by: 1, store: store)
            // Move to Start is left out so the menu fits without scrolling; dragging
            // and the keyboard cover it.
            if earlier {
                items.append(VaporMenuItem(id: "earlier.\(task.id)", title: "Move Earlier", detail: VaporShortcut.moveEarlier.symbols, isDividerBefore: true,
                                           action: { model.step(task, by: -1, store: store) }))
            }
            if later {
                items.append(VaporMenuItem(id: "later.\(task.id)", title: "Move Later", detail: VaporShortcut.moveLater.symbols, isDividerBefore: !earlier,
                                           action: { model.step(task, by: 1, store: store) }))
            }
        }
        if !task.prompt.isEmpty {
            items.append(VaporMenuItem(id: "copy.\(task.id)", title: "Copy Prompt", glyph: .copy, isDividerBefore: true,
                                       action: { SessionActions.copy(task.prompt) }))
        }
        return items
    }
}

// MARK: - Project chip

/// A project's name in a capsule with a swatch of its colour. The name is always written,
/// so the colour never identifies a project alone.
/// spec[impl ui.chip.not-colour-alone]
struct ProjectChip: View {
    let name: String
    let slot: Int?
    var maxWidth: CGFloat = 150

    var body: some View {
        HStack(spacing: 5) {
            if let slot {
                Circle().fill(ProjectChipPalette.color(slot: slot)).frame(width: 6, height: 6)
            }
            Text(name)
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

/// Eight chip colours, most distinct first, chosen for the app's dark surfaces and checked
/// pairwise under normal vision and protan and deutan simulation. The light steps are
/// kept for a light appearance.
enum ProjectChipPalette {
    static let dark: [UInt32] = [0x715CE6, 0x2BBA40, 0xE262CB, 0x12A3FC, 0xD12C5C, 0xBB6802, 0x985F9B, 0x3EB197]
    static let light: [UInt32] = [0x5C42CA, 0x33A340, 0xC748B2, 0x2C90D7, 0xB12B4F, 0x9C5D21, 0x824585, 0x249E85]

    static func color(slot: Int, light: Bool = false) -> Color {
        let table = light ? Self.light : dark
        let rgb = table[(min(max(slot, 1), table.count)) - 1]
        return Color(.sRGB, red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }
}
