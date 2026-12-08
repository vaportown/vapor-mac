import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The left column of the main window: start a session, find one, and see every session
/// grouped by what it needs.
struct MainSidebarView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    var isCompact: Bool = false

    @State private var scrollController = VaporScrollController()
    @Namespace private var rowSpace

    /// Queued prompts for the current Mac choice that the filter lets through.
    private var visiblePending: [PendingDispatch] {
        let pending = store.pendingDispatches.visible(selectedHostId: store.state.selectedHostId)
        let query = model.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return pending }
        return pending.filter { $0.prompt.localizedCaseInsensitiveContains(query) }
    }
    @FocusState private var filterFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            Button {
                model.missionSeed = nil
                model.showsMissions = true
            } label: {
                HStack { VaporGlyphIcon(glyph: .pin, size: 13); Text("Missions"); Spacer() }
                    .font(VaporFont.regular(12)).padding(.horizontal, 12).padding(.vertical, 5)
            }.buttonStyle(.plain).accessibilityIdentifier("vapor.main.missions")
            filterField
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            VaporHairline(subtle: true)

            if store.isConnected {
                sessionList
            } else {
                offlineNote
            }

            if !isCompact {
                footer
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(isCompact ? VaporTheme.panelBg : VaporTheme.footerBg)
    }

    // MARK: - Title strip (shares the title bar with the window buttons)

    private var titleStrip: some View {
        HStack(spacing: 6) {
            Spacer(minLength: model.windowButtonsInset)

            Button {
                model.showNewSession(store: store)
            } label: {
                HStack(spacing: 5) {
                    VaporGlyphIcon(glyph: .add, size: 12)
                    Text("New session")
                        .font(VaporFont.regular(11.5))
                }
                .foregroundStyle(model.pane == .newSession ? VaporTheme.ink : VaporTheme.ink.opacity(0.88))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(model.pane == .newSession ? VaporTheme.tabActiveBg : VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("New session (⌘N)")
            .accessibilityIdentifier("vapor.main.new")
        }
        .padding(.trailing, 10)
        .frame(height: model.titlebarHeight)
        .background(WindowDragArea())
    }

    // MARK: - Filter

    private var filterField: some View {
        HStack(spacing: 6) {
            VaporGlyphIcon(glyph: .search, size: 12)
                .foregroundStyle(filterFocused ? VaporTheme.ink : VaporTheme.inkSubtle)

            TextField("Filter sessions", text: $model.filter)
                .textFieldStyle(.plain)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                .focused($filterFocused)
                .accessibilityIdentifier("vapor.main.filter")

            if !model.filter.isEmpty {
                Button {
                    model.filter = ""
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 11)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear filter (Esc)")
                .accessibilityLabel("Clear filter")
            } else if !filterFocused {
                VaporKeycapGroup(tokens: [.command, .text("K")])
                    .fixedSize()
                    .opacity(0.7)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(VaporTheme.fieldBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(filterFocused ? VaporTheme.focusRing : VaporTheme.ruleSubtle, lineWidth: filterFocused ? 1 : 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
        .onTapGesture {
            if model.pane != .sessions {
                model.cancelRename()
                model.pane = .sessions
            }
            filterFocused = true
        }
        .onChange(of: model.filterFocusRequest) { _, _ in
            filterFocused = true
        }
        .onChange(of: filterFocused) { _, focused in
            model.isFilterFocused = focused
            if focused, model.pane != .sessions {
                model.cancelRename()
                model.pane = .sessions
            }
        }
        .onChange(of: model.pane) { _, pane in
            if pane != .sessions, filterFocused {
                filterFocused = false
            }
        }
    }

    // MARK: - Sessions

    private var showHostBadges: Bool {
        store.state.hosts.count > 1 && store.state.selectedHostId == nil
    }

    @ViewBuilder
    private var sessionList: some View {
        let groups = model.visibleGroups(store)
        let total = store.state.filteredTasks.count
        let pending = visiblePending
        let shownCount = SessionBrowser.ordered(groups).count + pending.count

        if shownCount == 0 {
            VStack(alignment: .leading, spacing: 6) {
                Text(total == 0 ? "No sessions yet" : "No sessions match “\(model.filter)”")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineLimit(2)
                Text(
                    total == 0
                        ? "Start one with New session, or run vapor claude or vapor codex in any terminal."
                        : "The filter looks at names, prompts, projects, folders and what a session last said."
                )
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkSubtle)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier("vapor.main.sessions.empty")
        } else {
            VaporSmoothScrollView(controller: scrollController) {
                VStack(alignment: .leading, spacing: 0) {
                    let rows = TaskSection.allCases.map { section in
                        (section, SessionListItem.items(section: section, tasks: groups.tasks(in: section),
                                                        pending: pending, ledger: store.pendingDispatches))
                    }.filter { !$0.1.isEmpty }
                    ForEach(rows, id: \.0) { row in
                        sectionView(row.0, items: row.1)
                            .transition(.opacity)
                    }
                    .animation(SessionListMotion.spring, value: rows.flatMap { $0.1.map(\.motionSignature) })
                }
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .coordinateSpace(name: "vaporMainSessionList")
                .onPreferenceChange(SelectedSessionFrameKey.self) { rect in
                    // Keeps the selected row in view as the keyboard moves through the list.
                    // Only after a keyboard move: a list that reorders on its own must not
                    // pull the view away from where the person scrolled.
                    guard rect != .zero, model.revealsSelection else { return }
                    model.revealsSelection = false
                    scrollController.reveal(top: rect.minY - 6, bottom: rect.maxY + 6)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: TaskSection, items: [SessionListItem]) -> some View {
        // A filter shows every match; only the unfiltered Recent list folds.
        let folds = section == .done && model.filter.isEmpty && items.count > TaskPresentation.recentLimit
        let shown = folds && !model.showsAllRecent ? Array(items.prefix(TaskPresentation.recentLimit)) : items

        VaporSectionHeader(
            TaskPresentation.header(for: section, count: items.count),
            dotColor: section == .needsYou ? VaporTheme.warn : nil
        ) {
            if folds {
                Button(model.showsAllRecent ? "Show fewer" : "Show all") {
                    model.showsAllRecent.toggle()
                    model.syncSelection(store)
                }
                .buttonStyle(.plain)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .accessibilityIdentifier("vapor.main.recent.toggle")
            }
        }
        .padding(.horizontal, 14)
        .accessibilityIdentifier("vapor.main.section.\(section.rawValue)")

        VStack(spacing: 1) {
            ForEach(shown) { item in
                Group {
                    switch item {
                    case .queued(let pending):
                        QueuedDispatchRow(pending: pending, store: store, verticalPadding: 6)
                    case .task(let task, _):
                        MainSessionRow(
                            task: task,
                            store: store,
                            model: model,
                            overlayCoordinator: overlayCoordinator,
                            isSelected: !isCompact && model.pane == .sessions && model.selection == task.hostIdentity,
                            showHostBadge: showHostBadges,
                            isCompact: isCompact
                        )
                    }
                }
                .transition(.opacity)
                .matchedGeometryEffect(id: item.id, in: rowSpace)
                .transition(SessionListMotion.row)
            }
        }
        .padding(.horizontal, 6)
    }

    private var offlineNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(store.connectionSubtitle)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
            Text("Sessions appear here once Vapor is connected.")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkSubtle)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: 0) {
            VaporHairline(subtle: true)

            HStack(spacing: 2) {
                Button {
                    model.showSettings(.accounts)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.statusDotColor)
                            .frame(width: 6, height: 6)
                        Text(footerStatus)
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Harnesses and usage")
                .accessibilityIdentifier("vapor.main.status")

                Spacer(minLength: 4)

                Button {
                    if model.pane == .forum {
                        model.pane = .sessions
                    } else {
                        model.showForum()
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        VaporGlyphIcon(glyph: .forum, size: 14)
                            .foregroundStyle(model.pane == .forum ? VaporTheme.ink : VaporTheme.inkMuted)
                        if !store.forumSnapshot.unansweredOwnerQuestions.isEmpty {
                            Circle()
                                .fill(VaporTheme.warn)
                                .frame(width: 5.5, height: 5.5)
                                .offset(x: 3, y: -2)
                        }
                    }
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Forum (⌘3)")
                .accessibilityLabel("Forum")
                .accessibilityIdentifier("vapor.main.forum")

                Button { model.showsSessionHistory = true } label: {
                    VaporGlyphIcon(glyph: .history, size: 14).frame(width: 26, height: 26)
                }.buttonStyle(VaporToolButtonStyle()).help("Session history").accessibilityLabel("Session history")


                Button {
                    Task { await store.openVaporBrowser() }
                } label: {
                    VaporGlyphIcon(glyph: .globe, size: 14)
                }
                .buttonStyle(VaporToolButtonStyle())
                .disabled(store.isOpeningBrowser)
                .help("Open VaporBrowser (⌘⇧B)")
                .accessibilityLabel("Open VaporBrowser")
                .accessibilityIdentifier("vapor.main.browser")

                Button {
                    if model.pane == .settings {
                        model.pane = .sessions
                    } else {
                        model.showSettings()
                    }
                } label: {
                    VaporGlyphIcon(glyph: .gear, size: 14.5)
                        .foregroundStyle(model.pane == .settings ? VaporTheme.ink : VaporTheme.inkMuted)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help("Settings (⌘,)")
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("vapor.main.settings")
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .frame(height: 38)
        }
    }

    /// Accounts in one line while connected; otherwise what the connection is doing.
    private var footerStatus: String {
        guard store.isConnected else { return store.connectionSubtitle }
        return AccountsSummary.line(accounts: store.state.filteredAccounts, mentionsReset: false)
    }
}

// MARK: - Row

/// One session in the sidebar: a state mark and name, then where it runs and what it last
/// said. A click selects it; a double click opens its pane in Rex.
private struct MainSessionRow: View {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let isSelected: Bool
    let showHostBadge: Bool
    var isCompact: Bool = false
    @State private var isHovering = false
    @State private var controlChangedAt: Date?

    @Environment(\.vaporSessionSlotProjection) private var slots

    private func handleSlotAction(_ id: String) {
        SessionActions.handleSlotAction(id, task: task, store: store)
    }

    private var mark: TaskMark { TaskPresentation.mark(for: task) }

    private var control: TaskRowControl? { TaskRowControl.control(for: task) }

    /// Hover actions replace the timestamp: stop or close, then open in Rex.
    private var showsHoverActions: Bool {
        !isCompact && isHovering && (SessionActions.canOpenInRex(task) || control != nil)
    }

    var body: some View {
        let resolved = TaskModelResolver.resolve(
            task: task,
            leases: store.state.leases,
            accounts: store.state.accounts
        )
        let hostName = showHostBadge ? store.state.hostName(for: task.hostId) : nil
        // A waiting session's line is its request: that is what the person came to read.
        let request = task.needsYou ? TaskPresentation.statusText(task) : nil
        let meta = [hostName, request ?? TaskPresentation.metaLine(task: task, modelLabel: resolved.shortLabel)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let since = (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs
        let slotNum = ProviderPaletteSlot.slot(for: task.provider).rawValue

        Button {
            model.select(task.hostIdentity, store: store, pushCompactDetail: isCompact)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VaporSessionSlot(.sessionRowLeadingVisual, task: task, providerSlot: slotNum) {
                    AnimatedSessionMark(kind: .session(mark))
                        .frame(width: 14, height: 15, alignment: .center)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        VaporSessionSlot(.sessionRowTitle, task: task) {
                            Text(TaskPresentation.title(task))
                                .font(VaporFont.regular(12))
                                .foregroundStyle(VaporTheme.ink)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        VaporSessionSlot(.sessionRowBadges, task: task)
                        VaporSessionSlot(.sessionRowTrailingActions, task: task, onAction: handleSlotAction)

                        Text(VaporTheme.relativeTime(since: since, nowSecs: store.nowSecs))
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                            .opacity(showsHoverActions ? 0 : 1)
                    }

                    HStack(spacing: 5) {
                        VaporProviderIcon(
                            provider: task.provider,
                            size: 10,
                            tint: VaporTheme.providerColor(task.provider)
                        )
                        VaporSessionSlot(.sessionRowMeta, task: task) {
                            Text(meta)
                                .font(VaporFont.regular(10.5))
                                .foregroundStyle(mark == .needsYou ? VaporTheme.ink.opacity(0.86) : VaporTheme.inkMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                guard SessionActions.canOpenInRex(task) else { return }
                Task { await store.focusTask(task) }
            }
        )
        // Stop or close, and one click into Rex without selecting first. Siblings of the
        // row button, never nested in it, and only there while the pointer is over the row.
        .overlay(alignment: .topTrailing) {
            if showsHoverActions {
                HStack(spacing: 3) {
                    switch control {
                    case .stop:
                        hoverButton(.stop, help: "Stop", label: "Stop \(TaskPresentation.title(task))",
                                    id: "stop") {
                            guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                            Task { await store.stopTask(task) }
                        }
                    case .close:
                        hoverButton(.close, help: "Close in Rex", label: "Close \(TaskPresentation.title(task))",
                                    id: "close") {
                            guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
                            Task { await store.closeTask(task) }
                        }
                    case nil:
                        EmptyView()
                    }
                    if SessionActions.canOpenInRex(task) {
                        hoverButton(.external, help: "Open in Rex", label: "Open \(TaskPresentation.title(task)) in Rex",
                                    id: "open") { Task { await store.focusTask(task) } }
                    }
                }
                .padding(.top, 4)
                .padding(.trailing, 6)
            }
        }
        .background(rowBackground)
        .flashOnChange(of: mark.rawValue, key: store.pendingDispatches.rowKey(for: task), tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SelectedSessionFrameKey.self,
                    value: isSelected ? geo.frame(in: .named("vaporMainSessionList")) : .zero
                )
            }
        )
        .onHover { isHovering = $0 }
        .onChange(of: control) { _, _ in controlChangedAt = Date() }
        .help(SessionActions.canOpenInRex(task) ? "Double-click to open in Rex" : "Running in a terminal outside Rex")
        .accessibilityIdentifier("vapor.main.session.\(task.id)")
        .accessibilityLabel("\(TaskPresentation.title(task)), \(SessionMarkView.spokenState(mark)), \(meta)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .vaporContextMenu(id: "main.session.\(task.hostIdentity)", coordinator: overlayCoordinator) {
            VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task),
                                   defaults: SessionActions.menuItems(task: task, store: store, model: model),
                                   onAction: handleSlotAction)
        }
    }

    private func hoverButton(
        _ glyph: VaporGlyph,
        help: String,
        label: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VaporGlyphIcon(glyph: glyph, size: 12)
                .foregroundStyle(VaporTheme.ink)
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier("vapor.main.session.\(task.id).\(id)")
    }

    @ViewBuilder
    private var rowBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        if mark == .needsYou {
            shape
                .fill(VaporTheme.warn.opacity(isSelected ? 0.22 : (isHovering ? 0.15 : 0.10)))
                .overlay(alignment: .leading) {
                    Rectangle().fill(VaporTheme.warn).frame(width: 2)
                }
                .clipShape(shape)
        } else {
            shape.fill(isSelected ? VaporTheme.tabActiveBg : (isHovering ? VaporTheme.rowHover : Color.clear))
        }
    }
}

/// The state mark shared by the list and the detail header.
struct SessionMarkView: View {
    let mark: TaskMark
    var scale: CGFloat = 1

    var body: some View {
        switch mark {
        case .needsYou:
            VaporGlyphIcon(glyph: .warning, size: 13 * scale).foregroundStyle(VaporTheme.warn)
        case .launching:
            VaporGlyphIcon(glyph: .stateLaunching, size: 11 * scale).foregroundStyle(VaporTheme.inkMuted)
        case .working:
            VaporGlyphIcon(glyph: .stateWorking, size: 11 * scale).foregroundStyle(VaporTheme.rexBlue)
        case .ready:
            VaporGlyphIcon(glyph: .stateReady, size: 11 * scale).foregroundStyle(VaporTheme.ok)
        case .done:
            VaporGlyphIcon(glyph: .check, size: 12 * scale).foregroundStyle(VaporTheme.inkSubtle)
        case .failed:
            VaporGlyphIcon(glyph: .error, size: 12 * scale).foregroundStyle(VaporTheme.err)
        }
    }

    static func spokenState(_ mark: TaskMark) -> String {
        switch mark {
        case .needsYou: return "Needs you"
        case .launching: return "Launching"
        case .working: return "Working"
        case .ready: return "Ready"
        case .done: return "Finished"
        case .failed: return "Failed"
        }
    }
}

/// What can be done to a session, in one place so the row menu, the header menu and the
/// keyboard all offer the same things.
@MainActor
enum SessionActions {
    static func handleSlotAction(_ id: String, task: TaskRecord, store: PoolStore) {
        switch id {
        case "session.open": store.openMainWindow(selecting: task.hostIdentity)
        case "session.copy_prompt" where !task.prompt.isEmpty:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(task.prompt, forType: .string)
        default: break
        }
    }

    /// A session started outside Rex has no pane the daemon can bring forward.
    static func canOpenInRex(_ task: TaskRecord) -> Bool {
        !task.rexSession.isEmpty || !(task.rexBlock ?? "").isEmpty
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Puts a session's prompt, project and client back in the composer, to send as it is
    /// or after a change. Nothing is dispatched until the person sends it.
    static func dispatchAgain(_ task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        store.dispatchPrompt = task.prompt
        store.composerAttachments = []
        store.selectedProject = store.state.filteredProjects.contains(where: { $0.name == task.project })
            ? task.project
            : nil
        if task.provider == .claude || task.provider == .codex {
            store.selectedProvider = task.provider
        }
        model.showNewSession(store: store)
    }

    static func menuItems(task: TaskRecord, store: PoolStore, model: MainWindowModel) -> [VaporMenuItem] {
        var items: [VaporMenuItem] = []
        if canOpenInRex(task) {
            items.append(VaporMenuItem(
                id: "open.\(task.id)",
                title: "Open in Rex",
                detail: "↩",
                glyph: .external,
                action: { Task { await store.focusTask(task) } }
            ))
        }
        items.append(VaporMenuItem(
            id: "rename.\(task.id)",
            title: "Rename…",
            detail: "⌘R",
            glyph: .edit,
            action: { model.beginRename(task) }
        ))
        if task.hasPinnedTitle {
            items.append(VaporMenuItem(
                id: "autoname.\(task.id)",
                title: "Use Automatic Name",
                glyph: .refresh,
                action: { Task { await store.renameTask(task, to: nil) } }
            ))
        }
        if !task.prompt.isEmpty {
            items.append(VaporMenuItem(
                id: "copy.\(task.id)",
                title: "Copy Prompt",
                glyph: .copy,
                isDividerBefore: true,
                action: { copy(task.prompt) }
            ))
            items.append(VaporMenuItem(
                id: "again.\(task.id)",
                title: "Dispatch Again…",
                glyph: .send,
                action: { dispatchAgain(task, store: store, model: model) }
            ))
        }
        items.append(VaporMenuItem(
            id: "folder.\(task.id)",
            title: "Show in Finder",
            glyph: .folder,
            isDividerBefore: task.prompt.isEmpty,
            action: { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: task.cwd) }
        ))
        switch TaskRowControl.control(for: task) {
        case .stop:
            items.append(VaporMenuItem(
                id: "stop.\(task.id)",
                title: "Stop",
                glyph: .stop,
                isDividerBefore: true,
                action: { Task { await store.stopTask(task) } }
            ))
        case .close:
            items.append(VaporMenuItem(
                id: "close.\(task.id)",
                title: "Close in Rex",
                glyph: .close,
                isDividerBefore: true,
                action: { Task { await store.closeTask(task) } }
            ))
        case nil:
            break
        }
        items.append(VaporMenuItem(
            id: "dismiss.\(task.id)",
            title: task.state.isActive ? "Hide from List" : "Remove from Closed",
            glyph: .trash,
            isDestructive: true,
            isDividerBefore: TaskRowControl.control(for: task) == nil,
            action: { Task { await store.dismissTask(task) } }
        ))
        return items
    }
}
