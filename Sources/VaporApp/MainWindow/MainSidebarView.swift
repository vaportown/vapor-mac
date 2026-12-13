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
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    var isCompact: Bool = false
    let connected: Bool

    @FocusState private var filterFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            titleStrip
            HStack(spacing: 16) {
                Button("Missions") { model.request(.missions, store: store) }
                .accessibilityIdentifier("vapor.main.missions")

                Button("Session table") { model.request(.table, store: store) }
                    .accessibilityIdentifier("vapor.main.sessionTable")
                Spacer()
            }
            .buttonStyle(.plain)
            .font(VaporFont.regular(12))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            filterField
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            VaporHairline(subtle: true)

            if connected {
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

            if model.showsArchive {
                Button {
                    model.request(.archive, store: store)
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                        Text("Back")
                            .font(VaporFont.regular(11.5))
                    }
                    .foregroundStyle(VaporTheme.ink)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(VaporTheme.tabActiveBg))
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(VaporShortcut.showArchived.labelling("Back to sessions"))
                .accessibilityLabel("Back to sessions")
                .accessibilityValue("\(archivedCount) archived")
                .accessibilityIdentifier("vapor.grid.archive.back")
            } else {
                Button("Archived") { model.request(.archive, store: store) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .fixedSize()
                    .help(VaporShortcut.showArchived.labelling("Show archived"))
                    .accessibilityLabel("Show archived")
                    .accessibilityIdentifier("vapor.grid.archive")
            }

            Button {
                model.request(.pane(.newSession), store: store)
            } label: {
                Text("New session")
                    .font(VaporFont.regular(11.5))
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
            .help(VaporShortcut.newSession.labelling("New session"))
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
                VaporKeycapGroup(VaporShortcut.filter)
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

    private var sessionList: some View {
        SessionGridView(store: store, model: model, overlayCoordinator: overlayCoordinator)
    }

    private var archivedCount: Int {
        store.state.filteredTasks.filter { store.marks.isArchived($0) }.count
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
        let status = footerStatus
        return VStack(spacing: 0) {
            VaporHairline(subtle: true)

            HStack(spacing: 2) {
                Button {
                    model.request(.settings(.accounts), store: store)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.statusDotColor)
                            .frame(width: 6, height: 6)
                        ViewThatFits(in: .horizontal) {
                            Text(status.full).fixedSize()
                            Text(status.readiness)
                        }
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Harnesses and usage\n\(status.full)")
                .accessibilityLabel("Harnesses and usage")
                .accessibilityValue(status.full)
                .accessibilityIdentifier("vapor.main.status")

                Spacer(minLength: 4)

                Button {
                    model.request(.pane(model.pane == .forum ? .sessions : .forum), store: store)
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
                .help(VaporShortcut.forum.labelling("Forum"))
                .accessibilityLabel("Forum")
                .accessibilityValue(VaporSurfaceTab.forum.badge(questions: store.forumSnapshot.unansweredOwnerQuestions.count).description)
                .accessibilityAddTraits(model.pane == .forum ? .isSelected : [])
                .accessibilityIdentifier("vapor.main.forum")

                Button { model.request(.history, store: store) } label: {
                    VaporGlyphIcon(glyph: .history, size: 14).frame(width: 26, height: 26)
                }.buttonStyle(VaporToolButtonStyle()).help("Session history").accessibilityLabel("Session history")


                Button {
                    Task { await store.openVaporBrowser() }
                } label: {
                    VaporGlyphIcon(glyph: .globe, size: 14)
                }
                .buttonStyle(VaporToolButtonStyle())
                .disabled(store.isOpeningBrowser)
                .help(VaporShortcut.browser.labelling("Open VaporBrowser"))
                .accessibilityLabel("Open VaporBrowser")
                .accessibilityIdentifier("vapor.main.browser")

                Button {
                    model.request(.pane(model.pane == .settings ? .sessions : .settings), store: store)
                } label: {
                    VaporGlyphIcon(glyph: .gear, size: 14.5)
                        .foregroundStyle(model.pane == .settings ? VaporTheme.ink : VaporTheme.inkMuted)
                }
                .buttonStyle(VaporToolButtonStyle())
                .help(VaporShortcut.settings.labelling("Settings"))
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("vapor.main.settings")
            }
            .padding(.leading, 8)
            .padding(.trailing, 6)
            .frame(height: 38)
        }
    }

    /// Accounts in one line while connected; otherwise what the connection is doing. A
    /// daemon that stopped answering requests in time is named here, since everything
    /// that asks it to do work will be slow.
    private var footerStatus: (full: String, readiness: String) {
        guard store.isConnected, !store.isDaemonAnsweringSlowly else {
            let subtitle = store.connectionSubtitle
            return (subtitle, subtitle)
        }
        return AccountsSummary.lines(accounts: store.state.filteredAccounts, mentionsReset: false)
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
        if !store.dispatchPrompt.utf8.elementsEqual(replacement.utf8) || !store.composerAttachments.isEmpty {
            store.currentDraft.checkpointBeforeReplacement()
            store.dispatchPrompt = replacement
            store.composerAttachments = []
        }
        store.selectedProvider = DispatchBar.providers.contains(task.provider) ? task.provider : nil
        model.showNewSession(store: store)
    }

    static func menuItems(task: TaskRecord, store: PoolStore, model: MainWindowModel) -> [VaporMenuItem] {
        var items: [VaporMenuItem] = []
        if canOpenInRex(task) {
            items.append(VaporMenuItem(
                id: "open.\(task.id)",
                title: "Open in Rex",
                detail: VaporShortcut.openInRex.symbols,
                glyph: .external,
                action: { Task { await store.focusTask(task) } }
            ))
        }
        let pinned = store.marks.isPinned(task)
        items.append(VaporMenuItem(
            id: "pin.\(task.id)",
            title: pinned ? "Unpin" : "Pin",
            detail: VaporShortcut.pin.symbols,
            glyph: .pin,
            action: { model.togglePin(task, store: store) }
        ))
        if !task.prompt.isEmpty {
            items.append(VaporMenuItem(
                id: "copy.\(task.id)",
                title: "Copy prompt",
                glyph: .copy,
                isDividerBefore: true,
                action: { copy(task.prompt) }
            ))
            items.append(VaporMenuItem(
                id: "again.\(task.id)",
                title: "Reuse prompt…",
                glyph: .edit,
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
        let archived = store.marks.isArchived(task)
        items.append(VaporMenuItem(
            id: "archive.\(task.id)",
            title: archived ? "Unarchive" : "Archive",
            detail: archived ? nil : VaporShortcut.archive.symbols,
            glyph: .archive,
            isDividerBefore: TaskRowControl.control(for: task) == nil,
            action: { archived ? model.unarchive(task, store: store) : model.archive(task, store: store) }
        ))
        return items
    }
}
