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
            .font(VaporFont.reading(12))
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
            Text(message).font(VaporFont.reading(13))
            Button("Retry") {
                store.retryWorkspace(resource, connection: connection, refresh: store.refreshTasksAndProjects)
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .disabled(store.refreshingWorkspace)
        }.padding(12))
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
                    VaporMissionWorkspace(client: store.client, hosts: store.missionHosts, host: store.accountPresentation.selectedHostId,
                                          projects: store.workspaceProjects, online: workspaceOnline, allowFieldReads: store.allowConnections,
                                          seed: nil, prompt: store.isChoosingFiles || store.dictationHoldsRelaunch ? nil : store.currentDraft,
                                          answerReview: model.missionAnswer,
                                          answerAuthorized: { [visit = store.missionVisit, connection = store.connectionGeneration,
                                                               target = model.missionAnswer?.id] in
                    guard let host = model.missionAnswer?.host, target == model.missionAnswer?.id else { return false }
                    return model.showsMissions && visit == store.missionVisit && connection == store.connectionGeneration
                        && store.allowConnections && store.isMainWindowOpen && workspaceOnline && !store.selectionNeedsSessionList
                        && CompanionMacChoices(store.state).permitsMissionSession(host)
                }, close: { model.request(.closeMissions, store: store) }) { task in
                        Task { await store.focusTask(task) }
                    }.startingBrief(model.missionAnswer == nil)
                        .waiting(waitingView)
                        .padding(.top, model.titlebarHeight)
                        .id(store.missionVisit)
                } else {
                    workspace(size: geo.size, compact: viewport == .compact)
                }

                VaporMenuOverlayHost(coordinator: overlayCoordinator)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onPreferenceChange(VaporForumBack.self) { model.forumBack = $0 }
            .onPreferenceChange(VaporFieldVisible.self) { fieldVisible = $0 }
            .onAppear { model.compactLayout = viewport == .compact }
            .onChange(of: viewport == .compact) { _, compact in model.compactLayout = compact }
            .onChange(of: model.panelSelection) { _, _ in
                if !model.showsMissions && model.pane == .sessions { quoteRecovery.discard() }
            }
        }
        .transformPreference(VaporFieldDrafts.self) { $0.formUnion(quoteRecovery.markers) }
        .modifier(MissionNavigationPrompt(store: store, model: model))
        .onChange(of: model.showsMissions) { _, _ in quoteRecovery.discard() }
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
        .environment(\.markdownLinkPreviews, store.allowConnections ? MarkdownPreviewLoader.shared : nil)
        .environment(\.conversationPanelSource, panelSource)
        .environment(\.panelSizes, model.panelSizes)
        .environment(\.panelLibrary, panelLibrary)
        .environment(\.meetingNotes, store.meetingNotes(.mac))
        .environment(\.missionBrowserSource, missionBrowser)
        .environment(\.missionConversation, missionConversation)
        .environment(\.vaporFieldQuoteAccess, fieldQuoteAccess)
        .environment(\.vaporQuoteRecovery, quoteRecovery)
        .environment(\.vaporBlobSource, store.allowConnections && store.isConnected ? VaporBlobSource(client: store.client, hostId: store.gridPresentation.selectedHostId) : nil)
        .ignoresSafeArea()
        .onAppear { model.syncSelection(store) }
        .task(id: store.isMainWindowOpen && store.allowConnections ? model.missionGridRead(on: missionScope) : nil) {
            guard store.isMainWindowOpen, store.allowConnections else { return }
            let request = model.missionGridRead(on: missionScope)
            let client = store.client
            let read: MissionGrid.Read = { try await client.missions(host: $0, after: $1) }
            await model.readMissionGrid(request, allowed: true, read: read)
            guard !request.workspaceOpen, !request.scope.targets.isEmpty else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard store.isMainWindowOpen, store.allowConnections,
                      request == model.missionGridRead(on: missionScope) else { return }
                await model.missionGrid.refresh(request.scope, read: read)
            }
        }
        .onChange(of: store.wakeHosts == nil) { _, finished in
            if finished { model.syncSelection(store) }
        }
        .onChange(of: model.selectionMembership(store)) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: model.focusedMission(store)) { previous, _ in
            if let previous { overlayCoordinator.dismissGridActions(previous.subject) }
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
            quoteRecovery.discard()
            overlayCoordinator.dismiss()
        }
    }

    /// A session opens beside the grid in equal halves; other panes keep the grid to the
    /// width of one column of cells. A width the person dragged the divider to replaces
    /// both, fitted to the window so neither side drops below its minimum.
    private func gridWidth(_ width: CGFloat, chosen: Double?) -> CGFloat {
        let opensSession: Bool
        if case .mission = model.pane { opensSession = true } else {
            opensSession = model.pane == .sessions && (model.panelSelection != nil || model.panelPending(store) != nil)
        }
        let automatic = opensSession ? (width / 2).rounded(.down) : MainWindowMetrics.sidebarWidth
        return CGFloat(PaneSplit.gridWidth(chosen: chosen, automatic: Double(automatic), window: Double(width),
                                           minimumGrid: Double(MainWindowMetrics.sidebarWidth)))
    }

    // spec[impl session.panel.open]
    private func workspace(size: CGSize, compact: Bool) -> some View {
        let observe = model.observeReaderLayout
        observe?("workspaceBegin")
        defer { observe?("workspaceEnd") }
        let width = size.width
        let panel = model.showsPanel(compact: compact, store: store)
        let key = model.splitKey
        let chosen = model.splitWidth(for: key)
        let grid = panel ? (compact ? 0 : gridWidth(width, chosen: chosen)) : width
        // Open a split reader at its final width. Its outgoing view still
        // knows it was a reader after the selection clears, so give it no
        // removal animation over the restored grid.
        let splitReader = !compact && model.pane == .sessions && model.panelSelection != nil
        // The divider has already chosen both dimensions. Keep the outer
        // stack's minimum and maximum probes out of the incoming reader.
        let readerWidth = max(0, width - grid - PaneDivider.thickness)
        let reveal: AnyTransition = reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)
        return HStack(spacing: 0) {
            if !compact || !panel {
                VStack(spacing: 0) {
                    let accounts = store.accountPresentation.filteredAccounts
                    MainSidebarView(store: store, model: model, overlayCoordinator: overlayCoordinator,
                                    isCompact: compact, route: store.promptRoute, composerID: composerID,
                                    needsSetup: !accounts.contains { !$0.isPreviousLogin },
                                    status: compact ? nil : .init(store: store, accounts: accounts),
                                    showsComposer: !model.showsArchive || keepsRecordingEditor)
                }
                .frame(width: grid, height: splitReader ? size.height : nil)
            }

            if panel && !compact {
                PaneDivider(width: grid, isChosen: chosen != nil, topInset: model.titlebarHeight,
                        onChange: { dragged in
                            model.resizeSplit(dragged.map {
                                PaneSplit.gridWidth(chosen: Double($0), automatic: Double($0), window: Double(width),
                                                    minimumGrid: Double(MainWindowMetrics.sidebarWidth))
                            }, from: grid, for: key)
                        },
                        onCommit: { model.commitSplit(for: key) })
                .id(key)
                // Above the panel: the handle lies over the panel's leading edge and takes the drag.
                .zIndex(1)
            }
            // Keep the panel transition separate from the split. The grid and
            // reader can each fit their final width once and a transaction
            // that disables animations still shows the panel immediately.
            ZStack(alignment: .topLeading) {
                if panel {
                    VStack(spacing: 0) {
                        if fieldVisible && model.pane == .sessions {
                            WindowDragArea().frame(height: model.titlebarHeight)
                        } else if compact { compactTopStrip } else { detailStrip }
                        VaporHairline(subtle: true)
                        banners
                        detail
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        if compact { WorkspaceFooter(store: store, model: model, status: nil) } else { hintBar }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(VaporTheme.panelBg)
                    .transition(splitReader ? .identity : reveal)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("vapor.panel")
                }
            }
            .frame(width: splitReader ? readerWidth : nil, height: splitReader ? size.height : nil,
                   alignment: .topLeading)
            .animation(splitReader ? nil : VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion),
                       value: panel)
        }
        .environment(\.vaporProjectLabels, SessionGridView.projectLabels(
            store.gridPresentation, marks: store.marks.lookup, archived: model.showsArchive, window: width, grid: grid
        ))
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
        model.pane == .forum && model.forumBack != nil ? "Back to Forum" :
            (model.showsArchive ? "Back to Archived" : "Back to sessions")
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
                    VaporMarkdownPreview(pending.titleSource, size: 12.5, role: .title)
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if let task = displayed {
                    let title = VaporMarkdownPreview(SessionDisplay(task).titleSource, size: 12.5, role: .title)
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
                    let _ = model.observeReaderLayout?("headerRequested")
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
                                      projects: store.workspaceProjects, online: workspaceOnline, allowFieldReads: store.allowConnections,
                                      seed: nil, initialMission: key.id, changed: model.refreshMissions, close: {
                    model.request(.closeMissions, store: store)
                }) { task in Task { await store.focusTask(task) } }
                .waiting(waitingView)
                .id(key)
                .id(store.missionVisit)
            } else {
                Text("This Mission is unavailable on the selected host.").font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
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
                readState: store.forumReadState, updateFailed: store.forumUpdateFailed,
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
            .task(id: store.isMainWindowOpen ? store.automaticForumReadID : nil) {
                await store.watchForum(destination, visible: { store.isMainWindowOpen })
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
                VaporFieldDetail(subject: FieldSubject(task, mode: store.client.mode, hosts: store.accountPresentation.hosts),
                                 client: store.allowConnections && !store.accountPresentation.subscriptionRequired ? store.client : nil,
                                 projects: store.workspaceProjects) {
                    SessionScenePanel(task: task, store: store, model: model)
                        .id(task.hostIdentity)
                        .summaryReader(task, store: store)
                }
                .panelBrowser { target in
                    if let link = store.sessionBrowser.link(for: task) {
                        VaporSmoothScrollView {
                            let mount = task.acceptsSessionInput ? store.inputMount(task) : nil
                            SessionBrowserPanel(source: store.sessionBrowser, task: task, link: link,
                                editor: mount.map { store.sessionInputs.editor($0) },
                                current: { store.isMainWindowOpen && model.panelSelection == task.hostIdentity &&
                                    model.selection == task.hostIdentity && !model.sessionsCovered },
                                pinnedTab: target)
                                .padding(12).id(link)
                        }
                    } else {
                        Text("This browser tab is unavailable for the selected session.").font(VaporFont.reading(13)).padding()
                    }
                }
                .recordHeader {
                    if fieldVisible {
                        if model.compactLayout { compactTopStrip } else { detailStrip }
                        VaporHairline(subtle: true)
                    }
                }
                .environment(\.vaporFieldRecord, store.sessionsCurrent ? .session(task) : nil)
                .environment(\.macForumImages, forumImages(for: task))
                .environment(\.panelLayoutSharing, { subject, layout, panel, source, current in
                    AnyView(ShareAppDesign(store: store, model: model, task: task, item: .layout(subject, layout),
                                           panel: panel, source: source, current: current))
                })
                .environment(\.appDesignSharing, { proposal, panel, source, current in
                    AnyView(ShareAppDesign(store: store, model: model, task: task, item: .design(proposal),
                                           panel: panel, source: source, current: current))
                })
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No session selected")
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                    Text("Clear the filter to see every session.")
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkSubtle)
                }
                .padding(MainWindowMetrics.detailPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private var missionConversation: MissionConversation? {
        guard store.isMainWindowOpen, !store.accountPresentation.subscriptionRequired, let host = store.confirmedApprovalHost else { return nil }
        let generation = store.connectionGeneration
        @MainActor func available() -> Bool {
            store.isMainWindowOpen && !store.state.subscriptionRequired && store.connectionGeneration == generation &&
                SessionIdentity.same(store.confirmedApprovalHost, host)
        }
        let schedule = store.cloudToken.map { token in
            MissionConversation.ScheduleShare(owner: {
                try CloudHostLinker.requirePerson()
                guard NSApp.isActive, available(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
                guard NSApp.isActive, available(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                return owner
            }, code: { ShareChapterHistory.render($0) })
        }
        return MissionConversation(host: host, generation: generation, schedule: schedule, available: available) { args, payload in
            guard available() else { throw CancellationError() }
            if args.starts(with: ["mission", "edit"]) { try CloudHostLinker.requirePerson() }
            // The editing helper has a 60-second budget. Give the local CLI
            // time to return its receipt before treating the result as unknown.
            let editing = args == ["mission", "edit", "--json-stdin"]
            let result = try await CloudHostLinker.runInstalledCLI(arguments: args, input: payload,
                                                                   endpoint: .defaultLocal, timeout: .seconds(editing ? 70 : 20))
            guard available() else { throw CancellationError() }
            return result
        } open: { receipt in
            guard available(), SessionIdentity.same(receipt.host, host) else { return false }
            let matches = store.state.filteredTasks.filter { row in
                SessionIdentity.same(row.hostId, host) && SessionIdentity.same(row.id, receipt.task_id) &&
                    (receipt.session_id == nil || SessionIdentity.same(row.sessionId, receipt.session_id))
            }
            guard matches.count == 1, let row = matches.first else { return false }
            model.request(.row(.session(row), fromMenu: false, reveal: true), store: store)
            return true
        }
    }

    private var panelLibrary: PanelLibrary? {
        guard store.isMainWindowOpen, !store.accountPresentation.subscriptionRequired, let host = store.confirmedApprovalHost,
              store.daemonFeatures?.features.contains("conversation-panel-v1") == true else { return nil }
        let generation = store.connectionGeneration
        let links = store.daemonFeatures?.features.contains("links-v1") == true
        let writing = store.daemonFeatures?.features.contains("links-writing-v1") == true
        return PanelLibrary(links: links, host: host, generation: generation, writingPolicy: writing,
                            reading: store.nearbyReading, preview: store.nearbyFiles, pdf: {
            SelectedPDFPreview.read(data: $0, size: .regular, executable: nil)
        }) { [weak store] subject, action, file, data in
            guard let store else { throw CancellationError() }
            @MainActor func allowed() -> Bool {
                store.isMainWindowOpen && !store.state.subscriptionRequired && store.connectionGeneration == generation
                    && SessionIdentity.same(store.confirmedApprovalHost, host) && SessionIdentity.same(subject.host, host)
                    && subject.permits(.local(.defaultLocal), projects: store.state.projects)
                    && store.daemonFeatures?.features.contains("conversation-panel-v1") == true
                    && (action == .files || file != nil || store.daemonFeatures?.features.contains("links-v1") == true)
                    && (action != .confirmLink || (store.nearbyReading.connection(for: subject) != nil && !store.nearbyFiles.sharing))
            }
            try Task.checkCancellation()
            guard allowed() else { throw CancellationError() }
            try CloudHostLinker.requirePerson()
            let args: [String]
            switch action {
            case .files:
                guard data.isEmpty, file.map(PanelFile.validID) != false else { throw CancellationError() }
                args = ["files", "ls", "--json"] + (file.map { ["--after", $0] } ?? [])
            case .cat, .meta:
                guard let file, PanelFile.validID(file), data.isEmpty else { throw CancellationError() }
                args = ["files", action.rawValue, file]
            case .status, .on, .off:
                guard file == nil, data.isEmpty == !writing, links,
                      writing == (store.daemonFeatures?.features.contains("links-writing-v1") == true) else {
                    throw CancellationError()
                }
                args = ["links", action.rawValue] + (writing ? ["--json-stdin"] : [])
            case .confirmLink:
                guard file == nil, links else { throw CancellationError() }
                args = ["links", "read", "--json-stdin"]
            case .read, .search, .list, .forget, .keep, .choices, .save:
                guard file == nil, links else { throw CancellationError() }
                args = ["links", action.rawValue, "--json-stdin"]
            }
            // A nearby reply must fit inside the reader's twelve-second deadline.
            let timeout: Duration = switch action {
            case .confirmLink: .seconds(4)
            case .search: .seconds(75)
            default: .seconds(30)
            }
            let output = try await CloudHostLinker.runInstalledCLI(arguments: args, input: data,
                endpoint: .defaultLocal, timeout: timeout)
            try Task.checkCancellation()
            guard allowed() else { throw CancellationError() }
            if action == .confirmLink { try CloudHostLinker.requirePerson() }
            return output
        }
    }

    private var panelSource: ConversationPanelSource? {
        guard store.isMainWindowOpen, !store.accountPresentation.subscriptionRequired, let host = store.confirmedApprovalHost,
              store.daemonFeatures?.features.contains("conversation-panel-v1") == true else { return nil }
        let generation = store.connectionGeneration
        return ConversationPanelSource(host: host, generation: generation) { subject, edit in
            guard store.isMainWindowOpen, !store.accountPresentation.subscriptionRequired, store.connectionGeneration == generation,
                  SessionIdentity.same(store.confirmedApprovalHost, host) else { throw CancellationError() }
            if edit?.tabs.contains(where: { $0.app == .custom }) == true { try CloudHostLinker.requirePerson() }
            try Task.checkCancellation()
            let payload = try edit.map { try JSONEncoder().encode($0) } ?? ConversationPanel.query(subject)
            let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["panel", edit == nil ? "read" : "set", "--json-stdin"],
                input: payload, endpoint: .defaultLocal)
            guard store.isMainWindowOpen, !store.state.subscriptionRequired, store.connectionGeneration == generation,
                  SessionIdentity.same(store.confirmedApprovalHost, host) else { throw CancellationError() }
            return try ConversationPanel.read(bytes, for: subject)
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
            WindowShortcutRow(observe: model.observeReaderLayout) {
                ForEach(Array(all.enumerated()), id: \.offset) { _, item in
                    ViewThatFits(in: .horizontal) {
                        VaporShortcutHint(keys: item.keys, label: item.label).fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .frame(height: 30)
            .background(VaporTheme.footerBg)
        }
        .accessibilityHidden(true)
    }
}

/// Fit the longest prefix of whole shortcuts. Measure each hint once,
/// even when changing the split moves several hints out of view.
struct WindowShortcutRow: Layout {
    var observe: (@Sendable (String) -> Void)?

    struct Metrics {
        let sizes: [CGSize]
        let prefixes: [CGSize]

        init(_ sizes: [CGSize]) {
            self.sizes = sizes
            var row = CGSize.zero
            prefixes = sizes.enumerated().map { index, size in
                row.width += size.width + (index == 0 ? 0 : 14)
                row.height = max(row.height, size.height)
                return row
            }
        }

        func size(fitting width: CGFloat?) -> CGSize {
            // Keep the first hint as the fallback at the smallest width.
            prefixes.last { $0.width <= (width ?? .infinity) } ?? prefixes.first ?? .zero
        }

        func frame(for index: Int, in bounds: CGRect) -> CGRect {
            // Clipping leaves the omitted hint in the panel's accessibility
            // frame. Select its empty variant and keep it inside the row.
            guard prefixes[index].width <= bounds.width else {
                return CGRect(origin: bounds.origin, size: .zero)
            }
            let size = sizes[index]
            return CGRect(x: bounds.minX + prefixes[index].width - size.width,
                          y: bounds.midY - size.height / 2, width: size.width, height: size.height)
        }
    }

    func makeCache(subviews: Subviews) -> Metrics {
        observe?("shortcutsFitBegin")
        defer { observe?("shortcutsFitEnd") }
        return Metrics(subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) -> CGSize {
        cache.size(fitting: proposal.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Metrics) {
        observe?("shortcutsPlaceBegin")
        defer { observe?("shortcutsPlaceEnd") }
        for (index, hint) in subviews.enumerated() {
            let frame = cache.frame(for: index, in: bounds)
            hint.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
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
                    .font(VaporFont.reading(11.5))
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


struct SessionUpdates: ViewModifier {
    let store: PoolStore
    var menu = false

    func body(content: Content) -> some View {
        content
            .vaporSessionSlots(pool: store.state, client: store.allowConnections ? store.client : nil,
                               visible: menu ? store.isPopoverOpen : store.isMainWindowOpen)
    }
}
