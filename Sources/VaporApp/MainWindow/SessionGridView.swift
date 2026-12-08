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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let padding: CGFloat = 12

    var body: some View {
        GeometryReader { geo in
            let width = max(0, geo.size.width - Self.padding * 2)
            let density = model.compactLayout ? GridDensity.list : model.density.effective(width: Double(width))
            let columns = model.compactLayout ? 1 : model.density.columns(width: Double(width))
            let layout = model.layout(store)
            content(layout: layout, density: density, columns: columns, width: width)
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
        let pending = model.showsArchive ? [] : visiblePending
        if layout.isEmpty && pending.isEmpty {
            emptyState
        } else {
            VaporSmoothScrollView(controller: scrollController) {
                VStack(alignment: .leading, spacing: 10) {
                    if model.showsArchive {
                        section(.archived, tasks: layout.archived, pending: [], density: density, columns: columns, width: width)
                    } else {
                        if !layout.pinned.isEmpty {
                            section(.pinned, tasks: layout.pinned, pending: [], density: density, columns: columns, width: width)
                        }
                        if !layout.sessions.isEmpty || !pending.isEmpty {
                            section(.sessions, tasks: layout.sessions, pending: pending, density: density, columns: columns, width: width)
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

    /// What the grid animates on: which cells, in which order.
    private func motionSignature(_ layout: SessionGridLayout) -> [String] {
        GridSection.allCases.flatMap { section in layout.tasks(in: section).map { "\(section.rawValue):\($0.hostIdentity)" } }
    }

    private var visiblePending: [PendingDispatch] {
        let pending = store.pendingDispatches.visible(selectedHostId: store.state.selectedHostId)
        let query = model.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return pending }
        return pending.filter { $0.prompt.localizedCaseInsensitiveContains(query) }
    }

    // MARK: - Sections

    @ViewBuilder
    private func section(_ section: GridSection, tasks: [TaskRecord], pending: [PendingDispatch],
                         density: GridDensity, columns: Int, width: CGFloat) -> some View {
        let shown = tasks.filter { !store.pendingDispatches.hides($0) }
        VStack(alignment: .leading, spacing: 6) {
            VaporSectionHeader(header(section.title, count: shown.count + pending.count),
                               dotColor: section == .pinned ? VaporTheme.inkMuted : nil) { EmptyView() }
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
        let shown = Array(tasks.prefix(model.recentShown))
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

    @ViewBuilder
    private func cells(items: [GridItem], section: GridSection, density: GridDensity, columns: Int, width: CGFloat) -> some View {
        let cellWidth = density.cellWidth.map { CGFloat($0) } ?? width
        let rows = stride(from: 0, to: items.count, by: max(1, columns)).map { Array(items[$0..<min($0 + columns, items.count)]) }
        VStack(alignment: .leading, spacing: CGFloat(GridDensity.gap)) {
            ForEach(rows.indices, id: \.self) { index in
                HStack(spacing: CGFloat(GridDensity.gap)) {
                    ForEach(rows[index]) { item in
                        switch item {
                        case .queued(let pending):
                            QueuedDispatchRow(pending: pending, store: store, verticalPadding: 8)
                                .frame(width: cellWidth, height: CGFloat(density.cellHeight), alignment: .topLeading)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.calloutBg))
                        case .task(let task):
                            SessionCell(task: task, store: store, model: model, overlayCoordinator: overlayCoordinator,
                                        section: section, density: density)
                                .frame(width: cellWidth, height: CGFloat(density.cellHeight))
                                .dropDestination(for: String.self) { subjects, _ in
                                    drop(subjects, on: task)
                                }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(section.title), \(items.count) \(items.count == 1 ? "session" : "sessions"), \(rows.count) rows of \(max(1, columns))")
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
            : "Show archived (⌘⇧A) lists them."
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
        isHovering && !isRenaming && density != .list && (SessionActions.canOpenInRex(task) || control != nil)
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
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                guard SessionActions.canOpenInRex(task) else { return }
                Task { await store.focusTask(task) }
            }
        )
        .overlay(alignment: .topTrailing) { hoverActions }
        .flashOnChange(of: mark.rawValue, key: store.pendingDispatches.rowKey(for: task),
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
                switch control {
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
                if SessionActions.canOpenInRex(task) {
                    hoverButton(.external, help: "Open in Rex", label: "Open \(title) in Rex", id: "open") {
                        Task { await store.focusTask(task) }
                    }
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
        lines.append(SessionActions.canOpenInRex(task) ? "Double-click to open in Rex" : "Running in a terminal outside Rex")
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
        }
    }
}

/// A cell's context menu. In the archive the only action is Unarchive.
@MainActor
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
            items.append(VaporMenuItem(id: "open.\(task.id)", title: "Open in Rex", detail: "↩", glyph: .external,
                                       action: { Task { await store.focusTask(task) } }))
        }
        let pinned = store.marks.isPinned(task)
        items.append(VaporMenuItem(id: "pin.\(task.id)", title: pinned ? "Unpin" : "Pin", detail: "⌘P", glyph: .pin,
                                   action: { model.togglePin(task, store: store) }))
        items.append(VaporMenuItem(id: "archive.\(task.id)", title: "Archive", detail: "⌘⌫", glyph: .archive,
                                   accessibilityId: "vapor.grid.menu.archive",
                                   action: { model.archive(task, store: store) }))
        if section.isOrderedByPerson {
            let earlier = model.canStep(task, by: -1, store: store)
            let later = model.canStep(task, by: 1, store: store)
            // Move to Start is left out so the menu fits without scrolling; dragging
            // and the keyboard cover it.
            if earlier {
                items.append(VaporMenuItem(id: "earlier.\(task.id)", title: "Move Earlier", detail: "⌥⌘←", isDividerBefore: true,
                                           action: { model.step(task, by: -1, store: store) }))
            }
            if later {
                items.append(VaporMenuItem(id: "later.\(task.id)", title: "Move Later", detail: "⌥⌘→", isDividerBefore: !earlier,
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
