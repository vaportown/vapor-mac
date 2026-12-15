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
                .onPreferenceChange(VaporFieldDrafts.self) { model.fieldDrafts = $0 }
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
        Text(model.fieldDrafts.isEmpty ? "Leave this Mission and discard unsaved edits?" : "Discard unsaved edits, including passages and comments?")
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

    @State private var loginScroll = VaporScrollController()
    @State private var fieldVisible = false
    @State private var quoteRecovery = FieldQuoteRecovery()
    @State private var composerID = UUID()

    /// An automatic refresh must not remove the editor that owns the microphone.
    private var keepsRecordingEditor: Bool {
        (store.speech.isRecordingOpen && store.speechComposerID == composerID)
            || store.speechInsertion?.composer == composerID
    }

    private var missionScope: MissionGridScope { MissionGridScope(store) }

    private var workspaceWait: WorkspaceWait? {
        model.workspaceWait(store, restoringField: !quoteRecovery.markers.isEmpty)
    }

    private var workspaceOnline: Bool { model.workspaceConnected(store) && store.canReadMissions && workspaceWait == nil }

    private var waitingView: AnyView? {
        guard let resource = workspaceWait else { return nil }
        let message = switch resource {
        case .hosts: "Waiting for the Mac list."
        case .sessions: "Waiting for the session list."
        case .projects: "Checking project access to restore Field edits."
        }
        let connection = store.connectionGeneration
        return AnyView(VStack(alignment: .leading, spacing: 8) {
            Text(message).font(VaporFont.regular(13))
            Button("Retry") {
                store.retryWorkspace(resource, connection: connection, refresh: store.refreshTasksAndProjects)
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .disabled(store.refreshingWorkspace)
        }.padding(12))
    }

    private var fuelFieldAccess: SavedFuelAccess? {
        guard store.usesManagedHostEndpoint, store.allowConnections, workspaceOnline,
              let features = store.daemonFeatures,
              features.features.contains("local-field-fuel-marks-v1"), let host = features.host,
              store.gridPresentation.hosts.count == 1, store.gridPresentation.hosts[0].online,
              store.gridPresentation.hosts[0].hostId.utf8.elementsEqual(host.utf8) else { return nil }
        return SavedFuelAccess(host: host, field: ScopedSessionsWindowContent.localField)
    }

    private var fieldQuoteAccess: FieldQuoteAccess? {
        guard store.usesManagedHostEndpoint, store.allowConnections, workspaceOnline,
              let features = store.daemonFeatures,
              features.features.contains("local-forum-quotes-v1"), let host = features.host,
              store.gridPresentation.hosts.count == 1, store.gridPresentation.hosts[0].online,
              store.gridPresentation.hosts[0].hostId.utf8.elementsEqual(host.utf8) else { return nil }
        let visit = store.workspaceGeneration
        let connection = store.connectionGeneration
        return FieldQuoteAccess(host: host, supportsOriginSession: features.features.contains("local-forum-quotes-origin-session-v1"),
                                generation: visit, interrupted: { [weak store] in
            guard let store, store.workspaceGeneration == visit,
                  store.workspaceInterrupted || store.connectionGeneration != connection,
                  store.allowConnections, store.usesManagedHostEndpoint, !store.state.subscriptionRequired,
                  let current = store.daemonFeatures, current.features.contains("local-forum-quotes-v1"),
                  SessionIdentity.same(current.host, host) else { return false }
            return true
        }) { operation, payload in
            try await CloudHostLinker.runInstalledCLI(arguments: ["field", "quotes", operation.rawValue, "--stdin"],
                                                      input: payload, endpoint: .defaultLocal)
        }
    }
    var body: some View {
        GeometryReader { geo in
            let viewport = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(geo.size.width))

            ZStack(alignment: .topLeading) {
                if model.showsMissions {
                    VaporMissionWorkspace(client: store.client, hosts: store.missionHosts, host: store.state.selectedHostId,
                                          projects: store.state.projects, online: workspaceOnline, allowFieldReads: store.allowConnections,
                                          seed: model.missionSeed, prompt: store.isChoosingFiles || store.dictationHoldsRelaunch ? nil : store.currentDraft,
                                          answerReview: model.missionAnswer,
                                          answerAuthorized: { [visit = store.missionVisit, connection = store.connectionGeneration,
                                                               target = model.missionAnswer?.id] in
                    guard let host = model.missionAnswer?.host, target == model.missionAnswer?.id else { return false }
                    return model.showsMissions && visit == store.missionVisit && connection == store.connectionGeneration
                        && store.allowConnections && store.isMainWindowOpen && workspaceOnline && !store.selectionNeedsSessionList
                        && CompanionMacChoices(store.state).permitsMissionSession(host)
                }, close: { model.request(.closeMissions, store: store) }) { task in
                        Task { await store.focusTask(task) }
                    }.waiting(waitingView)
                        .padding(.top, model.titlebarHeight)
                        .id(store.missionVisit)
                } else if model.showsSessionHistory {
                    VaporSessionHistoryView(client: store.client, hosts: store.state.hosts, hostID: store.state.selectedHostId) {
                        model.showsSessionHistory = false
                    }.padding(.top, model.titlebarHeight)
                        .id(SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts))
                } else {
                    workspace(width: geo.size.width, compact: viewport == .compact)
                }

                VaporMenuOverlayHost(coordinator: overlayCoordinator)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .environment(\.vaporFieldWindowWidth, geo.size.width)
            .onPreferenceChange(VaporForumBack.self) { model.forumBack = $0 }
            .onPreferenceChange(VaporFieldVisible.self) { fieldVisible = $0 }
            .onAppear { model.compactLayout = viewport == .compact }
            .onChange(of: viewport == .compact) { _, compact in model.compactLayout = compact }
        }
        .transformPreference(VaporFieldDrafts.self) { $0.formUnion(quoteRecovery.markers) }
        .modifier(MissionNavigationPrompt(store: store, model: model))
        .onChange(of: model.showsMissions) { _, _ in quoteRecovery.discard() }
        .onChange(of: model.panelSelection) { _, _ in
            if !model.showsMissions && model.pane == .sessions { quoteRecovery.discard() }
        }
        .onChange(of: store.connectionGeneration, initial: true) { _, _ in model.didDisplayConnection(store) }
        .onChange(of: workspaceOnline && fieldQuoteAccess == nil) { _, denied in
            if denied { quoteRecovery.discard() }
        }
        .onChange(of: store.isConnected) { _, _ in model.pendingNavigation = nil }
        .onChange(of: store.missionVisit) { previous, _ in
            if store.bindsFirstMissionHost(after: previous) { return }
            quoteRecovery.discard()
            model.pendingNavigation = nil
            model.hasMissionInput = false
            model.missionSeed = nil
            model.showsMissions = false
        }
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
        .modifier(SessionUpdates(store: store))
        .environment(overlayCoordinator)
        .environment(\.vaporFieldQuoteAccess, fieldQuoteAccess)
        .environment(\.vaporQuoteRecovery, quoteRecovery)
        .environment(\.vaporSavedFuelAccess, fuelFieldAccess)
        .environment(\.localHealthComposer, LocalHealthComposer(store: store, model: model))
        .environment(\.vaporMissionHealth, VaporMissionHealth { [store] mission in
            guard let context = LocalHealthContext.mission(mission.id, host: mission.host, mode: store.connectionMode,
                                                           state: store.state, daemonHost: store.daemonFeatures?.host) else { return nil }
            return AnyView(LocalHealthSection(context: context, visible: store.allowConnections && store.isMainWindowOpen))
        })
        .environment(\.vaporBlobSource, store.allowConnections && store.isConnected ? VaporBlobSource(client: store.client, hostId: store.gridPresentation.selectedHostId) : nil)
        .ignoresSafeArea()
        .onAppear { model.syncSelection(store) }
        .task(id: model.missionGridRead(on: missionScope)) {
            let request = model.missionGridRead(on: missionScope)
            let client = store.client
            await model.readMissionGrid(request, allowed: store.allowConnections) { try await client.missions(host: $0, after: $1) }
        }
        .onChange(of: store.wakeHosts == nil) { _, finished in
            if finished { model.syncSelection(store) }
        }
        .onChange(of: model.selectionOrder(store)) { _, _ in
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
        .onChange(of: model.showsSessionHistory) { _, shown in if shown { overlayCoordinator.dismiss() } }
        .onChange(of: model.pane) { _, _ in
            quoteRecovery.discard()
            overlayCoordinator.dismiss()
        }
    }

    /// The prompt and grid share a column. Narrow windows replace that column
    /// only when the person chooses a detail, never when the first row arrives.
    private func showsPanel(compact: Bool) -> Bool {
        switch model.pane {
        case .newSession: return false
        case .sessions:
            if compact { return model.compactShowsDetail || model.keepsDetailAtCompactWidth }
            return model.panelSelection != nil || model.panelPending(store) != nil
        case .forum, .apps, .pool, .settings, .mission: return true
        }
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

    private func workspace(width: CGFloat, compact: Bool) -> some View {
        let panel = showsPanel(compact: compact)
        let grid = panel ? (compact ? 0 : gridWidth(width)) : width
        return HStack(spacing: 0) {
            if !compact || !panel {
                VStack(spacing: 0) {
                    let accounts = store.gridPresentation.filteredAccounts
                    MainSidebarView(store: store, model: model, overlayCoordinator: overlayCoordinator,
                                    isCompact: compact, route: store.promptRoute, composerID: composerID,
                                    needsSetup: !accounts.contains { !$0.isPreviousLogin },
                                    status: compact ? nil : .init(store: store, accounts: accounts),
                                    showsComposer: !panel || keepsRecordingEditor)
                    if compact { compactModeBar }
                }
                .frame(width: grid)
            }

            if panel {
                if !compact {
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
                    if compact { compactTopStrip } else { detailStrip }
                    VaporHairline(subtle: true)
                    banners
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    if compact { compactModeBar } else { hintBar }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(VaporTheme.panelBg)
                .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("vapor.panel")
            }
        }
        .environment(\.vaporProjectLabels, SessionGridView.projectLabels(
            store.gridPresentation, marks: store.marks.lookup, archived: model.showsArchive, window: width, grid: grid
        ))
        .animation(reduceMotion ? nil : SessionListMotion.spring, value: panel)
    }

    private var needsWorkspaceBack: Bool {
        switch model.pane {
        case .sessions: model.compactShowsDetail
        // The Mission reader owns its Close button, including while offline.
        case .mission(let key): !model.canShowMission(key, on: missionScope)
        case .newSession, .settings, .forum, .apps, .pool: true
        }
    }

    private var backTitle: String {
        model.pane == .forum && model.forumBack != nil ? "Back to Forum" : "Back to sessions"
    }

    // spec[impl ui.button.group-label]
    private func backButton(compact: Bool) -> some View {
        Button {
            model.back(store: store)
        } label: {
            HStack(spacing: 4) {
                VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                Text("Back")
            }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize()
        .help(backTitle)
        .accessibilityLabel(backTitle)
        .accessibilityIdentifier(compact ? "vapor.compact.back" : "vapor.panel.back")
    }

    // MARK: - Compact (`< 620pt`) Single-Column Stack (`Narrow Mac == iOS`)

    // spec[impl ui.button.group-label]
    private var compactTopStrip: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: max(0, model.windowButtonsInset - 8))

            if needsWorkspaceBack {
                backButton(compact: true)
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
                    stripTitle("Sessions")
                }
                Spacer(minLength: 4)
                if let task = displayed, SessionActions.canOpenInRex(task) {
                    OpenInRexButton(task: task, store: store)
                        .accessibilityIdentifier("vapor.compact.rex")
                }
            case .newSession:
                stripTitle("New session")
                Spacer(minLength: 4)
            case .pool:
                stripTitle("Logins")
                Spacer(minLength: 4)
            case .forum:
                stripTitle("Forum")
                Spacer(minLength: 4)
            case .apps:
                stripTitle("On this device")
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
    private var compactPoolView: some View {
        VaporSmoothScrollView(controller: loginScroll) {
            VStack(alignment: .leading, spacing: 10) {
                if store.isConnected {
                    ProviderLoginsSection(store: store, overlayCoordinator: overlayCoordinator, detailed: true)
                } else {
                    DaemonRecoveryView(store: store, onShowSettings: { model.request(.settings(.general), store: store) })
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .loginViewport(loginScroll)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var compactModeBar: some View { BadgeCounts(store: store, model: model) }

    private struct BadgeCounts: View {
        let store: PoolStore
        let model: MainWindowModel

        var body: some View {
            var active = 0, waiting = 0
            for task in store.state.filteredTasks where task.state.isActive {
                active += 1
                if task.needsYou { waiting += 1 }
            }
            return CompactModeBar(store: store, model: model, sessions: active, needsYou: waiting,
                                  questions: store.forumSnapshot.unansweredOwnerQuestions.count)
        }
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
            case .forum: .forum
            case .pool, .apps, .settings: .settings
            }
            return VaporSurfaceTabBar(selected: selected, sessions: sessions, needsYou: needsYou, questions: questions) { tab in
                switch tab {
                case .sessions: model.request(.list(clearSelection: true), store: store)
                case .pool: model.request(.pane(.pool), store: store)
                case .forum: model.request(.pane(.forum), store: store)
                case .apps: model.request(.pane(.apps), store: store)
                case .settings: model.request(.pane(.settings), store: store)
                }
            }
        }
    }

    // MARK: - Strip above the detail (shares the title bar)

    private var detailStrip: some View {
        HStack(spacing: 8) {
            if model.pane != .sessions && needsWorkspaceBack {
                backButton(compact: false)
            }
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
                    stripTitle("Sessions")
                    Spacer()
                }
            case .newSession:
                stripTitle("New session")
                Spacer()
            case .pool:
                stripTitle("Logins")
                Spacer()
            case .apps:
                stripTitle("On this device")
                Spacer()
            case .forum:
                stripTitle("Forum")
                Spacer()
            case .settings:
                stripTitle("Settings")
                Spacer()
                Text("Vapor \(VaporMacVersion.current) (\(VaporMacVersion.buildNumber))")
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
        }
        .padding(.leading, 16)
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
                VaporMissionWorkspace(client: store.client, hosts: store.missionHosts, host: key.host,
                                      projects: store.state.projects, online: workspaceOnline, allowFieldReads: store.allowConnections,
                                      seed: nil, initialMission: key.id, changed: model.refreshMissions, close: {
                    model.request(.closeMissions, store: store)
                }) { task in Task { await store.focusTask(task) } }
                .waiting(waitingView)
                .id(key)
                .id(store.missionVisit)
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
        case .apps:
            NativeAppsPage(model: model.apps, account: store.spacesAccount)
        case .forum:
            let destination = store.currentForumConnection
            VaporForumWorkspaceView(
                snapshot: store.forumSnapshot,
                selectedThreadId: $store.selectedForumThreadId,
                filter: $store.forumFilter, drafts: store.forumDrafts,
                client: store.allowConnections && (destination.hostId == nil || store.canRefreshForum) ? store.client : nil,
                hostId: destination.hostId, handoff: $store.workspacePageHandoff,
                lastReply: store.lastForumReply,
                readState: store.forumReadState,
                onRetry: {
                    guard destination == store.currentForumConnection else { return }
                    await store.openForum()
                },
                onAnswerQuestion: { question, answer, keep in
                    guard destination == store.currentForumConnection else { return false }
                    return await store.answerForumQuestion(question, answer: answer, keepDecision: keep)
                },
                onPostReply: { thread, body in
                    guard destination == store.currentForumConnection else { return false }
                    return await store.postForumReply(thread: thread, bodyMd: body)
                },
                postActions: { post in
                    AnyView(ForumPostSessionActions(post: post, store: store, menus: overlayCoordinator))
                }
            )
            .windowNavigation()
            .task(id: store.forumRefreshID) {
                guard destination == store.currentForumConnection else { return }
                if case .failed = store.forumReadState { return }
                await store.openForum()
            }
            .id(destination)
        case .newSession: EmptyView()
        case .sessions:
            if let pending = model.panelPending(store) {
                PendingDispatchDetailView(pending: pending, store: store, model: model)
            } else if let waitingView, !keepsRecordingEditor {
                waitingView
            } else if !model.workspaceConnected(store) && !keepsRecordingEditor {
                if store.isConnected { ProgressView() } else { offline }
            } else if let task = model.panelTask(store) {
                VaporFieldDetail(subject: FieldSubject(task, mode: store.client.mode, hosts: store.state.hosts),
                                 client: store.allowConnections && !store.state.subscriptionRequired ? store.client : nil,
                                 projects: store.state.projects) {
                    SessionDetailView(task: task, store: store, model: model)
                }
                .environment(\.vaporFieldRecord, store.sessionsCurrent ? .session(task) : nil)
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
        let back: Hint = ([VaporShortcut.escape], backTitle)
        let newSession: Hint = ([VaporShortcut.newSession], "New session")
        switch model.pane {
        case .mission: return [close, newSession]
        case .sessions:
            if model.panelPending(store) != nil {
                return [close, newSession]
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
        case .pool, .forum, .apps, .settings:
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
struct MainNoticeBar: View {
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


private struct SessionUpdates: ViewModifier {
    let store: PoolStore

    func body(content: Content) -> some View {
        content
            .vaporSessionSlots(tasks: store.state.filteredTasks, client: store.allowConnections ? store.client : nil,
                               hostId: store.state.selectedHostId, visible: store.isMainWindowOpen)
    }
}
