// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Sessions grouped by what they need: the ones waiting on the person first, then running,
/// then ready for the next instruction; finished work is listed separately as "Closed".
struct MenuSessionsView: View {
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    let rows: [SessionListSection]

    @Environment(\.sessionScroll) private var sessionScroll
    @State private var shownRecent = TaskPresentation.recentLimit
    @State private var foldedRecent = false
    @State private var selection: MenuSessionTarget?
    @State private var renderWindow = SessionRenderWindow()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Rows moving between Needs you, Working and Ready fly to their new place.
    @Namespace private var rowSpace

    typealias Sections = (active: [SessionListSection], closed: [SessionListSection])

    /// Keep one set of rows while the store owns the same records. Activity,
    /// including an edit inside a record, advances the list revision.
    struct CachedSections {
        let revision: SessionListRevision
        let host: String?
        let marksRevision: UUID
        let rows: Sections

        func matches(_ state: PoolState) -> Bool {
            !state.subscriptionRequired && revision == state.sessionListRevision
                && SessionIdentity.same(host, state.selectedHostId)
        }
    }

    /// spec[impl session.archive.still-notifies+2]
    /// Archived sessions leave the list unless they are waiting on the person.
    static func sections(in store: PoolStore) -> Sections {
        // Read each observable input on a hit too. The store invalidates rows
        // when the ledger changes. Never cache a queued or failed prompt.
        let state = store.state
        let marksRevision = store.marks.revision
        let ledger = store.pendingDispatches
        let pending = ledger.isEmpty ? [] : store.visiblePendingDispatches
        if pending.isEmpty, let cached = store.menuSections, cached.marksRevision == marksRevision,
           cached.matches(state) { return cached.rows }
        var tasks = state.filteredTasks
        if !store.marks.marks.sessions.isEmpty {
            let lookup = store.marks.lookup
            tasks.removeAll { lookup.isArchived($0) && !$0.needsYou }
        }
        // Both sides of the login list use the same session order and dispatch ledger.
        let groups = VaporAppCoreBridge.shared.sessionGroups(tasks, query: "", width: 360)
        let rows = SessionListSection.visible([.needsYou, .working, .ready, .done], groups: groups,
                                              pending: pending, ledger: ledger)
        let sections = (rows.filter { $0.section != .done }, rows.filter { $0.section == .done })
        if pending.isEmpty, !state.subscriptionRequired, !state.tasks.isEmpty, state.tasks.count <= PoolState.maxTrackedTasks {
            store.menuSections = CachedSections(revision: state.sessionListRevision, host: state.selectedHostId,
                                               marksRevision: marksRevision, rows: sections)
        }
        return sections
    }

    // spec[impl session.menu-bar.summaries]
    // The footer starts prefetching half a viewport before it comes into
    // view. Grow in smaller groups while there is space to keep scrolling.
    // An edge jump, the button, and keyboard navigation use a full page.
    private var closedStep: Int {
        guard let scroll = sessionScroll?.controller.scrollView, let document = scroll.documentView else {
            return MenuSessionTarget.pageSize
        }
        let visible = scroll.contentView.bounds
        guard !visible.isEmpty, document.bounds.maxY - visible.maxY > visible.height / 2 else {
            return MenuSessionTarget.pageSize
        }
        return 3
    }

    /// Rows name their Mac only when there is more than one to tell apart.
    private var showHostBadges: Bool {
        store.accountPresentation.showsSessionHost
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                sectionView(row)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .summaryDocument(store, renderWindow: renderWindow)
        .modifier(MenuSessionKeys(store: store, menus: overlayCoordinator, rows: rows,
                                  recentLimit: $shownRecent, foldedRecent: $foldedRecent, selection: $selection))
        // Every arrival, departure, reorder and state change animates on one spring,
        // whether it came from ⌘↩, the daemon's reply, an event or a refresh.
        .animation(reduceMotion ? nil : SessionListMotion.spring, value: rows.flatMap { $0.items.map(\.motionSignature) })
    }

    @ViewBuilder
    private func sectionView(_ row: SessionListSection) -> some View {
        let items = row.items
        let folds = row.section == .done && items.count > TaskPresentation.recentLimit
        let shown = MenuSessionTarget.shown(row, recentLimit: shownRecent)

        VaporSectionHeader(row.title, dotColor: row.section == .needsYou ? VaporTheme.warn : nil) {
            if folds {
                Button(shownRecent > TaskPresentation.recentLimit ? "Show fewer" : "Show all") {
                    foldedRecent = shownRecent > TaskPresentation.recentLimit
                    shownRecent = foldedRecent ? TaskPresentation.recentLimit : items.count
                }
                .buttonStyle(.plain)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .accessibilityIdentifier("vapor.tasks.recent.toggle")
            }
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
        .accessibilityIdentifier("vapor.tasks.section.\(row.id)")

        VStack(spacing: 1) {
            ForEach(shown) { item in
                Group {
                    switch item {
                    case .queued(let pending):
                        QueuedDispatchRow(pending: pending, store: store,
                                          onEditDraft: { store.editFailedDispatch(ifCurrent: pending) },
                                          onSelect: { store.openMainWindow(selecting: pending.id) })
                            .matchedGeometryEffect(id: item.id, in: rowSpace)
                    case .task(let task, _):
                        SessionRenderSlot(window: renderWindow, id: task.hostIdentity,
                                          keep: selection == MenuSessionTarget(item)
                                              || overlayCoordinator.keyboardContextMenuID == "task." + task.hostIdentity
                                              || store.sessionInputs.expanded?.subject.taskID == task.id) {
                            TaskRowView(task: task, store: store, showHostBadge: showHostBadges, overlayCoordinator: overlayCoordinator)
                                .matchedGeometryEffect(id: item.id, in: rowSpace)
                        }
                        .summaryRow(task)
                    }
                }
                .overlay { if selection == MenuSessionTarget(item) { MenuSessionOutline() } }
                // The queued row and the session it becomes share this identity: the
                // content crossfades in place while the row itself stays put.
                .transition(.opacity)
                .transition(SessionListMotion.row)
            }
            if folds, !foldedRecent, shownRecent < items.count {
                let cursor = shownRecent
                VaporPageFooter("More closed sessions", id: cursor) {
                    guard !foldedRecent, shownRecent == cursor else { return }
                    shownRecent += closedStep
                }
            }
        }
        .padding(.horizontal, 6)
    }
}

// MARK: - Compact task row

/// A session opens in the main window. Option-click brings its pane forward in Rex.
/// A turn can appear alongside a landing or the next reply being summarized.
struct TaskRowView: View {
    let task: TaskRecord
    let store: PoolStore
    let showHostBadge: Bool
    let overlayCoordinator: VaporOverlayCoordinator
    var isHovering = false

    // Only the affected session and changes to its model or host need
    // to rebuild its controls, slot views, and accessibility text.
    var body: some View {
        let display = store.display(task)
        let pool = store.accountPresentation
        let model = TaskModelResolver.resolve(
            task: task,
            leases: pool.leases,
            accounts: pool.accounts, relay: store.connectionMode.isCloudRelay
        )
        // With more than one Mac in view, the line opens with the Mac the session runs on.
        let hostName = showHostBadge ? pool.hostName(for: task.hostId) : nil
        MenuSessionRow(task: task, store: store, overlayCoordinator: overlayCoordinator,
                       display: display, modelLabel: model.shortLabel, hostName: hostName, isHovering: isHovering)
    }
}

private struct MenuSessionRow: View {
    let task: TaskRecord
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    let display: SessionDisplay
    let modelLabel: String
    let hostName: String?
    @Environment(\.sessionScroll) private var sessionScroll
    @State var isHovering = false
    @State private var controlChangedAt: Date?
    @State private var openingBrowser = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.vaporSessionSlotProjection) private var slots

    private var mark: TaskMark { TaskPresentation.mark(for: task) }

    /// A session started outside Rex has no pane the daemon can bring forward.
    private var canFocus: Bool {
        SessionFacts.hasRex(task)
    }

    var body: some View {
        let mount = store.inputMount(task, listed: true)
        VStack(alignment: .leading, spacing: 6) {
            row(mount: mount)
            // spec[impl session.live.menu]
            SessionRequests(task: task, store: store)
            if let mount, store.sessionInputs.expanded == mount {
                SessionInputControl(editor: store.sessionInputs.editor(mount), accepting: task.acceptsSessionInput,
                                    visible: true, state: task.state,
                                    current: { store.sessionInputs.expanded == mount && store.inputMount(task) == mount },
                                    openInRex: canFocus ? { openInRex() } : nil,
                                    phoneAccess: .local(store, task, mount) {
                                        store.sessionInputs.expanded == mount && store.inputMount(task) == mount
                                    })
                    .id(mount)
                    .transition(VaporMotion.inlineReveal(reduceMotion: reduceMotion))
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
            }
        }
    }

    private func setHover(_ hovering: Bool) {
        if let sessionScroll {
            sessionScroll.hover(hovering, id: task.hostIdentity, target: $isHovering)
        } else {
            isHovering = hovering
        }
    }

    private var permission: Bool { task.needsYou && task.attention?.kind == .permission }

    private func row(mount: SessionApprovalMount?) -> some View {
        let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
        let local = TaskPresentation.metaSegments(task: task, modelLabel: modelLabel)
        let segments = metaSegments(local, status: display.status)
        let expanded = mount != nil && store.sessionInputs.expanded == mount
        let request = expanded && task.needsYou
        let browser = task.browserNeed.flatMap { store.sessionBrowser.link(for: task) == nil ? nil : $0 }
        let useStatus = task.needsYou || display.latestTurn != nil || display.replyExcerpt != nil || display.showingPreview
        let detail = useStatus ? (display.status ?? segments.line) : segments.line
        let meta = if useStatus || display.reportsLanding || segments.status.isEmpty {
            detail
        } else {
            local.menuStatus(segments.status, hostName: hostName)
        }
        let since = (task.needsYou ? task.attention?.sinceSecs : nil) ?? task.updatedAtSecs

        let message = permission ? task.attention?.message.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let heading = message.map { $0.isEmpty ? "Permission requested" : $0 } ?? display.title

        func inspect(recent: [String]) -> some View {
            Button {
                if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
                    guard canFocus else { return }
                    openInRex()
                } else {
                    // spec[impl session.menu-bar.opens-app]
                    store.openMainWindow(pane: .sessions, selecting: task.hostIdentity)
                }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    VaporSessionSlot(.sessionRowLeadingVisual, task: task) {
                        AnimatedSessionMark(kind: .session(mark))
                            .frame(width: 14, height: 15, alignment: .center)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            VaporSessionSlot(.sessionRowTitle, task: task) {
                                Group {
                                    if permission { Text(verbatim: heading).font(VaporFont.regular(12)) }
                                    else { VaporMarkdownPreview(display.titleSource, size: 12, role: .title) }
                                }
                                    .foregroundStyle(VaporTheme.ink)
                                    .lineLimit(permission ? (expanded ? nil : 2) : 1)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: permission)
                                    .truncationMode(.tail)
                                    .privacySensitive()
                            }
                            // spec[impl session.menu-bar.summaries]
                            if !recent.isEmpty {
                                HStack(spacing: 3) {
                                    ForEach(recent.indices, id: \.self) { index in
                                        VaporGlyphIcon(glyph: Self.toolIcon(recent[index]), size: 10)
                                    }
                                }
                                .foregroundStyle(VaporTheme.inkMuted)
                                .fixedSize()
                            }
                            if let label = display.progress {
                                Text(verbatim: label)
                                    .font(VaporFont.regular(10.5))
                                    .foregroundStyle(mark == .working ? VaporTheme.rexBlue : VaporTheme.inkMuted)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                            }
                        }
                        HStack(spacing: 5) {
                            VaporProviderIcon(
                                provider: task.provider,
                                size: 10,
                                tint: VaporTheme.providerColor(task.provider)
                            )
                            VaporSessionSlot(.sessionRowMeta, task: task) {
                                if permission {
                                    VaporMarkdownPreview(display.titleSource, size: 10.5, role: .title,
                                                         prefix: "Permission · ")
                                        .foregroundStyle(VaporTheme.ink.opacity(0.86))
                                        .lineLimit(1)
                                        .privacySensitive()
                                } else if display.reportsLanding {
                                    LandingMetaLine(segments: segments, isStuck: mark == .failed)
                                } else {
                                    let ink = mark == .needsYou ? VaporTheme.ink.opacity(0.86) : VaporTheme.inkMuted
                                    display.rowText(meta, task: task, size: display.statusIsProse ? 11 : 10.5, ink: ink,
                                                    leading: useStatus ? "" : hostName.map { $0 + " · " } ?? "",
                                                    trailing: useStatus ? "" : [local.model, local.place].filter { !$0.isEmpty }.map { " · " + $0 }.joined())
                                        .foregroundStyle(ink)
                                        .lineLimit(request ? nil : (useStatus && !task.needsYou && display.supplement == nil ? 2 : 1))
                                        .fixedSize(horizontal: false, vertical: useStatus)
                                        .multilineTextAlignment(.leading)
                                        .truncationMode(.tail)
                                        .modifier(SummaryShimmer(active: display.showingPreview))
                                        .privacySensitive()
                                }
                            }
                        }
                        if let extra = display.supplement {
                            SessionSummaryNote(note: extra, lines: 1)
                                .padding(.leading, 15)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VaporSessionSlot(.sessionRowBadges, task: task)
                    VaporSessionSlot(.sessionRowTrailingActions, task: task, onAction: handleSlotAction)
                    if permission || !isHovering {
                        LiveClock(store: store) { now in
                            Text(VaporTheme.relativeTime(since: since, nowSecs: now))
                                .font(VaporFont.regular(10.5))
                                .monospacedDigit()
                                .foregroundStyle(mark == .needsYou ? VaporTheme.warn : VaporTheme.inkSubtle)
                        }
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 8)
                .padding(.vertical, 5.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(helpText(recent: recent))
            .accessibilityIdentifier("vapor.task.\(task.id)")
            .accessibilityLabel(accessibilityText(display, meta: detail, recent: recent))
            .markdownRowActions()
            .accessibilityAction(named: Text(verbatim: dismissHelp)) { performRowAction() }
        }

        let visible = !store.allowConnections || store.isPopoverOpen
        let inspection = RecentSessionTools(sample: store.liveToolSample(task, display: display, visible: visible)) { recent in
            inspect(recent: recent)
        }.id(store.menuToolVisit)

        let replies = Group {
            if let mount, task.acceptsSessionInput || store.sessionInputs.hasReceipts(mount) {
                let open = store.sessionInputs.expanded == mount
                let action = !task.acceptsSessionInput ? "Replies…" : task.state == .working ? "Queue…" : "Reply…"
                Button(open ? "Hide" : action) {
                    guard store.inputMount(task) == mount else { return }
                    withAnimation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion)) {
                        store.sessionInputs.expanded = open ? nil : mount
                    }
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .fixedSize()
                .accessibilityLabel(open ? "Hide reply" : action + " " + display.title)
                .accessibilityIdentifier("vapor.session.input.expand")
                .padding(.trailing, 6)
            }
        }

        // spec[impl ui.row.context-actions] A menu keeps Close away from Open
        // and leaves the whole row available for the permission request.
        return Group {
            if permission || browser != nil {
                VStack(alignment: .leading, spacing: 0) {
                    inspection
                    HStack(spacing: 0) {
                        if permission { permissionDestination }
                        if let browser { browserDestination(browser) }
                        if browser == nil || !permission { replies }
                        Spacer(minLength: 0)
                        if isHovering { permissionMenu }
                    }
                    .frame(minHeight: 28)
                    .padding(.leading, 34) // Leading inset, avatar, and title spacing.
                    .padding(.bottom, 6)
                }
            } else {
                HStack(spacing: 0) {
                    inspection
                    if isHovering {
                        Button(dismissHelp, action: performRowAction)
                            .buttonStyle(VaporActionButtonStyle(
                                variant: TaskRowControl.control(for: task) == nil ? .secondary : .destructive,
                                compact: true))
                            .fixedSize()
                            .help(dismissHelp)
                            .padding(.trailing, 6)
                            .accessibilityHidden(true)
                    }
                    replies
                }
            }
        }
        .background(rowBackground)
        .flashOnChange(of: TaskPresentation.changeSignal(for: task), key: store.pendingDispatches.rowKey(for: task), tint: mark == .needsYou ? VaporTheme.warn : VaporTheme.accent)
        .onHover(perform: setHover)
        .onChange(of: permission) { _, _ in controlChangedAt = Date() }
        .onChange(of: browser?.requestId) { _, _ in controlChangedAt = Date() }
        .onChange(of: TaskRowControl.control(for: task)) { _, _ in controlChangedAt = Date() }
        .vaporContextMenu(id: "task.\(task.hostIdentity)", coordinator: overlayCoordinator) {
            var items: [VaporMenuItem] = []
            if canFocus {
                items.append(
                    VaporMenuItem(
                        id: "focus.\(task.id)",
                        title: "Open in Rex",
                        detail: VaporShortcut.optionClick,
                        glyph: .external,
                        action: openInRex
                    )
                )
            }
            if !task.prompt.isEmpty {
                let copy = VaporActionLabel(.copy, at: .distinguishNeighbors, target: "prompt")
                items.append(
                    VaporMenuItem(
                        id: "copy.\(task.id)",
                        title: copy.name,
                        glyph: copy.glyph,
                        action: { handleSlotAction("session.copy_prompt") }
                    )
                )
            }
            if !store.marks.isArchived(task) {
                let archive = VaporActionLabel(.archive, at: .distinguishNeighbors)
                items.append(
                    VaporMenuItem(
                        id: "archive.\(task.id)",
                        title: archive.name,
                        glyph: archive.glyph,
                        isDividerBefore: true,
                        action: { store.archive(task) }
                    )
                )
            }
            var menu = VaporSessionMenu.items(node: slots.node(.sessionRowContextMenu, task: task), defaults: items,
                                               hasPrompt: !task.prompt.isEmpty, onAction: handleSlotAction)
            if permission, let control = TaskRowControl.control(for: task) {
                let generation = store.connectionGeneration
                menu.append(VaporMenuItem(id: "control." + task.id, title: dismissHelp,
                                           glyph: control == .stop ? .stop : .close,
                                           isDestructive: true, isDividerBefore: true) {
                    Task {
                        guard store.sessionsCurrent, store.connectionGeneration == generation,
                              let row = VaporSessionSlotProjection.actionTarget(task, in: store.state.filteredTasks,
                                                                                selectedHost: store.state.selectedHostId),
                              row.attention == task.attention, TaskRowControl.control(for: row) == control else { return }
                        switch control {
                        case .stop: await store.stopTask(row)
                        case .close: await store.closeTask(row)
                        }
                    }
                })
            }
            return menu
        }
    }

    private func browserDestination(_ need: SessionBrowserAttention) -> some View {
        let label = need.kind == "pick" ? "Point in Browser" : "Open in Browser"
        return Button(label) {
            guard !openingBrowser, TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
            openingBrowser = true
            Task {
                defer { openingBrowser = false }
                do {
                    try await store.sessionBrowser.focusRequest(for: task)
                } catch {
                    store.openMainWindow(pane: .sessions, selecting: task.hostIdentity)
                }
            }
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .fixedSize()
        .disabled(openingBrowser)
        .accessibilityLabel(label + " for " + display.title)
        .accessibilityIdentifier("vapor.session.browser.request")
        .padding(.trailing, 6)
    }

    @ViewBuilder
    private var permissionDestination: some View {
        let local = store.connectionMode.isLocalLoopback
        let host = task.hostId ?? store.state.hosts.first?.hostId
        if canFocus && local && store.sessionsCurrent && store.state.hasCurrentHosts
            && (store.state.hosts.isEmpty || store.state.uniqueHost(host)?.online == true) {
            Button("Open in Rex", action: openInRex)
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .fixedSize()
                .accessibilityIdentifier("vapor.session.permission.rex")
                .padding(.trailing, 6)
        } else {
            let hint = local ? "Answer in the session’s terminal" : "Answer on the Mac running this session"
            Text(local ? "Use terminal" : "Answer on the host Mac")
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize()
                .padding(.trailing, 8)
                .help(hint)
                .accessibilityLabel(hint)
                .accessibilityIdentifier("vapor.session.permission.terminal")
        }
    }

    private var permissionMenu: some View {
        Button {
            overlayCoordinator.keyboardContextMenuID = "task." + task.hostIdentity
        } label: {
            VaporGlyphIcon(glyph: .ellipsis, size: 16)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(VaporToolButtonStyle())
        .vaporActionHint("Session actions", id: "vapor.task.hint." + task.hostIdentity, in: overlayCoordinator)
        .accessibilityLabel("Actions for " + display.title)
        .accessibilityIdentifier("vapor.session.permission.actions")
        .padding(.trailing, 6)
    }

    private func metaSegments(_ local: TaskPresentation.MetaSegments, status: String?) -> TaskPresentation.MetaSegments {
        var segments = local
        segments.status = status ?? ""
        segments.place = [hostName, segments.place]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return segments
    }

    @ViewBuilder
    private var rowBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        if mark == .needsYou {
            shape
                .fill(VaporTheme.warn.opacity(isHovering ? 0.17 : 0.11))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(VaporTheme.warn)
                        .frame(width: 2)
                }
                .clipShape(shape)
        } else {
            shape.fill(isHovering ? VaporTheme.rowHover : Color.clear)
        }
    }

    private var dismissHelp: String {
        switch TaskRowControl.control(for: task) {
        case .stop: return VaporAction.stop.style.label
        case .close: return "Close in Rex"
        case nil: return VaporAction.archive.style.label
        }
    }

    private func openInRex() {
        Task { await store.focusTask(task) }
    }

    private func performRowAction() {
        guard TaskRowControl.acceptsClick(controlChangedAt: controlChangedAt) else { return }
        switch TaskRowControl.control(for: task) {
        case .stop: Task { await store.stopTask(task) }
        case .close: Task { await store.closeTask(task) }
        case nil: store.archive(task)
        }
    }

    private func helpText(recent: [String]) -> String {
        var lines: [String] = []
        if let attention = task.attention, task.needsYou {
            lines.append("\(attention.kind.label): \(attention.message)")
        }
        if let progress = display.progress { lines.append(progress) }
        if !recent.isEmpty { lines.append("Recent · " + recent.joined(separator: " · ")) }
        if !task.needsYou, let report = display.status { lines.append(report) }
        if let extra = display.supplement { lines.append(extra.text) }
        let prompt = task.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty {
            lines.append(String(prompt.prefix(400)))
        }
        lines.append(task.cwd)
        lines.append(canFocus ? "Click to open in Vapor. Option-click to open in Rex" : "Click to open in Vapor")
        return lines.joined(separator: "\n")
    }

    private static func toolIcon(_ label: String) -> VaporGlyph {
        switch label {
        case "Reading files": .file
        case "Editing files": .edit
        case "Searching": .search
        case "Running commands": .terminal
        default: .plug
        }
    }

    private func accessibilityText(_ display: SessionDisplay, meta: String, recent: [String]) -> String {
        let state: String = switch mark {
        case .needsYou: "Needs you"
        case .launching: "Launching"
        case .working: display.activity ?? "Working"
        case .ready: "Ready"
        case .done: "Finished"
        case .failed: "Failed"
        }
        let progress = display.showingPreview && display.activity == nil ? "Summarizing" : nil
        let tools = recent.isEmpty ? nil : "Recent tools, " + recent.joined(separator: ", ")
        let parts = [display.title, display.status == state ? nil : state, tools, progress, meta, display.supplement?.text]
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ") + ". Opens in Vapor"
    }
}

extension TaskPresentation.MetaSegments {
    // spec[impl session.menu-bar.last-turn]
    // Until a turn arrives, let the project truncate before the status.
    // Keep the Mac first when the menu includes sessions from several hosts.
    func menuStatus(_ value: String, hostName: String?) -> String {
        let label = value == TaskPresentation.idleStatus ? "Ready" : value
        return [hostName ?? "", label, model, place].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The second line of a row whose pull request is landing. The landing is what the row is
/// for, so it keeps its width: the place gives way first, then the model, then the landing.
private struct LandingMetaLine: View {
    let segments: TaskPresentation.MetaSegments
    let isStuck: Bool

    var body: some View {
        let leads = segments.leads
        ViewThatFits(in: .horizontal) {
            ForEach(leads, id: \.self) { lead in
                line(lead).fixedSize()
            }
            // Nothing shorter is left to give, so the landing itself ends in an ellipsis.
            line(leads.last ?? "")
        }
    }

    private func line(_ lead: String) -> some View {
        (Text(lead).foregroundColor(VaporTheme.inkMuted)
            + Text(segments.status).foregroundColor(isStuck ? VaporTheme.err : VaporTheme.inkMuted))
            .font(VaporFont.regular(10.5))
            .lineLimit(1)
            .truncationMode(.tail)
            .contentTransition(.opacity)
    }
}
