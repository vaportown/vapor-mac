// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The exit choice has its own row. It never covers the edited text.
struct MissionNavigationPrompt: ViewModifier {
    let store: PoolStore
    let model: MainWindowModel

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
                .disabled(model.pendingNavigation != nil)
                .accessibilityHidden(model.pendingNavigation != nil)
                .onPreferenceChange(VaporMissionHasInput.self) { model.hasMissionInput = $0 }
            if let navigation = model.pendingNavigation {
                VaporHairline()
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { message.fixedSize(); Spacer(minLength: 0); actions(navigation) }
                    VStack(alignment: .leading, spacing: 8) { message; actions(navigation) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)
                .padding(.vertical, 10)
                .background(VaporTheme.warn.opacity(0.10))
                .accessibilityElement(children: .contain)
            }
        }
    }

    private var message: some View {
        Text("Leave this Mission and discard unsaved edits?")
            .font(VaporFont.regular(12))
            .foregroundStyle(VaporTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func actions(_ navigation: MainWindowModel.Navigation) -> some View {
        HStack(spacing: 8) {
            Button("Keep editing") {
                if model.pendingNavigation?.id == navigation.id { model.pendingNavigation = nil }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .inverted))
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("vapor.mission.keepEditing")
            Button("Discard edits") { model.leaveMission(navigation, store: store) }
                .buttonStyle(VaporActionButtonStyle(variant: .destructive))
                .accessibilityIdentifier("vapor.mission.discardEdits")
        }
        .fixedSize()
    }
}

/// The main window: the session grid, with the session panel (or another pane) on the right
/// when one is open (`Regular >= 620pt`), or a single-column stack (`Compact < 620pt == iOS`).
struct MainWindowView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let canCheckForUpdates: Bool
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var fieldVisible = false
    @State private var composerID = UUID()

    /// An automatic refresh must not remove the editor that owns the microphone.
    private var keepsRecordingEditor: Bool {
        (store.speech.isRecordingOpen && store.speechComposerID == composerID)
            || store.speechInsertion?.composer == composerID
    }

    private var missionScope: MissionGridScope { MissionGridScope(store) }
    private var hasMissionRows: Bool { model.gridHasMissions(store) }

    private var fuelFieldAccess: SavedFuelAccess? {
        guard store.usesManagedHostEndpoint, store.allowConnections, store.isConnected,
              !store.state.subscriptionRequired, let features = store.daemonFeatures,
              features.features.contains("local-field-fuel-marks-v1"), let host = features.host,
              store.state.hosts.count == 1, store.state.hosts[0].online,
              store.state.hosts[0].hostId.utf8.elementsEqual(host.utf8) else { return nil }
        return SavedFuelAccess(host: host, field: ScopedSessionsWindowContent.localField)
    }

    private var fieldQuoteAccess: FieldQuoteAccess? {
        guard store.usesManagedHostEndpoint, store.allowConnections, store.isConnected,
              !store.state.subscriptionRequired, let features = store.daemonFeatures,
              features.features.contains("local-forum-quotes-v1"), let host = features.host,
              store.state.hosts.count == 1, store.state.hosts[0].online,
              store.state.hosts[0].hostId.utf8.elementsEqual(host.utf8) else { return nil }
        return FieldQuoteAccess(host: host, supportsOriginSession: features.features.contains("local-forum-quotes-origin-session-v1")) { operation, payload in
            try await CloudHostLinker.runInstalledCLI(arguments: ["field", "quotes", operation.rawValue, "--stdin"],
                                                      input: payload, endpoint: .defaultLocal)
        }
    }
    var body: some View {
        GeometryReader { geo in
            let viewport = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(geo.size.width))

            ZStack(alignment: .topLeading) {
                if model.showsMissions {
                    VaporMissionWorkspace(client: store.client, hosts: store.state.hosts, host: store.state.selectedHostId,
                                          projects: store.state.projects, online: store.isConnected && !store.state.subscriptionRequired, allowFieldReads: store.allowConnections,
                                          seed: model.missionSeed, close: { model.request(.closeMissions, store: store) }) { task in
                        Task { await store.focusTask(task) }
                    }.padding(.top, model.titlebarHeight)
                        .id(ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId))
                } else if model.showsSessionTable {
                    SessionTableView(store: store,
                                     model: model,
                                     close: { model.showsSessionTable = false })
                        .id(model.sessionTableInstance)
                        .padding(.top, model.titlebarHeight)
                } else if model.showsSessionHistory {
                    VaporSessionHistoryView(client: store.client, hosts: store.state.hosts, hostID: store.state.selectedHostId) {
                        model.showsSessionHistory = false
                    }.padding(.top, model.titlebarHeight)
                        .id(SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts))
                } else if viewport == .compact && !model.isMissionPane {
                    compactLayout
                        .environment(\.vaporProjectLabels, VaporAppCoreBridge.shared.labels(for: store.state.filteredTasks, width: Float(geo.size.width)))
                } else {
                    regularLayout(width: geo.size.width, compactMission: viewport == .compact)
                }

                VaporMenuOverlayHost(coordinator: overlayCoordinator)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .environment(\.vaporFieldWindowWidth, geo.size.width)
            .onPreferenceChange(VaporFieldVisible.self) { fieldVisible = $0 }
            .onAppear { model.compactLayout = viewport == .compact }
            .onChange(of: viewport == .compact) { _, compact in model.compactLayout = compact }
        }
        .modifier(MissionNavigationPrompt(store: store, model: model))
        .publicWorkflowNavigation()
        .coordinateSpace(name: "vaporPanel")
        .frame(
            minWidth: MainWindowMetrics.minimumSize.width,
            maxWidth: .infinity,
            minHeight: MainWindowMetrics.minimumSize.height,
            maxHeight: .infinity,
            alignment: .topLeading
        )
        .background(VaporTheme.panelBg)
        .vaporSessionSlots(tasks: store.state.filteredTasks, client: store.allowConnections ? store.client : nil, hostId: store.state.selectedHostId)
        .environment(\.vaporFieldQuoteAccess, fieldQuoteAccess)
        .environment(\.vaporSavedFuelAccess, fuelFieldAccess)
        .environment(\.localHealthComposer, LocalHealthComposer(store: store, model: model))
        .environment(\.vaporMissionHealth, VaporMissionHealth { [store] mission in
            guard let context = LocalHealthContext.mission(mission.id, host: mission.host, mode: store.connectionMode,
                                                           state: store.state, daemonHost: store.daemonFeatures?.host) else { return nil }
            return AnyView(LocalHealthSection(context: context, visible: store.allowConnections && store.isMainWindowOpen))
        })
        .environment(\.vaporBlobSource, store.allowConnections && store.isConnected ? VaporBlobSource(client: store.client, hostId: store.state.selectedHostId) : nil)
        .ignoresSafeArea()
        .onAppear { model.syncSelection(store) }
        .task(id: model.missionGridRead(on: missionScope)) {
            let request = model.missionGridRead(on: missionScope)
            let client = store.client
            await model.readMissionGrid(request, allowed: store.allowConnections) { try await client.missions(host: $0, after: $1) }
        }
        .onChange(of: model.ordered(store).map(\.hostIdentity)) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: model.filter) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: store.visiblePendingDispatches.map(\.id)) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: store.lastDispatch) { _, _ in
            model.followDispatch(store)
        }
        .onChange(of: model.pane) { _, _ in
            overlayCoordinator.dismiss()
        }
    }

    // MARK: - Regular (`>= 620pt`): the grid, and a panel on the right when one is open

    /// The right side shows a session, another pane, the composer when there are no
    /// sessions, or recovery while offline. With none of those the grid fills the window.
    private var showsPanel: Bool {
        model.pane != .sessions || model.panelSelection != nil || model.panelPending(store) != nil
            || !store.isConnected || keepsRecordingEditor || (store.state.filteredTasks.isEmpty && !hasMissionRows)
    }

    /// A session opens beside the grid in equal halves; other panes keep the grid to the
    /// width of one column of cells. A width the person dragged the divider to replaces
    /// both, fitted to the window so neither side drops below its minimum.
    private func gridWidth(_ width: CGFloat) -> CGFloat {
        let opensSession: Bool
        if case .mission = model.pane { opensSession = true } else {
            opensSession = model.pane == .sessions && (model.panelSelection != nil || model.panelPending(store) != nil)
        }
        let columns: CGFloat = fieldVisible && width >= FieldPanelLayout.wideWidth ? 3 : 2
        let automatic = opensSession ? (width / columns).rounded(.down) : MainWindowMetrics.sidebarWidth
        return CGFloat(PaneSplit.gridWidth(chosen: model.chosenGridWidth, automatic: Double(automatic), window: Double(width),
                                           minimumGrid: Double(MainWindowMetrics.sidebarWidth)))
    }

    /// Keep the Mission editor at the same position in the SwiftUI tree
    /// across the breakpoint. Only the sidebar, title, and footer change.
    private func regularLayout(width: CGFloat, compactMission: Bool) -> some View {
        let panel = showsPanel
        let expanded = compactMission || (store.expandedPrompt && model.pane == .newSession)
        let grid = expanded ? 0 : gridWidth(width)
        return HStack(spacing: 0) {
            if !expanded {
                MainSidebarView(store: store, model: model, overlayCoordinator: overlayCoordinator, connected: store.isConnected)
                    .frame(width: panel ? grid : width)
            }

            if panel {
                if !expanded {
                    PaneDivider(width: grid, isChosen: model.chosenGridWidth != nil, topInset: model.titlebarHeight,
                            onChange: { dragged in
                                model.chosenGridWidth = dragged.map {
                                    PaneSplit.gridWidth(chosen: Double($0), automatic: Double($0), window: Double(width),
                                                        minimumGrid: Double(MainWindowMetrics.sidebarWidth))
                                }
                            },
                            onCommit: { model.keepGridWidth() })
                    // Above the panel: the handle lies over the panel's leading edge and takes the drag.
                    .zIndex(1)
                }

                VStack(spacing: 0) {
                    if compactMission { compactTopStrip } else { detailStrip }
                    VaporHairline(subtle: true)
                    banners
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    if compactMission { compactModeBar } else { hintBar }
                }
                .environment(\.vaporProjectLabels, VaporAppCoreBridge.shared.labels(for: store.state.filteredTasks, width: Float(width - grid)))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(VaporTheme.panelBg)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("vapor.panel")
            }
        }
        .animation(reduceMotion ? nil : SessionListMotion.spring, value: panel)
    }

    // MARK: - Compact (`< 620pt`) Single-Column Stack (`Narrow Mac == iOS`)

    private var showsCompactSessionListRoot: Bool {
        model.pane == .sessions && !model.compactShowsDetail && !keepsRecordingEditor
            && !model.showsInitialComposer(store, compact: true)
    }

    private var compactLayout: some View {
        VStack(spacing: 0) {
            if showsCompactSessionListRoot {
                MainSidebarView(
                    store: store,
                    model: model,
                    overlayCoordinator: overlayCoordinator,
                    isCompact: true, connected: store.isConnected
                )
            } else {
                compactTopStrip
                VaporHairline(subtle: true)
                banners
                compactContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            compactModeBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VaporTheme.panelBg)
    }

    // spec[impl ui.button.group-label]
    private var compactTopStrip: some View {
        HStack(spacing: 8) {
            Spacer(minLength: max(0, model.windowButtonsInset - 8))

            if model.compactShowsDetail || model.pane == .newSession {
                Button {
                    model.request(.list(clearSelection: false), store: store)
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                        Text("Back")
                            .font(VaporFont.regular(11.5))
                    }
                    .foregroundStyle(VaporTheme.inkMuted)
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Back to sessions")
                .accessibilityLabel("Back to sessions")
                .accessibilityIdentifier("vapor.compact.back")
            }

            switch model.pane {
            case .mission:
                stripTitle("Mission")
                Spacer(minLength: 4)
            case .sessions:
                // The panel follows the arrows after they rest. Its title and
                // Rex action must describe the session on screen throughout.
                let displayed = store.isConnected && model.compactShowsDetail ? model.panelTask(store) : nil
                if model.compactShowsDetail, let pending = model.panelPending(store) {
                    Text(pending.title)
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if let task = displayed {
                    let title = Text(verbatim: store.display(task).title)
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    // The full project name is also in Details.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            title
                            if !task.project.isEmpty {
                                VaporProjectChip(name: task.project, slot: store.marks.slot(for: task.project), maxWidth: 100)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        title
                    }
                    .summaryRow(task)
                    .summaryDocument(store)
                    .privacySensitive()
                } else {
                    stripTitle(showsComposerInSessions ? "New session" : "Sessions")
                }
                Spacer(minLength: 4)
                if let task = displayed, SessionActions.canOpenInRex(task) {
                    Button("Rex") {
                        Task { await store.focusTask(task) }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .fixedSize()
                    .accessibilityLabel("Open in Rex")
                    .accessibilityIdentifier("vapor.compact.rex")
                }
            case .newSession:
                stripTitle("New session")
                Spacer(minLength: 4)
            case .pool:
                stripTitle("Pool")
                Spacer(minLength: 4)
            case .forum:
                stripTitle("Forum")
                Spacer(minLength: 4)
            case .settings:
                stripTitle("Settings")
                Spacer(minLength: 4)
            }
        }
        .padding(.trailing, 12)
        .frame(height: model.titlebarHeight)
        .background(WindowDragArea())
    }

    @ViewBuilder
    private var compactContent: some View {
        switch model.pane {
        case .pool:
            compactPoolView
        default:
            detail
        }
    }

    private var compactPoolView: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if store.isConnected {
                    AccountsSection(store: store, overlayCoordinator: overlayCoordinator, detailed: true)
                } else {
                    DaemonRecoveryView(store: store, onShowSettings: { model.request(.settings(.general), store: store) })
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var compactModeBar: some View {
        let tasks = store.state.filteredTasks
        return CompactModeBar(store: store, model: model, sessions: tasks.filter { $0.state.isActive }.count,
                              needsYou: tasks.filter(\.needsYou).count,
                              questions: store.forumSnapshot.unansweredOwnerQuestions.count)
    }

    /// A headline can change without changing a badge or the selected tab.
    private struct CompactModeBar: View {
        let store: PoolStore
        let model: MainWindowModel
        let sessions: Int
        let needsYou: Int
        let questions: Int

        var body: some View {
            let selected: VaporSurfaceTab = switch model.pane {
            case .sessions, .newSession, .mission: .sessions
            case .pool: .pool
            case .forum: .forum
            case .settings: .settings
            }
            return VaporSurfaceTabBar(selected: selected, sessions: sessions, needsYou: needsYou, questions: questions) { tab in
                switch tab {
                case .sessions: model.request(.list(clearSelection: true), store: store)
                case .pool: model.request(.pane(.pool), store: store)
                case .forum: model.request(.pane(.forum), store: store)
                case .settings: model.request(.pane(.settings), store: store)
                }
            }
        }
    }

    // MARK: - Strip above the detail (shares the title bar)

    private var showsComposerInSessions: Bool {
        model.showsInitialComposer(store, compact: model.compactLayout)
    }

    private var detailStrip: some View {
        HStack(spacing: 8) {
            switch model.pane {
            case .mission:
                stripTitle("Mission")
                Spacer()
            case .sessions:
                if let pending = model.panelPending(store) {
                    PendingDispatchHeaderView(pending: pending, store: store, model: model)
                } else if store.isConnected, let task = model.panelTask(store) {
                    SessionHeaderView(task: task, store: store, model: model, overlayCoordinator: overlayCoordinator)
                } else {
                    stripTitle(showsComposerInSessions ? "New session" : "Sessions")
                    Spacer()
                }
            case .newSession:
                stripTitle("New session")
                Spacer()
            case .pool:
                stripTitle("Pool")
                Spacer()
            case .forum:
                stripTitle("Forum")
                Spacer()
                Text("@vapor/forum")
                    .font(VaporFont.regular(10.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
            case .settings:
                stripTitle("Settings")
                Spacer()
                Text("Vapor \(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))")
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
        }
        .padding(.leading, store.expandedPrompt && model.pane == .newSession ? max(16, model.windowButtonsInset) : 16)
        .padding(.trailing, 12)
        .frame(height: model.titlebarHeight)
        .background(WindowDragArea())
    }

    private func stripTitle(_ text: String) -> some View {
        Text(text)
            .font(VaporFont.regular(13))
            .foregroundStyle(VaporTheme.ink)
            .padding(.leading, 6)
    }

    // MARK: - Notices

    @ViewBuilder
    private var banners: some View {
        if let notice = store.notice {
            MainNoticeBar(notice: notice) {
                store.dismissNotice()
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        switch model.pane {
        case .mission(let key):
            if model.canShowMission(key, on: missionScope) {
                VaporMissionWorkspace(client: store.client, hosts: store.state.hosts, host: key.host,
                                      projects: store.state.projects, online: store.isConnected && !store.state.subscriptionRequired, allowFieldReads: store.allowConnections,
                                      seed: nil, initialMission: key.id, changed: model.refreshMissions, close: {
                    model.request(.closeMissions, store: store)
                }) { task in Task { await store.focusTask(task) } }
                .id(key)
            } else {
                Text("This Mission is unavailable on the selected host.").foregroundStyle(VaporTheme.inkMuted)
            }
        case .settings:
            MainSettingsView(
                store: store,
                model: model,
                overlayCoordinator: overlayCoordinator,
                canCheckForUpdates: canCheckForUpdates,
                onCheckForUpdates: onCheckForUpdates,
                onQuit: onQuit
            )
        case .pool:
            compactPoolView
        case .forum:
            VaporForumWorkspaceView(
                snapshot: store.forumSnapshot,
                selectedThreadId: $store.selectedForumThreadId,
                filter: $store.forumFilter,
                client: store.allowConnections ? store.client : nil,
                hostId: store.state.selectedHostId, handoff: $store.workspacePageHandoff,
                onAnswerQuestion: { question, answer, keep in
                    await store.answerForumQuestion(question, answer: answer, keepDecision: keep)
                },
                onPostReply: { thread, body in
                    await store.postForumReply(thread: thread, bodyMd: body)
                },
                postActions: { post in
                    AnyView(VStack(alignment: .leading) {
                        if let edit = SessionTableLayout.Proposal.inPost(post.bodyMd) {
                            ForumSessionTableProposal(model: model, proposal: edit).id(post)
                        }
                        ForumPostSessionActions(post: post, store: store, menus: overlayCoordinator)
                    })
                }
            )
            .id(ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId))
            .task(id: ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId, online: store.isConnected)) {
                await store.openForum()
            }
        case .newSession:
            if store.isConnected || keepsRecordingEditor {
                NewSessionView(store: store, model: model, overlayCoordinator: overlayCoordinator, composerID: composerID)
            } else {
                offline
            }
        case .sessions:
            if let pending = model.panelPending(store) {
                PendingDispatchDetailView(pending: pending, store: store, model: model)
            } else if !store.isConnected && !keepsRecordingEditor {
                offline
            } else if let task = model.panelTask(store) {
                VaporFieldDetail(subject: FieldSubject(task, mode: store.client.mode, hosts: store.state.hosts),
                                 client: store.allowConnections && !store.state.subscriptionRequired ? store.client : nil,
                                 projects: store.state.projects) {
                    SessionDetailView(task: task, store: store, model: model)
                }
            } else if store.state.filteredTasks.isEmpty || keepsRecordingEditor {
                NewSessionView(store: store, model: model, overlayCoordinator: overlayCoordinator, composerID: composerID)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No session selected")
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                    Text("Clear the filter to see every session.")
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                }
                .padding(MainWindowMetrics.detailPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private var offline: some View {
        DaemonRecoveryView(store: store, onShowSettings: { model.request(.settings(.general), store: store) })
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, MainWindowMetrics.detailPadding - VaporTheme.horizontalMargin)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Keys

    private typealias Hint = (keys: [KeyChord], label: String)

    /// The composer shows its own send shortcut.
    private var hints: [Hint] {
        let close: Hint = ([VaporShortcut.escape], "Close")
        let back: Hint = ([VaporShortcut.escape], "Back to sessions")
        let newSession: Hint = ([VaporShortcut.newSession], "New session")
        switch model.pane {
        case .mission: return [close, newSession]
        case .sessions:
            if model.panelPending(store) != nil {
                return [close, newSession]
            }
            if showsComposerInSessions {
                return [([VaporShortcut.dictate], "Dictate"), ([VaporShortcut.settings], "Settings")]
            }
            guard store.isConnected, model.panelTask(store) != nil else {
                return [newSession, ([VaporShortcut.filter], "Filter")]
            }
            return [
                ([VaporShortcut.openInRex], "Open in Rex"),
                ([VaporShortcut.previous, VaporShortcut.next], "Browse"),
                ([VaporShortcut.pin], "Pin"),
                close,
                newSession,
            ]
        case .newSession:
            return [([VaporShortcut.dictate], "Dictate"), back]
        case .pool, .forum, .settings:
            return [back, newSession]
        }
    }

    private var hintBar: some View {
        let all = hints
        return VStack(spacing: 0) {
            VaporHairline(subtle: true)
            ViewThatFits(in: .horizontal) {
                ForEach((1...all.count).reversed(), id: \.self) { count in
                    HStack(spacing: 14) {
                        ForEach(Array(all.prefix(count).enumerated()), id: \.offset) { _, item in
                            VaporShortcutHint(keys: item.keys, label: item.label)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .frame(height: 30)
            .background(VaporTheme.footerBg)
        }
        .accessibilityHidden(true)
    }
}

/// A notice across the top of the detail pane, with its actions and a way to close it.
private struct MainNoticeBar: View {
    let notice: VaporNotice
    let onDismiss: () -> Void

    private var tint: Color {
        switch notice.tone {
        case .error: return VaporTheme.err
        case .warning: return VaporTheme.warn
        case .info: return VaporTheme.inkMuted
        case .success: return VaporTheme.ok
        }
    }

    private var glyph: VaporGlyph {
        switch notice.tone {
        case .error: return .error
        case .warning: return .warning
        case .info: return .info
        case .success: return .pass
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VaporGlyphIcon(glyph: glyph, size: 13)
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                Text(notice.message)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.ink.opacity(0.92))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let primary = notice.primaryAction {
                    Button(primary.label) { primary.perform() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                if let secondary = notice.secondaryAction {
                    Button(secondary.label) { secondary.perform() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                Button {
                    onDismiss()
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 11)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss notice")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
            .background(tint.opacity(0.10))
            VaporHairline(subtle: true)
        }
        .accessibilityIdentifier("vapor.main.notice")
    }
}

/// Where a session starts in the main window: the prompt with its controls.
struct NewSessionView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    let composerID: UUID
    @State private var availableHeight: CGFloat = 540

    private var editorHeight: CGFloat? {
        guard store.expandedPrompt else { return nil }
        let controls: CGFloat = store.currentDraft.transcripts.isEmpty ? 138 : 208
        let caption: CGFloat = store.speech.phase == .listening ? 185 : 0
        return max(150, availableHeight - controls - caption)
    }

    var body: some View {
        // Show the editor when changing modes. Late history rows must not move it
        // above the viewport or undo a deliberate scroll into history.
        VaporSmoothScrollView(scrollToTopTrigger: store.expandedPrompt ? 1 : 0, keepsTopVisible: true) {
            VStack(alignment: .leading, spacing: 14) {
                if !store.expandedPrompt, store.state.filteredAccounts.isEmpty {
                    noAccounts
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }

                if !store.expandedPrompt, store.currentDraft.body.isEmpty, !store.state.filteredAccounts.isEmpty {
                    Text("Start with @project to pick a project. Otherwise, Vapor uses your prompt to choose one and opens the session in Rex.")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }

                DispatchBar(
                    store: store,
                    overlayCoordinator: overlayCoordinator,
                    style: .field,
                    expandedHeight: editorHeight,
                    composerID: composerID
                )
                if !store.expandedPrompt {
                    ComposerHistoryHostView(store: store, menus: overlayCoordinator)
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }
            }
            .padding(.horizontal, MainWindowMetrics.detailPadding - VaporTheme.horizontalMargin)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: store.expandedPrompt ? .infinity : MainWindowMetrics.readableWidth + MainWindowMetrics.detailPadding * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { availableHeight = $0 }
    }

    private var noAccounts: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("No harnesses on this host")
                    .font(VaporFont.regular(12.5))
                    .foregroundStyle(VaporTheme.ink)
                Text(store.connectionMode.isLocalLoopback
                     ? "Find your Claude Code, Codex, and Antigravity logins on this Mac."
                     : "Sync harnesses in Vapor on the Mac that runs your sessions.")
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(store.connectionMode.isLocalLoopback ? "Sync harnesses" : "View harnesses") {
                model.request(.settings(.accounts), store: store)
                if store.connectionMode.isLocalLoopback {
                    Task { await store.importLocalAccounts() }
                }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
            .disabled(store.accountSyncOperation != nil || store.verifyingAccount != nil)
            .accessibilityIdentifier("vapor.main.new.syncAccounts")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(shape.fill(VaporTheme.fieldBg))
        .overlay(shape.strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
    }
}

/// Lays chips out left to right, wrapping to the next line when a row is full.
struct MainFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(subviews: subviews, width: width)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let used = rows.map(\.width).max() ?? 0
        return CGSize(width: width.isFinite ? width : used, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews: subviews, width: bounds.width) {
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: bounds.minX + item.x, y: bounds.minY + row.y),
                    proposal: ProposedViewSize(width: item.width, height: row.height)
                )
            }
        }
    }

    private struct Row {
        var y: CGFloat
        var height: CGFloat
        var width: CGFloat
        var items: [(index: Int, x: CGFloat, width: CGFloat)]
    }

    private func arrange(subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row(y: 0, height: 0, width: 0, items: [])
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let itemWidth = min(size.width, width)
            let x = current.items.isEmpty ? 0 : current.width + spacing
            if !current.items.isEmpty, x + itemWidth > width {
                rows.append(current)
                current = Row(y: current.y + current.height + lineSpacing, height: 0, width: 0, items: [])
                current.items.append((index, 0, itemWidth))
                current.width = itemWidth
            } else {
                current.items.append((index, x, itemWidth))
                current.width = x + itemWidth
            }
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty {
            rows.append(current)
        }
        return rows
    }
}
