// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Everything about one session: what it is waiting for, what it was asked, where it runs,
/// and the way into its pane in Rex.
struct SessionDetailView: View {
    let task: TaskRecord
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    var showDetails = false

    /// Return in the grid moves keyboard focus here.
    @FocusState private var hasFocus: Bool
    @State private var reading = VaporReadingPosition()

    private var mark: TaskMark { TaskPresentation.mark(for: task) }

    private var canOpen: Bool { SessionActions.canOpenInRex(task) }

    // A wrapper can switch to another conversation in the same row.
    private struct ReadingScope: Hashable, Sendable {
        let connection: UInt64
        let host: Data?
        let selection: SessionSummaryRequest.Selection

        init?(_ task: TaskRecord, connection: UInt64) {
            guard let selection = SessionSummaryRequest.Selection(task, host: task.hostId ?? "") else { return nil }
            self.connection = connection
            host = task.hostId.map { Data($0.utf8) }
            self.selection = selection
        }
    }

    func document(_ reading: VaporReadingPosition) -> VaporSmoothScrollView<some View> {
        let handleSlotAction = SessionActions.slotHandler(for: task, store: store)
        // The prompt and its links move with this document. Embedded
        // plug-in panels opt back into native hit testing for their own scroll.
        return VaporSmoothScrollView(controller: reading.controller, wheelTargetsViewport: true) {
            VStack(alignment: .leading, spacing: 18) {
                // Track host selection, subscription and disconnection even
                // while details are folded or the live controls are offline.
                let presentation = store.gridPresentation
                let selected = model.selection == task.hostIdentity && model.panelSelection == task.hostIdentity
                let local = store.canReadLocalChapters && store.isMainWindowOpen
                let active = selected && store.allowConnections && store.isMainWindowOpen && store.sessionsCurrent
                    && !store.selectionNeedsSessionList && CompanionMacChoices(presentation).permitsMissionSession(task.hostId)
                let chapters = SessionPanelChapters(task: task, store: store, model: model, local: local,
                                                    active: active, showing: { showingSession })
                VStack(alignment: .leading, spacing: 18) {
                    VaporSessionSlot(.sessionDetailAttentionCard, task: task, onAction: handleSlotAction) {
                        if let attention = task.attention, task.needsYou, task.browserNeed?.primary != true {
                            attentionCard(attention)
                        }
                    }
                    SessionDetailSection {
                        if !task.needsYou && !store.sessionBrowser.tabs(for: task).contains(where: { $0.requestId != nil }) {
                            statusBlock(alongside: chapters.summary)
                        }
                    }
                }
                .sessionForumQuestion(task: task, client: active ? store.client : nil) { [connection = store.connectionGeneration] review in
                    model.request(.answerMission(review, connection: connection), store: store)
                }
                // spec[impl session.live.window]
                SessionRequests(task: task, store: store)
                    .vaporListRow("requests")
                SessionBrowserSection {
                    browser(inDetails: false)
                }
                let source = active ? store.forumSource(for: task) : nil
                SessionDetailSection {
                    if let source {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Started from Forum").font(VaporFont.bold(12))
                            VaporMarkdown(source.bodyMd)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("vapor.session.forumSource")
                        .vaporListRow("forum")
                    }
                }
                if hasPrompt {
                    let prompt = VaporSubmittedPrompt(task.prompt, inConversation: true) { SessionActions.copy($0) }
                    if source == nil { prompt.vaporListRow("prompt") }
                    else { SessionDisclosure("Launch prompt", identifier: "vapor.session.launchPrompt") { prompt }.vaporListRow("prompt") }
                }
                chapters
                SessionDetailSection {
                    let activity = store.state.activity(for: task)
                    if let mount = approvalMount {
                        SessionApprovalControl(mount: mount, decisions: activity.compactMap {
                            if case .approval(let record) = $0.kind { return record }
                            return nil
                        }, nowSecs: activity.isEmpty ? nil : store.nowSecs,
                           current: { approvalMount == mount }).id(mount)
                        .vaporListRow("approvals")
                    }
                    if !activity.isEmpty {
                        SessionActivityView(
                            entries: activity,
                            nowSecs: store.nowSecs,
                            accountLabel: { store.state.accountLabel(for: $0, hostId: task.hostId) }
                        )
                    }
                }
                // Keep the actions that grant access or start work out of
                // the reply path. Existing tabs and requests stay above.
                SessionDisclosure("Session details", identifier: "vapor.session.details", open: showDetails) {
                    SessionDetailSection {
                        if let mount = inputMount, store.isMainWindowOpen,
                           let service = SessionPhoneAccess.local(store, task, mount, visible: {
                               store.isMainWindowOpen && inputMount == mount
                           }) {
                            SessionPhonePanel(service: service).id(mount)
                        }
                        SessionBrowserSection { browser(inDetails: true) }
                    }
                    SessionDetailSection {
                        if let mount = missionMount, model.sessionMissions.panel?.mount != mount {
                            Button(model.sessionMissions.hasMission(mount.target) ? "Open Mission" : "Keep as Mission…") {
                                guard missionMount == mount else { return }
                                model.sessionMissions.open(mount)
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                            .accessibilityIdentifier("vapor.session.mission.open")
                        }
                    }
                    factsBlock(in: presentation)
                }
                .vaporListRow("facts")
                VaporSessionSlot(.sessionDetailBodyCards, task: task, onAction: handleSlotAction)
                    .vaporListRow("body")
                VaporSessionSlot(.sessionDetailFooter, task: task, onAction: handleSlotAction)
                    .vaporListRow("footer")
            }
            .padding(.horizontal, MainWindowMetrics.detailPadding)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: MainWindowMetrics.readableWidth + MainWindowMetrics.detailPadding * 2, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .vaporReadingDocument(reading, scope: ReadingScope(task, connection: store.connectionGeneration))
        }
    }

    @ViewBuilder private func browser(inDetails: Bool) -> some View {
        if showingSession, store.isMainWindowOpen,
           let link = store.sessionBrowser.link(for: task) {
            let tabs = store.sessionBrowser.tabs(for: task)
            if SessionBrowserPanel.needsSessionSpace(task: task, link: link, tabs: tabs) != inDetails {
                let editor = task.acceptsSessionInput ? inputMount.map { store.sessionInputs.editor($0) } : nil
                SessionBrowserPanel(source: store.sessionBrowser, task: task, link: link, editor: editor,
                                    current: { showingSession && store.isMainWindowOpen })
                    .id(link)
                    .vaporListRow("browser")
            }
        } else if !inDetails, task.browserNeed != nil {
            SessionBrowserWait(task: task)
        }
    }

    // spec[impl session.timeline.composer]
    var body: some View {
        SessionConversation {
            document(reading)
                .focusable()
                .focusEffectDisabled()
                .focused($hasFocus)
                .onChange(of: model.panelFocusRequest, initial: true) { _, request in
                    guard request == .session(task.hostIdentity) else { return }
                    hasFocus = true
                    model.panelFocusRequest = nil
                }
        } footer: {
            SessionDetailSection {
                if let panel = model.sessionMissions.panel, panel.mount == missionMount {
                    VaporHairline(subtle: true)
                    SessionMissionControl(editor: panel.editor, current: {
                        model.sessionMissions.panel?.id == panel.id && missionMount == panel.mount
                    }, close: { closeMission(panel.id) }, phoneAccess: phoneAccess(panel))
                        .frame(maxWidth: MainWindowMetrics.readableWidth, alignment: .leading)
                        .padding(.horizontal, MainWindowMetrics.detailPadding)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onDisappear { closeMission(panel.id) }
                        .id(panel.id)
                } else if let mount = inputMount {
                    VaporHairline(subtle: true)
                    SessionInputControl(editor: store.sessionInputs.editor(mount),
                                        boundedFeedback: true,
                                        accepting: task.acceptsSessionInput,
                                        visible: store.isMainWindowOpen,
                                        state: task.state,
                                        current: { store.isMainWindowOpen && inputMount == mount },
                                        openInRex: canOpen ? { Task { await store.focusTask(task) } } : nil)
                        .frame(maxWidth: MainWindowMetrics.readableWidth, alignment: .leading)
                        .padding(.horizontal, MainWindowMetrics.detailPadding)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(mount)
                }
            }
        }
        .modifier(SessionDetailRequests(store: store))
        // Keep the panel's identifier on its container. Passing the
        // identifier down to the children masks controls such as Reply.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.panel.body")
        // A different session starts folded and uncopied.
        .id(task.hostIdentity)
    }

    private var showingSession: Bool {
        model.selection == task.hostIdentity && model.panelSelection == task.hostIdentity && !model.sessionsCovered
    }

    var replyGuidance: String? {
        guard showingSession, store.waitingForReplyUpdate(task) else { return nil }
        if canOpen { return "Reply in Rex until Vapor updates." }
        if task.isTerminalSession { return "Reply in the terminal until Vapor updates." }
        return "Replies need an update. Vapor updates when active work finishes."
    }

    var inputMount: SessionApprovalMount? {
        showingSession ? store.inputMount(task) : nil
    }

    private func phoneAccess(_ panel: SessionMissions.Panel) -> SessionMissionPhone.Access? {
        guard let token = store.cloudToken, store.allowConnections else { return nil }
        let generation = store.connectionGeneration
        @MainActor func current() -> Bool {
            NSApp.isActive && store.allowConnections && store.connectionGeneration == generation &&
                SessionIdentity.same(store.cloudToken, token) &&
                model.sessionMissions.panel?.id == panel.id && missionMount == panel.mount
        }
        return .init(task: task, current: current, owner: {
            try CloudHostLinker.requirePerson()
            guard current() else { throw CancellationError() }
            let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
            guard current() else { throw CancellationError() }
            return owner
        })
    }

    private func closeMission(_ id: UUID) {
        if model.sessionMissions.panel?.id == id { model.sessionMissions.close() }
    }

    var missionMount: SessionMissions.Mount? {
        guard showingSession, model.pane == .sessions, store.isMainWindowOpen,
              let host = store.sessionMissionHost, SessionIdentity.same(host, store.confirmedApprovalHost),
              !store.accountPresentation.subscriptionRequired, (try? CloudHostLinker.requirePerson()) != nil,
              let target = SessionMissionTarget.selected(task, host: host, current: store.state.filteredTasks)
        else { return nil }
        return .init(target: target, window: store.windowToolVisit, support: store.sessionMissionRevision)
    }

    var approvalMount: SessionApprovalMount? {
        guard model.selection == task.hostIdentity, model.panelSelection == task.hostIdentity else { return nil }
        return SessionApprovalMount.selected(task: task, features: store.daemonFeatures,
            managed: store.confirmedApprovalHost != nil, currentTasks: store.state.filteredTasks,
            hostRevision: store.sessionApprovalRevision)
    }

    // MARK: - Needs you

    // A form identifies the session, but has no link to the terminal prompt.
    var terminalDirection: String {
        canOpen ? "Answer in Rex" : "This session runs in a terminal outside Rex. Answer it there."
    }

    private func attentionCard(_ attention: TaskAttention) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .warning, size: 13)
                    .foregroundStyle(VaporTheme.warn)
                Text(attention.kind.label.uppercased())
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.warn)
                Text("· waiting \(VaporTheme.relativeTime(since: attention.sinceSecs, nowSecs: store.nowSecs))")
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkMuted)
            }

            // spec[impl markdown.rich.shared]
            // Never reinterpret the action a permission asks someone to approve.
            if attention.kind == .question {
                VaporMarkdown(attention.message, size: 13)
            } else {
                Text(verbatim: attention.message)
                    .font(VaporFont.regular(13))
                    .foregroundStyle(VaporTheme.ink)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if attention.kind == .permission, let approval = store.state.escalatedApproval(for: task) {
                escalatedApproval(approval)
            }

            HStack(spacing: 8) {
                if canOpen {
                    Button {
                        Task { await store.focusTask(task) }
                    } label: {
                        HStack(spacing: 6) {
                            Text(terminalDirection)
                            VaporKeycapGroup(VaporShortcut.openInRex, highlighted: true)
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityIdentifier("vapor.main.detail.answer")
                } else {
                    Text(terminalDirection)
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(VaporTheme.warn.opacity(0.10)))
        .overlay(alignment: .leading) {
            Rectangle().fill(VaporTheme.warn).frame(width: 2)
        }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.main.detail.attention")
    }

    /// The request itself, and why Vapor did not approve it, so the person can decide
    /// before switching to Rex.
    private func escalatedApproval(_ approval: ApprovalRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ApprovalPresentation.summaryLine(approval, limit: 600))
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink.opacity(0.92))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(VaporTheme.fieldBg))
            if let reason = approval.clientReason, !reason.isEmpty {
                Text("\(approval.provider.displayName) says: \(reason)")
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let rationale = approval.rationale, !rationale.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    VaporMark(size: 12).foregroundStyle(VaporTheme.inkMuted)
                    Text("Left for you: \(rationale)")
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityIdentifier("vapor.main.detail.attention.approval")
    }

    // MARK: - Status

    private var stateWord: String {
        switch mark {
        case .needsYou: return "Needs you"
        case .launching: return "Launching"
        case .working: return store.display(task).activity ?? "Working"
        case .ready: return "Ready"
        case .done: return "Finished"
        case .failed: return "Failed"
        }
    }

    private var stateLine: some View {
        // The detail can stay mounted while recording. Keep its last
        // change time without suggesting a disconnected session is ready.
        let disconnected = store.allowConnections && !store.isConnected
        return HStack(spacing: 7) {
            if disconnected {
                VaporGlyphIcon(glyph: .warning, size: 12)
                    .foregroundStyle(VaporTheme.warn)
                    .frame(width: 14, height: 15)
                    .accessibilityHidden(true)
            } else {
                SessionMarkView(mark: mark)
                    .frame(width: 14, height: 15)
            }
            Text(disconnected ? "Disconnected" : stateWord)
                .font(VaporFont.regular(12.5))
                .foregroundStyle(VaporTheme.ink)
                .modifier(SessionSwitchTransition(switching: !disconnected && store.display(task).isSwitching))
                .layoutPriority(1)
            if task.updatedAtSecs > 0 {
                LiveClock(store: store) { now in
                    let elapsed = VaporTheme.relativeTime(since: task.updatedAtSecs, nowSecs: now)
                    ViewThatFits(in: .horizontal) {
                        Text("Last change · \(elapsed)").fixedSize()
                        Text("· \(elapsed)").accessibilityLabel("Last change \(elapsed)")
                    }
                    .font(VaporFont.regular(11))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkSubtle)
                }
            }
        }
    }

    // Status text flattens line breaks. Compare the original wording too,
    // and keep activity, approvals, landing messages and errors independent.
    static func repeatsResult(_ report: String, for task: TaskRecord, alongside summary: SessionSummary?) -> Bool {
        guard let summary, task.state == .idle || task.state == .exited,
              SessionIdentity.same(task.headline, report),
              SessionDisplay.authoredHeadline(task, status: report) != nil else { return false }
        if SessionIdentity.same(report, summary.replyExcerpt) { return true }
        guard summary.hasDigest else { return false }
        return SessionIdentity.same(report, summary.chapter.summary)
            || SessionIdentity.same(report, summary.latest.summary)
    }

    func statusBlock(alongside summary: SessionSummary? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let visible = !store.allowConnections || (store.isMainWindowOpen && showingSession)
            RecentSessionTools(sample: store.liveToolSample(task, display: store.display(task), visible: visible)) { recent in
                // Keep the observer mounted before the first tool becomes previous.
                VStack(alignment: .leading, spacing: 6) {
                    stateLine
                    if !recent.isEmpty {
                        Text(verbatim: "Recent · " + recent.joined(separator: " · "))
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 21)
                            .accessibilityIdentifier("vapor.session.recentTools")
                    }
                }
            }
            .id(store.windowToolVisit)
            if let report = TaskPresentation.statusText(task), report != stateWord, report != store.display(task).title,
               !Self.repeatsResult(report, for: task, alongside: summary),
               store.sessionsCurrent || !store.allowConnections || mark != .working,
               mark != .ready || report != TaskPresentation.idleStatus {
                let ink = mark == .failed ? VaporTheme.err.opacity(0.9) : VaporTheme.inkMuted
                Group {
                    if let body = SessionDisplay.authoredHeadline(task, status: report) {
                        VaporMarkdown(body.source, size: 12, ink: ink)
                    } else {
                        Text(verbatim: report).font(VaporFont.regular(12))
                    }
                }
                    .foregroundStyle(ink)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 21)
            }
            SessionDetailSection {
                if let replyGuidance {
                    Text(verbatim: replyGuidance)
                        .font(VaporFont.reading(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 21)
                        .accessibilityIdentifier("vapor.session.input.update")
                }
            }
            if !task.state.isActive, hasPrompt {
                Button("Reuse prompt…") {
                    SessionActions.dispatchAgain(task, store: store, model: model)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .help("Open this prompt in the composer for review")
                .padding(.leading, 21)
                .padding(.top, 4)
                .accessibilityIdentifier("vapor.main.detail.again")
            }
        }
    }

    private var hasPrompt: Bool { SessionFacts.hasPrompt(task) }

    // MARK: - Facts

    private func factsBlock(in state: PoolState) -> some View {
        let relay = store.connectionMode.isCloudRelay
        let resolved = TaskModelResolver.resolve(task: task, leases: state.leases,
                                                 accounts: state.accounts, relay: relay)
        let account = TaskModelResolver.account(for: task, in: state.accounts, relay: relay)
        let facts = SessionFacts.facts(
            task: task,
            accountLabel: account.map { $0.label.isEmpty ? $0.id : $0.label },
            modelLabel: resolved.shortLabel,
            hostName: state.hosts.count > 1 ? state.hostName(for: task.hostId) : nil,
            homeDirectory: NSHomeDirectory(),
            nowSecs: store.nowSecs
        )

        return VStack(alignment: .leading, spacing: 0) {
            ForEach(facts) { fact in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(fact.label)
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkSubtle)
                        .frame(width: 84, alignment: .leading)
                    Text(fact.value)
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.ink.opacity(0.9))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(fact.detail ?? fact.value)
                    Spacer(minLength: 4)
                    if fact.label == "Folder" {
                        Button {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: task.cwd)
                        } label: {
                            Text("Show in Finder")
                                .font(VaporFont.regular(10.5))
                                .foregroundStyle(VaporTheme.inkSubtle)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!store.connectionMode.isLocalLoopback)
                        .opacity(store.connectionMode.isLocalLoopback ? 1 : 0)
                    }
                }
                .frame(minHeight: 24)
                if fact.id != facts.last?.id {
                    VaporHairline(subtle: true)
                }
            }
        }
    }
}

/// The chapter and status read the latest reply independently. Publishing
/// or withdrawing a reply leaves the surrounding scroll document in place.
private struct SessionPanelChapters: View {
    let task: TaskRecord
    let store: PoolStore
    let model: MainWindowModel
    let local: Bool
    let active: Bool
    let showing: @MainActor () -> Bool

    var summary: SessionSummary? {
        local || !store.allowConnections ? store.summaries.summary(task) : nil
    }

    var body: some View {
        let summary = self.summary
        if let scope = SessionChapterRequest(task: task, features: store.daemonFeatures, local: local) {
            let check = store.summaries.readerCheck(for: task, active: showing() && NSApp?.isActive == true) {
                [window = store.windowToolVisit, connection = store.connectionGeneration] in
                showing() && model.pane == .sessions && NSApp?.isActive == true &&
                    store.windowToolVisit == window && store.connectionGeneration == connection &&
                    store.isMainWindowOpen && store.canReadLocalChapters && store.sessionsCurrent &&
                    !store.selectionNeedsSessionList
            }
            // The batch follows this conversation. An activity change
            // does not change the chapter the person is reading.
            let revision = scope.tracksSummary && task.state == .working ? 0 : task.updatedAtSecs
            let nearby = (active && showing() && store.isSignedInToCloud ? SharedChapterScope(task) : nil)
                .map { NearbyChapterSelection(store: store, model: model, scope: $0, request: scope,
                                              current: showing) }
            SessionChapterPanel(request: scope, updatedAt: revision, summary: summary, check: check,
                                fallbackTitle: TaskPresentation.title(task))
                .environment(\.nearbyChapterSelection, nearby)
                .id(scope)
                .vaporListRow("chapters")
            if let nearby { ShareChapterHistory(selection: nearby).id(scope) }
        } else if let summary {
            CurrentChapterText(display: SessionChapterDisplay(summary: summary), fallbackTitle: TaskPresentation.title(task),
                               reply: LastReply(summary, request: nil))
                .vaporListRow("chapters")
        }
        if active, SessionSummarySetup.offered(provider: task.provider, host: task.hostId,
                                               localHost: store.confirmedApprovalHost, summary: summary) {
            AutomaticSummarySettings(store: store, sessionProvider: task.provider)
                .id(task.hostIdentity)
                .vaporListRow("summaries")
        }
    }
}

/// The reply and approval controls need the live session list. Observe
/// it in their own bodies so other sessions do not rebuild the prompt
/// and the summary on each activity change.
private struct SessionDetailSection<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// The scroll document can also be mounted without the surrounding window.
/// Read the panel's browser ownership where the content is actually hosted.
private struct SessionBrowserSection<Content: View>: View {
    @Environment(\.conversationShowsBrowser) private var showingBrowser
    @ViewBuilder let content: () -> Content

    var body: some View {
        if !showingBrowser { content() }
    }
}

struct SessionReaderButton: View {
    let title: String
    let expanded: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 11)
                    .accessibilityHidden(true)
                Text(verbatim: title)
            }
            .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

private struct SessionDisclosure<Content: View>: View {
    let title: String
    let identifier: String
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    init(_ title: String, identifier: String, open: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.identifier = identifier
        _expanded = State(initialValue: open)
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SessionReaderButton(title: title, expanded: expanded) { expanded.toggle() }
                .accessibilityIdentifier(identifier)
            if expanded { content() }
        }
    }
}

private struct SessionDetailRequests: ViewModifier {
    let store: PoolStore

    func body(content: Content) -> some View {
        content.sessionRequestUpdates(store, visible: store.isMainWindowOpen)
    }
}

/// Session identity and actions stay above the scrollable panel.
struct SessionHeaderView: View {
    let task: TaskRecord
    @Bindable var store: PoolStore
    @Bindable var model: MainWindowModel
    let overlayCoordinator: VaporOverlayCoordinator
    @Environment(\.vaporSessionSlotProjection) private var slots

    var body: some View {
        // A session’s title comes from the task. Keep the controls mounted
        // while replies change in the reader and its grid card.
        let observe = model.observeReaderLayout
        observe?("headerBodyBegin")
        defer { observe?("headerBodyEnd") }
        let display = SessionDisplay(task)
        return HStack(spacing: 8) {
            if case let .sessionAvatar(id, size, status) = slots.node(.sessionDetailHeaderVisual, task: task) {
                let topic = model.sessionMap.topic(for: task, store: store, model: model)
                VaporSlotRenderer.sessionAvatar(id: id, size: size, status: status, topic: topic,
                                                projectSlot: store.marks.slot(for: task.project))
            } else {
                VaporSessionSlot(.sessionDetailHeaderVisual, task: task)
            }

            // spec[impl session.title.automatic]
            VaporMarkdownPreview(display.titleSource, size: 13, role: .title)
                .foregroundStyle(VaporTheme.ink)
                .lineLimit(2)
                .truncationMode(.tail)
                .help(display.title)
                .accessibilityAddTraits(.isHeader)
                .privacySensitive()
                .accessibilityIdentifier("vapor.main.detail.title")

            OpenInRexButton(task: task, store: store)
                .accessibilityIdentifier("vapor.panel.rex")
            SessionCompletionBell(task: task, store: store, coordinator: overlayCoordinator)

            Spacer(minLength: 8)

            if !task.project.isEmpty {
                VaporProjectChip(name: task.project, slot: store.marks.slot(for: task.project), maxWidth: 180)
            }

            VaporMenuTrigger(
                id: "main.detail.more",
                coordinator: overlayCoordinator,
                minWidth: 190,
                maxWidth: 240,
                alignment: .trailing,
                accessibilityId: "vapor.main.detail.more",
                items: { SessionActions.menuItems(task: task, store: store, model: model) }
            ) { isOpen, isHovered in
                VaporGlyphIcon(glyph: .ellipsis, size: 14)
                    .foregroundStyle(isOpen || isHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                    .frame(width: 28, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isOpen ? VaporTheme.tabActiveBg : (isHovered ? VaporTheme.rowHover : Color.clear))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help("More actions")
            }

            Button {
                model.request(.list(clearSelection: true), store: store)
            } label: {
                VaporGlyphIcon(glyph: .close, size: 12)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .frame(width: 28, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(VaporToolButtonStyle())
            .help("Close (Esc)")
            .accessibilityLabel("Close session panel")
            .accessibilityIdentifier("vapor.panel.close")
        }
    }
}

/// spec[impl session.panel.terminal-button]
/// Keep the terminal action legible beside the title in both window layouts.
struct OpenInRexButton: View {
    let task: TaskRecord
    let store: PoolStore

    var body: some View {
        let canOpen = SessionActions.canOpenInRex(task)
        Button("Rex") {
            Task { await store.focusTask(task) }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize()
        .disabled(!canOpen)
        .accessibilityLabel("Open in Rex")
        .help(canOpen ? "Open in Rex" : "Started outside Rex")
    }
}

/// Preserve both the editor's focus and the reader's scroll position when
/// a reply expands, a host read completes or the latest chapter changes.
struct SessionConversation<Reader: View, Footer: View>: View {
    @ViewBuilder let reader: () -> Reader
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(spacing: 0) {
            reader().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            footer().layoutPriority(1)
        }
    }
}
