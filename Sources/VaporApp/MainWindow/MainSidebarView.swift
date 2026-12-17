// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The grid column of the main window: start a session, find one, switch to the archive,
/// and see every session as a cell.
/// spec[impl ui.button.group-label]
struct MainSidebarView: View {
    let store: PoolStore
    let model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    var isCompact: Bool = false
    let route: PoolStore.PromptRoute
    let composerID: UUID
    let needsSetup: Bool
    let status: HarnessStatus?
    let showsComposer: Bool
    @FocusState private var filterFocused: Bool
    @State private var readingHeight: CGFloat?
    @State private var dragStart: CGFloat?

    private var history: Bool {
        if case .reading = model.promptLayout { return showsComposer }
        return false
    }
    private var writing: Bool { showsComposer && model.promptLayout != .grid }

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            if showsComposer, let notice = store.notice {
                MainNoticeBar(notice: notice) { store.dismissNotice() }
            }
            GeometryReader { geometry in
                let height = geometry.size.height
                let lower = historyHeight(in: height)
                VStack(spacing: 0) {
                    if showsComposer && (!model.showsArchive || model.pane == .newSession) {
                        DispatchBar(store: store, overlayCoordinator: overlayCoordinator, style: .field,
                                    expanded: writing, showingHistory: history, toggleHistory: toggleHistory,
                                    toggleExpansion: toggleExpansion, browseSessions: route.connected ? model.onGridPress : nil,
                                    composerID: composerID, displayedRoute: route)
                            .frame(height: writing ? max(0, height - lower - 10) : nil)
                            .padding(.bottom, 10)
                    }
                    if history {
                        VStack(spacing: 0) {
                            divider(height: height, lower: lower)
                            VaporSmoothScrollView(keepsTopVisible: true) {
                                ComposerHistoryHostView(store: store, menus: overlayCoordinator, close: toggleHistory)
                                    .vaporPageMargin()
                                    .padding(.bottom, 16)
                            }
                            .accessibilityIdentifier("vapor.prompt.reading")
                        }
                        .frame(height: lower)
                    } else if !writing {
                        if !route.connected {
                            if !isCompact && settingsOffersSetup && store.usesManagedHostEndpoint {
                                Text("Sessions will appear when the Vapor service connects.")
                                    .font(VaporFont.reading(12))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(VaporTheme.horizontalMargin)
                            } else {
                                VaporSmoothScrollView {
                                    DaemonRecoveryView(store: store, onShowSettings: { model.request(.settings(.general), store: store) })
                                }
                            }
                        } else {
                            if showsComposer, needsSetup, !settingsOffersSetup {
                                noAccounts(width: geometry.size.width)
                                    .padding(.horizontal, 12).padding(.bottom, 8)
                            }
                            VaporHairline(subtle: true)
                            sessionList
                        }
                    }
                }
                .frame(width: geometry.size.width, height: height, alignment: .top)
            }
            WorkspaceFooter(store: store, model: model, status: status,
                            gridOverlay: route.connected && !writing ? overlayCoordinator : nil)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(isCompact ? VaporTheme.panelBg : VaporTheme.footerBg)
    }

    private func toggleExpansion() {
        model.request(.write(writing ? .grid : .expanded), store: store)
    }

    private func toggleHistory() {
        model.request(.write(model.promptLayout.togglingHistory), store: store)
    }

    private func historyHeight(in height: CGFloat) -> CGFloat {
        guard history else { return 0 }
        return min(max(0, height - 176), max(136, readingHeight ?? (height * 0.55).rounded()))
    }

    private func divider(height: CGFloat, lower: CGFloat) -> some View {
        Capsule()
            .fill(VaporTheme.rule)
            .frame(width: 44, height: 4)
            .frame(maxWidth: .infinity, minHeight: 14)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStart ?? lower
                    dragStart = start
                    readingHeight = min(height - 176, max(136, start - drag.translation.height))
                }
                .onEnded { _ in dragStart = nil })
            .onTapGesture(count: 2) { readingHeight = nil }
            .accessibilityElement()
            .accessibilityLabel("Recent prompts height")
            .accessibilityValue("\(Int(lower)) points")
            .accessibilityAdjustableAction { direction in readingHeight = lower + (direction == .increment ? 30 : -30) }
            .accessibilityIdentifier("vapor.prompt.divider")
    }

    // MARK: - Title strip

    private var titleStrip: some View {
        HStack(spacing: 10) {
            Spacer(minLength: model.windowButtonsInset)
            // spec[impl list.create-target]
            if !model.showsArchive {
                Button("New Mission") { model.request(.newMission, store: store) }
                    .help("Start a Mission with your prompt or a blank brief")
                    .accessibilityIdentifier("vapor.main.newMission")
            }
            if !writing && route.connected {
                filterField
                    .frame(maxWidth: 210)
                    .help(VaporShortcut.filter.labelling("Filter sessions"))
            }
        }
        .font(VaporFont.regular(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .padding(.trailing, 12)
        .frame(height: model.titlebarHeight)
        .background(WindowDragArea())
    }

    // MARK: - Filter

    private var filterField: some View {
        @Bindable var model = model
        return HStack(spacing: 6) {
            VaporGlyphIcon(glyph: .search, size: 16)
                .foregroundStyle(filterFocused ? VaporTheme.ink : VaporTheme.inkSubtle)

            TextField("Filter", text: $model.filter)
                .accessibilityLabel("Filter sessions")
                .textFieldStyle(.plain)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                .focused($filterFocused)
                .accessibilityIdentifier("vapor.main.filter")

            if !model.filter.isEmpty {
                Button {
                    model.filter = ""
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 16)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Clear filter")
                .accessibilityLabel("Clear filter")
            }
        }
        .padding(.leading, 8)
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
            if !filterFocused { model.request(.filter, store: store) }
        }
        .onChange(of: model.filterFocusRequest, initial: true) { _, request in
            if model.consumeFilterFocus(request) { filterFocused = true }
        }
        .onChange(of: filterFocused) { _, focused in
            if focused, model.pane != .sessions {
                model.request(.filter, store: store)
                if model.pendingNavigation != nil { filterFocused = false }
            }
            model.isFilterFocused = focused && model.pane == .sessions
        }
        .onDisappear { model.isFilterFocused = false }
        .onChange(of: model.pane) { _, pane in
            if pane != .sessions, filterFocused {
                filterFocused = false
            }
        }
    }

    // MARK: - Sessions

    private var settingsOffersSetup: Bool {
        model.pane == .pool || (model.pane == .settings && (model.settingsSection == .accounts
            || (model.settingsSection == .general && store.setupChecklist != nil)))
    }

    private var sessionList: some View {
        SessionGridView(store: store, model: model, overlayCoordinator: overlayCoordinator)
    }

    // spec[impl ui.empty.next-action] spec[impl onboarding.harness.several]
    private func noAccounts(width: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        // Opening a panel can narrow this column without changing the window size.
        let narrow = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(width)) == .compact
        let layout = narrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text("Set up a login to start a session")
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.ink)
                Text(store.connectionMode.isLocalLoopback
                     ? store.loginDiscoveryDetail
                     : "Open Logins to set up the Mac that runs your sessions.")
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button(store.connectionMode.isLocalLoopback ? store.findLoginsLabel : "Open Logins") {
                    model.request(.settings(.accounts), store: store)
                    if store.connectionMode.isLocalLoopback {
                        Task { await store.importLocalAccounts() }
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .disabled(!store.canImportLogins)
                .accessibilityIdentifier("vapor.main.new.syncAccounts")
                if store.setupChecklist?.harnesses == .observed(enrolled: 0, ready: 0) {
                    Button(HarnessSetupInventory.addAction) {
                        model.request(.settings(.accounts), store: store)
                        if model.pane == .settings, model.settingsSection == .accounts {
                            store.isInlineAddExpanded = true
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.main.new.addLogin")
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(shape.fill(VaporTheme.fieldBg))
        .overlay(shape.strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
    }

    // Resolve the selected Mac once per snapshot. Only the button observes quota resets.
    struct HarnessStatus: Equatable {
        var showsCount: Bool { notice == nil && total > 0 }
        private let notice: String?
        private let candidates: [AccountRecord]
        private let total: Int
        private let googleLogin: ClosedRange<UInt64>?

        @MainActor init(store: PoolStore, accounts: [AccountRecord]) {
            let state = store.accountPresentation
            let logins = accounts.filter { !$0.isPreviousLogin }
            total = logins.count
            var confirmation: ClosedRange<UInt64>?
            if !store.isConnected || store.isDaemonAnsweringSlowly {
                notice = store.connectionSubtitle
                candidates = []
            } else if !state.hasCurrentHosts {
                notice = "Awaiting connection"
                candidates = []
            } else {
                notice = nil
                let managesClients = store.managesProviderClients
                candidates = logins.filter { account in
                    let target = AccountActionTarget(row: account, origin: store.connectionMode, hosts: state.hosts)
                    guard target.unavailableReason(in: state) == nil else { return false }
                    guard target.isLocal, managesClients else { return true }
                    if let client = ProviderClient(account.provider), store.clientSetup.states[client]?.needsInstall == true {
                        return false
                    }
                    if account.provider == .antigravity, account.id == "antigravity:local" {
                        confirmation = store.trailRunways.nativeLoginValidity(for: account)
                        return confirmation != nil
                    }
                    return true
                }
            }
            googleLogin = confirmation
        }

        func label(at now: UInt64) -> String {
            if let notice { return notice }
            let current = googleLogin?.contains(now) == false
                ? candidates.filter { $0.id != "antigravity:local" } : candidates
            return AccountsSummary.readiness(candidates: current, total: total, now: now)
        }
    }
}

/// Both window widths use the same destinations and the same grid.
/// Settings opens alongside the selected collection.
struct WorkspaceFooter: View {
    let store: PoolStore
    let model: MainWindowModel
    let status: MainSidebarView.HarnessStatus?
    var gridOverlay: VaporOverlayCoordinator?

    // spec[impl ui.button.effect]
    var body: some View {
        #if DEBUG
        let _ = SessionGridMeasurement.active?.recordHarnessStatus()
        #endif
        let count = store.forumSnapshot.unansweredOwnerQuestions.count
        let badge = count == 0 ? "" : count > 9 ? " 9+" : " \(count)"
        let tab = Binding(get: { model.workspaceTab }, set: { model.selectTab($0, store: store) })
        return VStack(spacing: 0) {
            VaporHairline(subtle: true)
            GeometryReader { geometry in
                HStack(spacing: 4) {
                    VaporMiniSegmented(selection: tab, options: [
                        .init(id: .sessions, label: "Sessions", accessibilityId: "vapor.main.sessions"),
                        .init(id: .archived, label: "Archived", accessibilityId: "vapor.grid.archive"),
                        .init(id: .forum, label: "Forum" + badge, accessibilityId: "vapor.main.forum")
                    ])
                    .help([VaporShortcut.showArchived.labelling("Archived"), VaporShortcut.forum.labelling("Forum")]
                        .joined(separator: "\n"))
                    if let gridOverlay {
                        SessionTopicKey(store: store, model: model, overlay: gridOverlay)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if let status {
                        LiveClock(store: store) { now in
                            let label = status.label(at: now)
                            Button {
                                model.request(.settings(.accounts), store: store)
                            } label: {
                                HStack(spacing: 6) {
                                    if geometry.size.width >= 348 {
                                        Text("Logins").font(VaporFont.regular(12))
                                        if status.showsCount && geometry.size.width >= 452 {
                                            Text(verbatim: label).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                                                .lineLimit(1)
                                        }
                                    } else {
                                        VaporGlyphIcon(glyph: .pulse, size: 16).accessibilityHidden(true)
                                    }
                                }
                                .frame(minWidth: 28, minHeight: 28).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Provider logins and usage\n\(label)")
                            .accessibilityLabel("Provider logins and usage")
                            .accessibilityValue(label)
                            .accessibilityIdentifier("vapor.main.status")
                        }
                    }
                    Button { model.request(.pane(.settings), store: store) } label: {
                        VaporGlyphIcon(glyph: .gear, size: 16)
                    }
                    .buttonStyle(VaporToolButtonStyle(side: 28))
                    .help(VaporShortcut.settings.labelling("Settings"))
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("vapor.main.settings")
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(height: 38)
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
    // spec[impl session.grid.context-menu+2]
    /// Capture the connection when the controls are offered. Menu items can outlive the row.
    static func slotHandler(for task: TaskRecord, store: PoolStore,
                            copyPrompt: @escaping @MainActor (String) -> Void = SessionActions.copy) -> @MainActor (String) -> Void {
        let mode = store.connectionMode
        guard task.hostId != nil || !mode.isCloudRelay else { return { _ in } }
        // A legacy local row has no host field. The marks track this Mac's ID without
        // making every cell observe the pool when building its accessibility actions.
        let host = task.hostId ?? (mode.isLocalLoopback ? store.marks.localHostId : store.state.hosts.first?.hostId)
        return { [weak store] id in
            guard let store, store.connectionMode == mode, store.sessionsLoaded else { return }
            let hosts = store.state.hosts
            if task.hostId == nil {
                guard hosts.count <= 1, SessionIdentity.same(host, hosts.first?.hostId) else { return }
            } else if !hosts.isEmpty && !hosts.contains(where: { SessionIdentity.same(host, $0.hostId) }) {
                return
            }
            guard let current = VaporSessionSlotProjection.actionTarget(task, in: store.state.filteredTasks,
                                                                         selectedHost: store.state.selectedHostId),
                  !store.pendingDispatches.hides(current) else { return }
            switch id {
            case "session.open": store.openMainWindow(selecting: current.hostIdentity)
            case "session.copy_prompt" where !current.prompt.isEmpty && current.prompt.utf8.elementsEqual(task.prompt.utf8):
                copyPrompt(current.prompt)
            default: break
            }
        }
    }

    /// A session started outside Rex has no pane the daemon can bring forward.
    static func canOpenInRex(_ task: TaskRecord) -> Bool {
        SessionFacts.hasRex(task)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Puts a session's prompt and client back in the composer, to send as it is or after
    /// a change. The prompt names the session's project, so it runs in the same place.
    /// Nothing is dispatched until the person sends it.
    static func dispatchAgain(_ task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        guard DispatchBar.canRecoverDraft(store) else {
            store.showNotice(VaporNotice(tone: .warning, message: "Finish editing your current prompt before reusing this one."))
            return
        }
        model.request(.reuse(task), store: store)
    }

    static func reusePrompt(_ task: TaskRecord, store: PoolStore, model: MainWindowModel) {
        let known = store.state.filteredProjects.contains(where: { $0.name == task.project })
        let replacement = ComposerPrompt.aimed(task.prompt, at: known ? task.project : nil)
        guard store.currentDraft.replaceDocument(text: replacement) else { return }
        store.selectedProvider = DispatchBar.providers.contains(task.provider) ? task.provider : nil
        model.showNewSession(store: store)
    }

    static func menuItems(task: TaskRecord, store: PoolStore, model: MainWindowModel) -> [VaporMenuItem] {
        // An open menu keeps its original actions even when the detail behind it changes.
        // A new headline may arrive. A different session, prompt, or folder revokes the menu.
        let generation = store.connectionGeneration
        let mode = store.connectionMode
        let host = task.hostId ?? store.state.hosts.first?.hostId
        func current() -> TaskRecord? {
            guard generation == store.connectionGeneration, mode == store.connectionMode,
                  store.sessionsLoaded, !store.state.subscriptionRequired,
                  model.pane == .sessions, !model.sessionsCovered, !model.compactLayout || model.compactShowsDetail,
                  SessionIdentity.same(model.panelSelection, task.hostIdentity) else { return nil }
            if task.hostId == nil {
                guard !mode.isCloudRelay, store.state.hosts.count <= 1,
                      SessionIdentity.same(host, store.state.hosts.first?.hostId) else { return nil }
            } else if mode.isCloudRelay || !store.state.hosts.isEmpty {
                guard store.state.uniqueHost(host) != nil else { return nil }
            }
            guard let row = VaporSessionSlotProjection.actionTarget(task, in: store.state.filteredTasks,
                                                                     selectedHost: store.state.selectedHostId),
                  !store.pendingDispatches.hides(row), GridMenu.Target(task: row) == GridMenu.Target(task: task),
                  row.cwd.utf8.elementsEqual(task.cwd.utf8) else { return nil }
            return row
        }
        func request(_ perform: @escaping @MainActor (TaskRecord) async -> Void) -> @MainActor () -> Void {
            {
                guard current() != nil else { return }
                Task {
                    guard let row = current(), !mode.isCloudRelay || store.state.uniqueHost(host)?.online == true else { return }
                    await perform(row)
                }
            }
        }
        var items: [VaporMenuItem] = []
        if canOpenInRex(task) {
            items.append(VaporMenuItem(
                id: "open.\(task.id)",
                title: "Open in Rex",
                shortcut: VaporShortcut.openInRex,
                glyph: .external,
                action: request { await store.focusTask($0) }
            ))
        }
        let pinned = store.marks.isPinned(task)
        items.append(VaporMenuItem(
            id: "pin.\(task.id)",
            title: pinned ? "Unpin" : "Pin",
            shortcut: VaporShortcut.pin,
            glyph: .pin,
            action: {
                guard let row = current(), store.marks.isPinned(row) == pinned else { return }
                model.togglePin(row, store: store)
            }
        ))
        if !task.prompt.isEmpty {
            items.append(VaporMenuItem(
                id: "copy.\(task.id)",
                title: "Copy prompt",
                glyph: .copy,
                isDividerBefore: true,
                action: { if let row = current() { copy(row.prompt) } }
            ))
            items.append(VaporMenuItem(
                id: "again.\(task.id)",
                title: "Reuse prompt…",
                glyph: .edit,
                action: { if let row = current() { dispatchAgain(row, store: store, model: model) } }
            ))
        }
        items.append(VaporMenuItem(
            id: "folder.\(task.id)",
            title: "Show in Finder",
            glyph: .folder,
            isDividerBefore: task.prompt.isEmpty,
            action: { if let row = current() { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: row.cwd) } }
        ))
        switch TaskRowControl.control(for: task) {
        case .stop:
            items.append(VaporMenuItem(
                id: "stop.\(task.id)",
                title: "Stop",
                glyph: .stop,
                isDividerBefore: true,
                action: request { await store.stopTask($0) }
            ))
        case .close:
            items.append(VaporMenuItem(
                id: "close.\(task.id)",
                title: "Close in Rex",
                glyph: .close,
                isDividerBefore: true,
                action: request { await store.closeTask($0) }
            ))
        case nil:
            break
        }
        let archived = store.marks.isArchived(task)
        items.append(VaporMenuItem(
            id: "archive.\(task.id)",
            title: archived ? "Unarchive" : "Archive",
            shortcut: archived ? nil : VaporShortcut.archive,
            glyph: .archive,
            isDividerBefore: TaskRowControl.control(for: task) == nil,
            action: {
                guard let row = current(), store.marks.isArchived(row) == archived else { return }
                archived ? model.unarchive(row, store: store) : model.archive(row, store: store)
            }
        ))
        return items
    }
}
