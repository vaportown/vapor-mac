import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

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

    var body: some View {
        GeometryReader { geo in
            let viewport = VaporAppCoreBridge.shared.viewportClass(widthPoints: Double(geo.size.width))

            ZStack(alignment: .topLeading) {
                if model.showsMissions {
                    VaporMissionWorkspace(client: store.client, hosts: store.state.hosts, host: store.state.selectedHostId,
                                          projects: store.state.projects, online: store.isConnected && !store.state.subscriptionRequired,
                                          seed: model.missionSeed, close: { model.showsMissions = false; model.missionSeed = nil }) { task in
                        Task { await store.focusTask(task) }
                    }.padding(.top, model.titlebarHeight)
                        .id(ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId))
                } else if model.showsSessionHistory {
                    VaporSessionHistoryView(client: store.client, hosts: store.state.hosts, hostID: store.state.selectedHostId) {
                        model.showsSessionHistory = false
                    }.padding(.top, model.titlebarHeight)
                        .id(SessionHistoryScope(client: store.client, hostID: store.state.selectedHostId, hosts: store.state.hosts))
                } else if viewport == .compact {
                    compactLayout
                } else {
                    regularLayout(width: geo.size.width)
                }

                VaporMenuOverlayHost(coordinator: overlayCoordinator)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onAppear { model.compactLayout = viewport == .compact }
            .onChange(of: viewport == .compact) { _, compact in model.compactLayout = compact }
        }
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
        .environment(\.vaporBlobSource, store.allowConnections && store.isConnected ? VaporBlobSource(client: store.client, hostId: store.state.selectedHostId) : nil)
        .ignoresSafeArea()
        .onAppear { model.syncSelection(store) }
        .onChange(of: model.ordered(store).map(\.hostIdentity)) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: model.filter) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: store.pendingDispatches.pending.map(\.id)) { _, _ in
            model.syncSelection(store)
        }
        .onChange(of: store.lastDispatchedTaskId) { _, id in
            guard let id, model.pane == .newSession else { return }
            model.filter = ""
            model.select(id, store: store, pushCompactDetail: true)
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
            || !store.isConnected || store.state.filteredTasks.isEmpty
    }

    /// A session opens beside the grid in equal halves; other panes keep the grid to the
    /// width of one column of cells. A width the person dragged the divider to replaces
    /// both, fitted to the window so neither side drops below its minimum.
    private func gridWidth(_ width: CGFloat) -> CGFloat {
        let opensSession = model.pane == .sessions && (model.panelSelection != nil || model.panelPending(store) != nil)
        let automatic = opensSession ? (width / 2).rounded(.down) : MainWindowMetrics.sidebarWidth
        return CGFloat(PaneSplit.gridWidth(chosen: model.chosenGridWidth, automatic: Double(automatic), window: Double(width),
                                           minimumGrid: Double(MainWindowMetrics.sidebarWidth)))
    }

    private func regularLayout(width: CGFloat) -> some View {
        let panel = showsPanel
        let grid = gridWidth(width)
        return HStack(spacing: 0) {
            MainSidebarView(store: store, model: model, overlayCoordinator: overlayCoordinator)
                .frame(width: panel ? grid : width)

            if panel {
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

                VStack(spacing: 0) {
                    detailStrip
                    VaporHairline(subtle: true)
                    banners
                    detail
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    hintBar
                }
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
        model.pane == .sessions && !model.compactShowsDetail
            && !(store.isConnected && store.state.filteredTasks.isEmpty)
    }

    private var compactLayout: some View {
        VStack(spacing: 0) {
            if showsCompactSessionListRoot {
                MainSidebarView(
                    store: store,
                    model: model,
                    overlayCoordinator: overlayCoordinator,
                    isCompact: true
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

    private var compactTopStrip: some View {
        HStack(spacing: 8) {
            Spacer(minLength: max(0, model.windowButtonsInset - 8))

            if (model.pane == .sessions && model.compactShowsDetail) || model.pane == .newSession {
                Button {
                    model.closePending()
                    model.compactShowsDetail = false
                    model.pane = .sessions
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                        Text("Sessions")
                            .font(VaporFont.regular(11.5))
                    }
                    .foregroundStyle(VaporTheme.inkMuted)
                    .padding(.horizontal, 7)
                    .frame(height: 24)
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
                .accessibilityIdentifier("vapor.compact.back")
            }

            switch model.pane {
            case .sessions:
                if model.compactShowsDetail, let pending = model.panelPending(store) {
                    Text(pending.title)
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if store.isConnected, model.compactShowsDetail, let task = model.selectedTask(store) {
                    Text(store.marks.title(for: task))
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    stripTitle(showsComposerInSessions ? "New session" : "Sessions")
                }
                Spacer(minLength: 4)
                if store.isConnected, model.compactShowsDetail, let task = model.selectedTask(store),
                   SessionActions.canOpenInRex(task)
                {
                    Button("Rex") {
                        Task { await store.focusTask(task) }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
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
                    DaemonRecoveryView(store: store, onShowSettings: { model.showSettings(.general) })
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
        let selected: VaporSurfaceTab = switch model.pane {
        case .sessions, .newSession: .sessions
        case .pool: .pool
        case .forum: .forum
        case .settings: .settings
        }
        return VaporSurfaceTabBar(selected: selected,
                                  sessions: store.state.filteredTasks.filter { $0.state.isActive }.count,
                                  needsYou: store.state.filteredTasks.filter(\.needsYou).count,
                                  questions: store.forumSnapshot.unansweredOwnerQuestions.count) { tab in
            switch tab {
            case .sessions:
                model.closePending()
                model.compactShowsDetail = false
                model.selection = nil
                model.pane = .sessions
            case .pool: model.showPool()
            case .forum: model.showForum()
            case .settings: model.showSettings()
            }
        }
    }

    // MARK: - Strip above the detail (shares the title bar)

    private var showsComposerInSessions: Bool {
        model.pane == .sessions && store.isConnected && store.state.filteredTasks.isEmpty
    }

    private var detailStrip: some View {
        HStack(spacing: 8) {
            switch model.pane {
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
                }
            )
            .id(ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId))
            .task(id: ForumConnection(mode: store.connectionMode, hostId: store.state.selectedHostId, online: store.isConnected)) {
                await store.openForum()
            }
        case .newSession:
            if store.isConnected {
                NewSessionView(store: store, model: model, overlayCoordinator: overlayCoordinator)
            } else {
                offline
            }
        case .sessions:
            if let pending = model.panelPending(store) {
                PendingDispatchDetailView(pending: pending, store: store, model: model)
            } else if !store.isConnected {
                offline
            } else if let task = model.panelTask(store) {
                SessionDetailView(task: task, store: store, model: model)
            } else if store.state.filteredTasks.isEmpty {
                NewSessionView(store: store, model: model, overlayCoordinator: overlayCoordinator)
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
        DaemonRecoveryView(store: store, onShowSettings: { model.showSettings(.general) })
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, MainWindowMetrics.detailPadding - VaporTheme.horizontalMargin)
            .padding(.top, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Keys

    private typealias Hint = (tokens: [VaporKeyToken], label: String)

    /// The composer shows its own ⌘↩.
    private var hints: [Hint] {
        switch model.pane {
        case .sessions:
            if model.panelPending(store) != nil {
                return [([.text("esc")], "Close"), ([.command, .text("N")], "New session")]
            }
            if showsComposerInSessions {
                return [([.command, .text(",")], "Settings")]
            }
            guard store.isConnected, model.panelTask(store) != nil else {
                return [([.command, .text("N")], "New session"), ([.command, .text("K")], "Filter")]
            }
            return [
                ([.shift, .command, .text("R")], "Open in Rex"),
                ([.text("←"), .text("→")], "Browse"),
                ([.command, .text("R")], "Rename"),
                ([.command, .text("P")], "Pin"),
                ([.text("esc")], "Close"),
                ([.command, .text("N")], "New session"),
            ]
        case .newSession:
            return [([.text("esc")], "Back to sessions")]
        case .pool:
            return [([.text("esc")], "Back to sessions"), ([.command, .text("N")], "New session")]
        case .forum:
            return [([.text("esc")], "Back to sessions"), ([.command, .text("N")], "New session")]
        case .settings:
            return [([.text("esc")], "Back to sessions"), ([.command, .text("N")], "New session")]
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
                            hint(item.tokens, item.label)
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

    private func hint(_ tokens: [VaporKeyToken], _ label: String) -> some View {
        HStack(spacing: 5) {
            VaporKeycapGroup(tokens: tokens)
                .fixedSize()
            Text(label)
                .font(VaporFont.regular(10.5))
                .foregroundStyle(VaporTheme.inkSubtle)
                .lineLimit(1)
                .fixedSize()
        }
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

/// Where a session starts in the main window: the prompt with its pickers, and the
/// projects to aim it at.
struct NewSessionView: View {
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if store.state.filteredAccounts.isEmpty {
                    noAccounts
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }

                Text("Say what you want done. Vapor picks a harness with room, opens a pane in Rex and starts the agent there.")
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, VaporTheme.horizontalMargin)

                DispatchBar(
                    store: store,
                    overlayCoordinator: overlayCoordinator,
                    placeholder: "What should the agent do?",
                    showsRule: false
                )

                if !projects.isEmpty {
                    projectChips
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }
            }
            .padding(.horizontal, MainWindowMetrics.detailPadding - VaporTheme.horizontalMargin)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: MainWindowMetrics.readableWidth + MainWindowMetrics.detailPadding * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                model.showSettings(.accounts)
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

    private var projects: [ProjectInfo] {
        let all = store.state.filteredProjects
        let active = all.filter(\.activeRexSession)
        let rest = all.filter { !$0.activeRexSession }
        return Array((active + rest).prefix(12))
    }

    private var projectChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("PROJECT")
                .font(VaporFont.regular(10))
                .tracking(0.8)
                .foregroundStyle(VaporTheme.inkSubtle)

            MainFlowLayout(spacing: 6, lineSpacing: 6) {
                chip(title: "Auto", isActive: false, isSelected: store.selectedProject == nil) {
                    store.selectedProject = nil
                }
                .help("Chosen from an @name in the prompt, or from what the prompt is about")
                ForEach(projects) { project in
                    chip(
                        title: project.name,
                        isActive: project.activeRexSession,
                        isSelected: store.selectedProject == project.name
                    ) {
                        store.selectedProject = project.name
                    }
                    .help(project.path)
                }
            }
        }
        .accessibilityIdentifier("vapor.main.new.projects")
    }

    private func chip(title: String, isActive: Bool, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isActive {
                    Circle().fill(VaporTheme.ok).frame(width: 5, height: 5)
                }
                Text(title)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(isSelected ? VaporTheme.ink : VaporTheme.inkMuted)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? VaporTheme.tabActiveBg : VaporTheme.fieldBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSelected ? VaporTheme.focusRing : VaporTheme.ruleSubtle, lineWidth: isSelected ? 1 : 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
