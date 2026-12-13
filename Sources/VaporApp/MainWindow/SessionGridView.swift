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
    @State private var renderWindow = SessionRenderWindow()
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
            let siblings = store.state.filteredTasks.filter {
                (store.marks.lookup.mark(for: $0)?.archivedAtMs != nil) == model.showsArchive
            }
            VStack(spacing: 0) {
                if let path = store.marks.setAsidePath { setAsideNotice(path) }
                content(layout: layout, density: density, columns: columns, width: width)
                    .environment(\.vaporProjectLabels, VaporAppCoreBridge.shared.labels(for: siblings, width: Float(width)))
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
        // Keep the viewport mounted for zero matches. A correction can match a
        // title that has no words in common with the original prompt.
        if !filtering && layout.isEmpty && pending.isEmpty && missions.isEmpty && !showMissions {
            emptyState
        } else {
            VaporSmoothScrollView(controller: scrollController) {
                VStack(alignment: .leading, spacing: 10) {
                    if model.showsArchive && layout.isEmpty {
                        emptyState
                    } else if model.showsArchive {
                        section(.archived, tasks: Array(layout.archived.prefix(model.archiveShown)), total: layout.archived.count,
                                pending: [], density: density, columns: columns, width: width)
                    } else {
                        if showMissions {
                            missionSection(missions, columns: columns, density: density)
                        }
                        if layout.isEmpty && pending.isEmpty && missions.isEmpty && (!showMissions || (grid.more.isEmpty && !grid.failed)) {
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
                .summaryDocument(store, grid: .init(archived: model.showsArchive, filtering: filtering), renderWindow: renderWindow)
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
                Text("Vapor couldn’t read your pins and session order. The grid opened with the default order.")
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
            cells(items: pending.map(GridItem.queued) + shown.map(GridItem.task), section: section, edges: .init(tasks),
                  density: density, columns: columns, width: width)
        }
    }

    @ViewBuilder
    private func recentSection(_ tasks: [TaskRecord], density: GridDensity, columns: Int, width: CGFloat) -> some View {
        // A failed session drawn as its failed prompt has no second cell here.
        let shown = tasks.prefix(model.recentShown).filter { !store.pendingDispatches.hides($0) }
        let startOfToday = store.startOfTodaySecs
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
    /// another row keeps its identity (hover and its mark's animation), and
    /// a new session shifts the others without rebuilding them.
    private func cells(items: [GridItem], section: GridSection, edges: GridMenu.Edges? = nil, density: GridDensity, columns: Int, width: CGFloat) -> some View {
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
                                section: section, edges: edges, density: density, renderWindow: renderWindow,
                                cellSpace: cellSpace)
                        .frame(width: size.width, height: size.height)
                        .summaryRow(task)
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
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
            if !filtering, !model.showsArchive, !store.state.filteredTasks.isEmpty {
                Button("Show archived") { model.toggleArchive() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .help(VaporShortcut.showArchived.labelling("Show archived"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("vapor.main.sessions.empty")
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
            ? "Send a prompt from New session or start a session in your terminal. Follow its progress here."
            : "Open the archive to read or restore a session."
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
    let edges: GridMenu.Edges?
    let density: GridDensity
    let renderWindow: SessionRenderWindow
    let cellSpace: Namespace.ID

    @State private var isHovering = false
    @State private var controlChangedAt: Date?
    @Environment(\.vaporSessionSlotProjection) private var slots

    private var mark: TaskMark { TaskPresentation.mark(for: task) }
    private var isSelected: Bool { model.pane == .sessions && model.selection == task.hostIdentity }
    private var control: TaskRowControl? { TaskRowControl.control(for: task) }
    private var showsHoverActions: Bool { isHovering }

    private var modelLabel: String? {
        TaskModelResolver.resolve(task: task, leases: store.state.leases, accounts: store.state.accounts).shortLabel
    }

    private var hostName: String? {
        store.state.showsSessionHost ? store.state.hostName(for: task.hostId) : nil
    }

    var body: some View {
        let display = store.display(task)
        let keep = isSelected || isHovering || overlayCoordinator.keyboardContextMenuID == "main.session." + task.hostIdentity
        SessionRenderSlot(window: renderWindow, id: task.hostIdentity, keep: keep) {
            cell(display)
                .matchedGeometryEffect(id: task.hostIdentity, in: cellSpace, properties: .position)
                .dropDestination(for: String.self) { subjects, _ in
                    guard !model.showsArchive, let subject = subjects.first,
                          let dragged = store.state.filteredTasks.first(where: { $0.hostIdentity == subject }) else { return false }
                    model.drop(dragged, on: task, store: store)
                    return true
                }
        }
        // Keep the drag source mounted when the pointer scrolls the grid.
        .draggable(task.hostIdentity) {
            Text(verbatim: display.title)
                .privacySensitive()
                .font(VaporFont.regular(12))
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
                .padding(.horizontal, 10)
                .padding(.vertical, density == .list ? 7 : 9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(background)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) { hoverActions(title: display.title) }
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
        .help(helpText(display))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(display))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("vapor.grid.cell.\(task.hostIdentity)")
        .modifier(CellActions(task: task, store: store, model: model, section: section, edges: edges))
        .vaporContextMenu(id: "main.session.\(task.hostIdentity)", coordinator: overlayCoordinator, minWidth: 180) {
            let defaults = GridMenu.items(task: task, store: store, model: model, section: section)
            if model.showsArchive { return defaults }
            return VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: defaults,
                                          hasPrompt: !task.prompt.isEmpty,
                                          onAction: SessionActions.slotHandler(for: task, store: store))
        }
    }

    @ViewBuilder
    private func content(_ display: SessionDisplay) -> some View {
        switch density {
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
                    titleRow(display, lines: 1)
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
                    if let progress = display.progress { progressText(progress) }
                    if let hostName {
                        Text(hostName)
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .lineLimit(1)
                    }
                }
                if display.showingPreview, let latest = display.latestTurn {
                    let lines = density == .large ? 2 : 1
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: latest)
                            .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                            .lineLimit(lines).privacySensitive()
                        lineText(display, lines: lines)
                    }
                } else {
                    lineText(display, lines: density == .large ? 5 : 2)
                }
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
    private func titleRow(_ display: SessionDisplay, lines: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: display.title)
                .privacySensitive()
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(lines)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.marks.isPinned(task), section != .pinned {
                VaporGlyphIcon(glyph: .pin, size: 10).foregroundStyle(VaporTheme.inkSubtle)
            }
            if (density == .compact || density == .list), let progress = display.progress {
                progressText(progress).opacity(showsHoverActions ? 0 : 1)
            } else {
                LiveClock(store: store) { now in
                    Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                        .font(VaporFont.regular(10.5))
                        .monospacedDigit()
                        .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                        .opacity(showsHoverActions ? 0 : 1)
                }
            }
        }
    }

    // spec[impl session.grid.activity]
    private func progressText(_ label: String) -> some View {
        Text(verbatim: label)
            .font(VaporFont.regular(10.5))
            .foregroundStyle(VaporTheme.inkMuted)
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
        if let line = display.status, !line.isEmpty {
            Text(verbatim: line)
                .font(VaporFont.regular(11))
                .foregroundStyle(mark == .needsYou ? VaporTheme.ink.opacity(0.88) : (mark == .failed ? VaporTheme.err.opacity(0.9) : VaporTheme.inkMuted))
                .lineLimit(lines)
                .truncationMode(.tail)
                .lineSpacing(1.5)
                .modifier(SummaryShimmer(active: display.showingPreview))
                .privacySensitive()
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
    private func hoverActions(title: String) -> some View {
        if showsHoverActions {
            HStack(spacing: 3) {
                switch density == .list ? nil : control {
                case .stop:
                    hoverButton(nil, help: "Stop", label: "Stop \(title)", id: "stop") {
                        guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                        Task { await store.stopTask(task) }
                    }
                case .close:
                    hoverButton(nil, help: "Close in Rex", label: "Close \(title)", id: "close") {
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

    private func hoverButton(_ glyph: VaporGlyph?, help: String, label: String, id: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let glyph {
                    VaporGlyphIcon(glyph: glyph, size: 12)
                        .foregroundStyle(VaporTheme.ink)
                        .frame(width: 24, height: 24)
                } else {
                    Text(verbatim: help)
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.err)
                        .padding(.horizontal, 7)
                        .frame(minHeight: 24)
                        .fixedSize()
                }
            }
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(VaporTheme.fieldBg))
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier("vapor.grid.cell.\(task.hostIdentity).\(id)")
    }

    private func helpText(_ display: SessionDisplay) -> String {
        var lines = [display.title]
        if let progress = display.progress { lines.append(progress) }
        if display.showingPreview, let latest = display.latestTurn { lines.append(latest) }
        if let line = display.status, !line.isEmpty { lines.append(line) }
        if !task.project.isEmpty { lines.append(task.project) }
        if !SessionActions.canOpenInRex(task) { lines.append("Running in a terminal outside Rex") }
        return lines.joined(separator: "\n")
    }

    private func accessibilityText(_ display: SessionDisplay) -> String {
        [display.title, task.project.isEmpty ? nil : "project \(task.project)", display.progress ?? SessionMarkView.spokenState(mark),
         display.showingPreview ? display.latestTurn : nil, display.status, modelLabel, store.marks.isPinned(task) ? "pinned" : nil]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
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

    let edges: GridMenu.Edges?

    func body(content: Content) -> some View {
        let cell = content.accessibilityActions {
            ForEach(GridMenu.assistiveItems(task: task, store: store, model: model, section: section, edges: edges)) { item in
                Button(action: item.action) { Text(verbatim: item.title) }
            }
        }
        if model.showsArchive {
            cell
        } else {
            cell.modifier(ControlAction(task: task, store: store))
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
/// spec[impl session.grid.context-menu+2]
enum GridMenu {
    /// The section already knows its boundaries. Rebuilding the whole layout
    /// for each cell's accessibility actions would make drawing quadratic.
    struct Edges {
        let first: String?
        let last: String?

        init(_ tasks: [TaskRecord]) {
            first = tasks.first?.hostIdentity
            last = tasks.last?.hostIdentity
        }
    }

    static func open(_ task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        model.select(task.hostIdentity, store: store, pushCompactDetail: model.compactLayout)
    }

    static func assistiveItems(task: TaskRecord, store: PoolStore, model: MainWindowModel,
                               section: GridSection, edges: Edges?) -> [VaporMenuItem] {
        let select = VaporMenuItem(id: "select.\(task.id)", title: "Open",
                                   action: { open(task, store: store, model: model) })
        return [select] + items(task: task, store: store, model: model, section: section, edges: edges)
    }

    static func items(task: TaskRecord, store: PoolStore, model: MainWindowModel,
                      section: GridSection, edges: Edges? = nil) -> [VaporMenuItem] {
        if model.showsArchive {
            return [VaporMenuItem(id: "unarchive.\(task.id)", title: "Unarchive", glyph: .refresh,
                                  accessibilityId: "vapor.grid.menu.unarchive",
                                  action: { model.unarchive(task, store: store) })]
        }
        var items: [VaporMenuItem] = []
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
            let earlier = edges.map { $0.first != task.hostIdentity } ?? model.canStep(task, by: -1, store: store)
            let later = edges.map { $0.last != task.hostIdentity } ?? model.canStep(task, by: 1, store: store)
            // Move to Start is left out so the menu fits without scrolling; dragging
            // and the keyboard cover it.
            if earlier {
                items.append(VaporMenuItem(id: "earlier.\(task.id)", title: "Move earlier", detail: VaporShortcut.moveEarlier.symbols, isDividerBefore: true,
                                           action: { model.step(task, by: -1, store: store) }))
            }
            if later {
                items.append(VaporMenuItem(id: "later.\(task.id)", title: "Move later", detail: VaporShortcut.moveLater.symbols, isDividerBefore: !earlier,
                                           action: { model.step(task, by: 1, store: store) }))
            }
        }
        if !task.prompt.isEmpty {
            let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
            items.append(VaporMenuItem(id: "copy.\(task.id)", title: "Copy prompt", glyph: .copy, isDividerBefore: true,
                                       action: { handleSlotAction("session.copy_prompt") }))
        }
        return items
    }
}
