// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import VaporMacCore
import VaporUI

/// The scene owns geometry and focus. Live permissions, credentials, drafts and
/// pending requests stay with the same objects used by the menu and the panel.
@MainActor
final class SessionBindings {
    private let store: PoolStore
    private let model: MainWindowModel
    private static var serial: UInt64 = 0
    private var cards: [String: (visit: Visit, target: GridMenu.Target)] = [:]
    private let passages = SessionPassages()
    private let earlierTurns = SessionEarlier()
    private var previousSubmission: String?
    private var confirmedSubmission: (id: String, change: UInt64)?
    private var observed: TaskState?
    private var panel: Visit?
    private var field: Field?
    private var sending: UInt64?
    private var refreshed: RefreshKey?
    var observeOfferRead: ((UInt64) -> Void)?
    private var retained: (revision: SessionListRevision, task: TaskRecord)?

    init(store: PoolStore, model: MainWindowModel) {
        self.store = store
        self.model = model
    }

    private static func issue() -> UInt64 {
        serial += 1
        return serial
    }

    private func next() -> UInt64 { Self.issue() }

    // hostIdentity identifies a location in the grid. A different wrapper,
    // account or native conversation can occupy it, even in the same second.
    private struct Source: Equatable {
        let id: String
        let conversation: SessionSummaryRequest.Selection
        let host: Data?
        let connection: UInt64
        let access: UInt64
        let window: UInt64
    }

    private struct Visit {
        let source: Source
        let epoch: UInt64
    }

    private func source(_ task: TaskRecord) -> Source? {
        let state = store.gridPresentation
        guard store.isMainWindowOpen, !model.sessionsCovered, !state.subscriptionRequired,
              !store.allowConnections || (model.workspaceConnected(store) && store.sessionsCurrent &&
                  !store.selectionNeedsSessionList && store.wakeHosts == nil),
              state.selectedHostId == nil || SessionIdentity.same(state.selectedHostId, task.hostId),
              !store.pendingDispatches.hides(task),
              let conversation = SessionSummaryRequest.Selection(task, host: task.hostId ?? "") else { return nil }
        return Source(id: task.hostIdentity, conversation: conversation, host: state.selectedHostId.map { Data($0.utf8) },
                      connection: store.connectionGeneration, access: store.sessionApprovalRevision,
                      window: store.windowToolVisit)
    }

    /// Use the grid's existing per-cell index. A search candidate can supply a
    /// title to the filter without being entitled to a displayed row.
    func card(_ task: TaskRecord) -> VaporScene.Card? {
        let id = task.hostIdentity
        guard let row = model.gridDocument(store)[id], let source = source(row),
              row.sameSurfaceRecord(as: task) else {
            cards[id] = nil
            return nil
        }
        let target = GridMenu.Target(task: row)
        let visit = cards[id].flatMap { $0.visit.source == source && $0.target == target ? $0.visit : nil }
            ?? Visit(source: source, epoch: next())
        cards[id] = (visit, target)
        let (display, entry) = store.gridDisplay(row)
        // A question or pending preview can move the result to the second
        // line. A pull request can occupy that same line on a later frame.
        let latest = entry?.result ?? display.latestTurn ?? ""
        var detail = display.status ?? ""
        var supplement = display.supplement?.text ?? ""
        if let result = entry?.result {
            switch display.supplement {
            case .turn, .reply: supplement = result
            case .report, nil: detail = result
            }
        }
        if display.showingPreview, let pending = entry?.pending {
            detail = (display.prose?.prefix ?? "") + pending
        }
        let motion: VaporScene.Motion? = store.canSweep(row, display: display)
            ? .activity(.init(task: row, active: true), epoch: visit.epoch) : nil
        return VaporScene.Card(id: id, epoch: visit.epoch, title: display.title, project: row.project,
                               status: display.progress ?? SessionMarkView.spokenState(TaskPresentation.mark(for: row)),
                               detail: detail, latestResult: latest, hasProgress: display.progress != nil,
                               titleMotion: motion, showingPreview: display.showingPreview,
                               summaryStatus: display.showingPreview && display.activity == nil,
                               isSwitching: display.isSwitching,
                               needsYou: row.needsYou, supplement: supplement)
    }

    func decoratedCard(_ row: TaskRecord, slots: VaporSessionSlotProjection,
                       map: SessionMap?, activity: SessionScrollActivity?) -> VaporScene.Card? {
        guard var value = card(row) else { return nil }
        let state = store.gridPresentation
        let status = TaskPresentation.mark(for: row)
        value.state = status.rawValue
        value.provider = row.provider.rawValue
        value.model = TaskModelResolver.resolve(task: row, leases: state.leases, accounts: state.accounts,
                                                relay: store.connectionMode.isCloudRelay).shortLabel
        value.host = state.showsSessionHost ? state.hostName(for: row.hostId) ?? "" : ""
        let since = (row.needsYou ? row.attention?.sinceSecs : nil) ?? row.updatedAtSecs
        value.age = VaporTheme.relativeTime(since: since, nowSecs: activity?.displayTime(relativeTo: since) ?? store.nowSecs)
        value.slot = store.marks.slot(for: row.project)
        value.topic = map?.topic(for: row.hostIdentity)
        switch slots.node(.sessionRowLeadingVisual, task: row) {
        case let .sessionAvatar(id, _, status):
            value.visual = .avatar(id: id, status: status.rawValue, topic: value.topic, slot: value.slot)
        case .defaultSlot:
            value.visual = .mark(status.rawValue)
        default:
            return nil
        }
        return value
    }

    func trim(to ids: Set<String>) {
        cards = cards.filter { ids.contains($0.key) }
    }

    // Keep one proven unique row. A single replacement preserves the set of
    // host-qualified IDs even when it reorders the feed. A new list, a missed
    // revision or a handoff requires a fresh uniqueness check.
    private func live(_ id: String, matching listed: TaskRecord, handoff: Bool) -> TaskRecord? {
        let state = store.gridPresentation
        let revision = state.sessionListRevision
        if !handoff, let retained, retained.task.hostIdentity == id {
            if retained.revision == revision { return retained.task }
            if let edit = state.changedSession(since: retained.revision) {
                let task = edit.hostIdentity == id ? edit : retained.task
                self.retained = (revision, task)
                return task
            }
        }
        // The displayed row may lag the feed. Use only its exact key parts
        // to find a unique live row without encoding every other key.
        guard listed.hostIdentity == id else { return nil }
        let tasks = state.tasks
        var index: Int?
        for i in tasks.indices where SessionIdentity.same(tasks[i].id, listed.id)
            && SessionIdentity.same(tasks[i].hostId, listed.hostId) {
            guard index == nil else { return nil }
            index = i
        }
        guard let index else { return nil }
        let row = tasks[index]
        retained = (revision, row)
        return row
    }

    /// Only a currently displayed card can resolve to an action target.
    func resolve(_ card: VaporScene.Card) -> TaskRecord? {
        guard let bound = cards[card.id], bound.visit.epoch == card.epoch,
              let row = live(card.id, matching: bound.target.task, handoff: true), source(row) == bound.visit.source,
              bound.target == GridMenu.Target(task: row),
              GridMenu.isCurrent(row, store: store, model: model) else { return nil }
        return row
    }

    func select(_ card: VaporScene.Card) -> Bool {
        guard let row = resolve(card) else { return false }
        if panel?.source != cards[card.id]?.visit.source { retirePanel() }
        // resolve just ran GridMenu.isCurrent on this actor. Repeating the
        // check in GridMenu.open would project the entire grid again.
        model.request(.row(.session(row), fromMenu: false, reveal: false), store: store)
        return model.panelSelection == card.id && model.selection == card.id && !model.sessionsCovered
    }

    private struct Panel {
        let task: TaskRecord
        let source: Source
        let editor: SessionInput?
    }

    /// A highlighted row can run ahead of the reader and the grid can defer
    /// activity paint. Only the current open panel can own a reply.
    private func current(handoff: Bool = false) -> Panel? {
        guard model.pane == .sessions, model.sessionMissions.panel == nil, model.fieldDrafts.isEmpty,
              let id = model.panelSelection, model.selection == id,
              let listed = model.gridDocument(store)[id], let task = live(id, matching: listed, handoff: handoff),
              let source = source(task), !task.needsYou, task.browserNeed == nil,
              store.sessionRequests[row: Data(task.id.utf8)].isEmpty, store.forumSource(for: task) == nil else { return nil }
        // Older local hosts may serve chapters only through the full reader.
        // A missing row in a supported batch is a withdrawal, never permission
        // to resurrect that chapter from a separate history request.
        if let features = store.daemonFeatures, !source.conversation.canReadBatch(on: features),
           SessionChapterRequest(task: task, features: features, local: store.canReadLocalChapters) != nil {
            return nil
        }
        // A possible tab or an update notice belongs to the full panel. Avoid
        // the Browser ownership scan when projecting this read-only decision.
        let link = BrowserSessionLink(sessionId: task.sessionId, taskId: task.isTerminalSession ? nil : task.id)
        guard !store.sessionBrowser.tabs.contains(where: { $0.link.belongs(to: link) }),
              store.supportsSessionInput || store.daemonFeatures?.updatePending == nil else { return nil }
        let mount = store.inputMount(task, listed: !handoff)
        let editor = mount.map { store.sessionInputs.editor($0) }
        if store.allowConnections && task.state.isActive && editor == nil { return nil }
        if let editor {
            guard task.acceptsSessionInput, !editor.needsStatusCheck, editor.receiptError == nil,
                  editor.browserAttachment == nil,
                  !editor.offersSteering || task.state == .working else { return nil }
            for item in editor.items {
                let sending = item.id == editor.sending && editor.operation(item) == .send
                // The full panel followed this receipt. Keep its confirmation
                // and Dismiss button visible until the next reply or dismissal.
                guard !item.hasBrowserContext, !item.confirmedByCheck,
                      item.phase == .submitted || (sending && item.phase == .unknown) else { return nil }
            }
        }
        return Panel(task: task, source: source, editor: editor)
    }

    func reader() -> VaporScene.Reader? {
        guard let current = current() else {
            retirePanel()
            return nil
        }
        let visit = bind(current)
        guard !needsRecovery(current, visit) else {
            passages.clear()
            earlierTurns.clear()
            field = nil
            return nil
        }
        let task = current.task
        let display = store.display(task)
        let summary = store.canReadLocalChapters || !store.allowConnections ? store.summaries.summary(task) : nil
        let outline = SessionChapterDisplay(summary: summary)
        var result = VaporScene.Reader(id: visit.source.id, epoch: visit.epoch, title: display.title,
                                      status: display.progress ?? SessionMarkView.spokenState(TaskPresentation.mark(for: task)),
                                      isSwitching: display.isSwitching,
                                      launchPrompt: SessionFacts.hasPrompt(task) ? task.prompt : "")
        result.speaker = task.provider.displayName
        // The host may have indexed more turns without returning a live
        // original. Only the verified batch can name the first missing turn.
        if let summary, summary.pendingTurn == nil { result.summaryGap = summary.pendingFrom }
        result.canCheckSummaries = SessionSummaryReview.offered(task, store: store, summary: summary)
        // spec[impl session.title.generated+2] spec[impl session.title.regenerated]
        result.chapterTitle = outline.currentTitle(excluding: display.title)
        if display.showingPreview, display.activity == nil {
            // The preview names its own turn below the completed result.
            result.status = ""
        } else if display.progress == nil, TaskPresentation.mark(for: task) == .ready {
            result.status = ""
        }
        if let reply = summary?.replyTurn {
            result.latest = reply.summary
            result.latestLabel = "Latest reply"
            result.sourceLabel = "Reply preview"
        } else if let turn = outline.latest {
            result.latest = turn.summary
            result.latestLabel = "Latest turn \(turn.turn)"
            result.responseIsSummary = SessionChapters.isGenerated(turn.summary)
            result.sourceLabel = result.responseIsSummary ? "Summary" : result.latestLabel
        } else if outline.preview == nil, let text = SessionDisplay.authoredHeadline(task, status: display.status) {
            result.latest = text.source
            result.latestLabel = "Last result"
            result.sourceLabel = "Last result"
        }
        passages.update(&result, from: summary, in: store.summaries, next: next)
        if let opened = earlierTurns.project(&result, task: task, summary: summary, store: store, model: model, next: next) {
            earlier(result, opened, recheck: true)
        }
        if result.earlier != nil, result.responseIsSummary, let turn = outline.latest {
            result.sourceLabel = "Turn \(turn.turn)  ·  Summary"
        }
        if let opened = passages.originals.project(&result, task: task, summary: summary, store: store,
                                                  visit: model.forumImageVisit, next: next) {
            original(result, opened, recheck: true)
        }
        if let editor = current.editor {
            if editor.sending != nil {
                result.status = "◷ Sending reply"
                result.isSwitching = false
                field = nil
                return result
            }
            // spec[impl session.live.reply] spec[impl session.live.retry]
            // Keep the request ID with the editor. Two confirmed replies
            // can contain the same words and still have distinct receipts.
            if let text = submittedText(current), let id = editor.submittedReplyID {
                if confirmedSubmission?.id != id { confirmedSubmission = (id, next()) }
                result.confirmation = confirmedSubmission?.change
                result.outgoing = text
                result.status = VaporScene.Reader.submittedLabel + (result.status.isEmpty ? "" : " · " + result.status)
            }
        }
        guard let editor = current.editor, refreshed == key(current, visit, editor),
              let token = editor.browserIntent, let timing = editor.timing else {
            field = nil
            return result
        }
        // spec[impl session.live.steer]
        // A second offer may add Steer without changing the draft or the
        // Queue target. Keep the editor and retire the displayed actions.
        let steer = editor.steerIntent
        if field?.editor !== editor || field?.token != token || field?.timing != timing ||
            field?.visit != model.forumImageVisit {
            field = Field(epoch: next(), editor: editor, visit: model.forumImageVisit,
                          keyboard: SessionInput.Keyboard(editor), steer: steer, token: token, timing: timing, edit: next())
        } else if field?.steer != steer || field?.keyboard.intent != editor.intent {
            field?.keyboard = SessionInput.Keyboard(editor)
            field?.steer = steer
            field?.edit = next()
        }
        if let field {
            let queue = timing == .queue
            result.composer = .init(epoch: field.epoch, draft: editor.draft,
                                    placeholder: queue ? "Queue for the next turn" : "Reply to this session",
                                    action: queue ? "Queue" : "Reply",
                                    canSubmit: sending == nil && field.keyboard.intent != nil,
                                    note: editor.draft.isEmpty ? "" : (editor.draftCorrection ?? ""), edit: field.edit)
            result.composer?.byteLimit = editor.remainingDraftBytes
            result.composer?.queues = queue
            result.composer?.steers = editor.offersSteering
        }
        return result
    }

    private func bind(_ current: Panel) -> Visit {
        let state = current.task.state
        if let panel, panel.source == current.source {
            if observed == .working && state != .working { previousSubmission = current.editor?.submittedReplyID }
            observed = state
            return panel
        }
        retirePanel()
        observed = state
        previousSubmission = current.editor?.submittedReplyID
        let visit = Visit(source: current.source, epoch: next())
        panel = visit
        return visit
    }

    private struct Field {
        let epoch: UInt64
        let editor: SessionInput
        let visit: UInt64
        var keyboard: SessionInput.Keyboard
        var steer: SessionInput.Intent?
        var token: UUID?
        let timing: SessionInput.Timing
        var edit: UInt64

        @MainActor func intent(steering: Bool) -> SessionInput.Intent? {
            guard let normal = keyboard.intent else { return nil }
            if !steering { return normal }
            return steer == editor.steerIntent ? steer : nil
        }
    }

    // The shared editor's token changes on a read or any edit, including a
    // change on another surface back to the very same bytes.
    private func validated(_ reader: VaporScene.Reader, handoff: Bool = false) -> Field? {
        guard sending == nil, let panel, reader.id == panel.source.id, reader.epoch == panel.epoch,
              let composer = reader.composer, let field, composer.epoch == field.epoch,
              field.visit == model.forumImageVisit, composer.edit == field.edit,
              let current = current(handoff: handoff), current.source == panel.source,
              current.editor === field.editor, refreshed == key(current, panel, field.editor),
              field.token != nil, field.token == field.editor.browserIntent,
              field.editor.timing == field.timing, SessionIdentity.same(composer.draft, field.editor.draft) else { return nil }
        return field
    }

    func edit(_ reader: VaporScene.Reader, text: String) -> Bool {
        guard var field = validated(reader) else { return false }
        field.keyboard.type(text)
        if field.token != field.editor.browserIntent {
            field.token = field.editor.browserIntent
            field.steer = field.editor.steerIntent
            field.edit = next()
            self.field = field
        }
        return true
    }

    func submit(_ reader: VaporScene.Reader, steering: Bool = false) -> Bool {
        guard reader.composer?.canSubmit == true, !steering || reader.composer?.steers == true,
              let field = validated(reader, handoff: true),
              let intent = field.intent(steering: steering) else { return false }
        let request = next()
        sending = request
        Task { [weak self] in
            guard let self, sending == request else { return }
            sending = nil
            await field.editor.send(intent) {
                self.validated(reader, handoff: true)?.intent(steering: steering) == intent
            }
        }
        return true
    }

    struct RefreshKey: Hashable, Sendable {
        let epoch: UInt64
        let state: TaskState
        let request: Int
    }

    private func key(_ current: Panel, _ visit: Visit, _ editor: SessionInput) -> RefreshKey {
        RefreshKey(epoch: visit.epoch, state: current.task.state, request: editor.readRequest)
    }

    // A completed read with no valid offer needs Check session and Open in
    // Rex. Leave retry and receipt recovery with SessionInputControl.
    private func needsRecovery(_ current: Panel, _ visit: Visit) -> Bool {
        guard let editor = current.editor, refreshed == key(current, visit, editor),
              editor.sending == nil else { return false }
        return !editor.loading && editor.timing == nil
    }

    /// Observe the same read trigger as SessionInputControl. Typing must
    /// never cause another host read or a new editing offer.
    func refreshKey() -> RefreshKey? {
        guard let current = current(), let editor = current.editor else { return nil }
        let visit = bind(current)
        return needsRecovery(current, visit) ? nil : key(current, visit, editor)
    }

    func refresh(onOffer: (() -> Void)? = nil) async {
        guard !Task.isCancelled, sending == nil, let current = current(handoff: true),
              let editor = current.editor, editor.sending == nil else { return }
        let visit = bind(current)
        let read = key(current, visit, editor)
        if needsRecovery(current, visit) || (refreshed == read && editor.loading) { return }
        refreshed = read
        field = nil
        let report = observeOfferRead
        await editor.read(in: current.task.state, onOffer: {
            report?(visit.epoch)
            onOffer?()
        }) {
            guard self.panel?.epoch == visit.epoch, let live = self.current(handoff: true) else { return false }
            return live.source == current.source && live.task.state == current.task.state && live.editor === editor
        }
    }

    var readEarlier: SessionEarlier.Read = { try await SessionChapterPanel.read($0) }
    var earlierActive: @MainActor () -> Bool = { NSApp?.isActive == true }
    var earlierRead: Task<Void, Never>? { earlierTurns.pending }

    // spec[impl session.live.revocation] spec[impl summary.reader.recovery]
    func earlier(_ reader: VaporScene.Reader, _ control: VaporScene.Earlier, recheck: Bool = false) {
        let id = reader.id, epoch = reader.epoch
        guard reader.earlier == control else { return }
        earlierTurns.activate(control, recheck: recheck, next: Self.issue, read: readEarlier) { [weak self] in
            guard let self, earlierActive(), let panel, panel.epoch == epoch, panel.source.id == id,
                  let live = current(handoff: true), live.source == panel.source,
                  !needsRecovery(live, panel) else { return nil }
            return earlierTurns.revision(id, summary: store.summaries.summary(live.task), store: store,
                                         visit: model.forumImageVisit)
        }
    }

    var readOriginal: SessionOriginals.Read = { try await OriginalReplyView.fetch($0, timeout: $1) }
    var originalActive: @MainActor () -> Bool = { NSApp?.isActive == true }
    var originalRead: Task<Void, Never>? { passages.originals.pending }

    private func originalRevision(_ id: String) -> UInt64? {
        guard passages.originals.visit == model.forumImageVisit, originalActive(), store.canReadLocalChapters,
              let host = store.confirmedApprovalHost, let features = store.daemonFeatures,
              SessionIdentity.same(features.host, host), features.features.contains("history-turn-original-v1") else { return nil }
        let check = store.summaries.readerCheck(for: id, active: true)
        return check.eligible ? check.revision : nil
    }

    // spec[impl summary.reader.disclosure] spec[impl session.live.revocation]
    func original(_ reader: VaporScene.Reader, _ control: VaporScene.Original, recheck: Bool = false) {
        let id = reader.id, epoch = reader.epoch, parent = control.parent
        guard reader.originals.contains(control), reader.responseText === parent || reader.completed?.passage === parent else { return }
        let current: @MainActor () -> UInt64? = { [weak self] in
            guard let self, panel?.epoch == epoch, panel?.source.id == id,
                  let revision = originalRevision(id), permits(parent) else { return nil }
            return revision
        }
        guard let revision = current() else { return }
        passages.originals.activate(control, revision: revision, recheck: recheck, next: next, read: readOriginal, current: current)
    }

    private func submittedText(_ current: Panel) -> String? {
        // bind retires the submission on completion. Copy can arrive first.
        guard observed != .working || current.task.state == .working,
              let editor = current.editor, editor.sending == nil, let id = editor.submittedReplyID,
              id != previousSubmission, let item = editor.items.last, item.id == id else { return nil }
        return item.text
    }

    // spec[impl session.live.revocation]
    /// The opening request, last result and submitted reply come from the
    /// session itself. They do not require permission to read chapters.
    func permitsCopy(_ node: VaporScene.Node, in reader: VaporScene.Target) -> Bool {
        guard let panel, reader.session == panel.source.id, reader.epoch == panel.epoch else { return false }
        if let passage = node.passage { return permits(passage) }
        guard let current = current(handoff: true), current.source == panel.source,
              !needsRecovery(current, panel) else { return false }
        let task = current.task
        let summary = store.canReadLocalChapters || !store.allowConnections ? store.summaries.summary(task) : nil
        switch node.id {
        case "prompt", "outgoing":
            guard !SessionIdentity.same(summary?.pendingTurn?.request, node.text) else { return false }
            if node.id == "prompt" { return SessionFacts.hasPrompt(task) && SessionIdentity.same(task.prompt, node.text) }
            return SessionIdentity.same(submittedText(current), node.text)
        case "response":
            guard summary?.replyTurn == nil, summary?.hasDigest != true, summary?.pendingTurn == nil,
                  let result = SessionDisplay.authoredHeadline(task, status: store.display(task).status) else { return false }
            return SessionIdentity.same(result.source, node.text)
        case "reader.title":
            return SessionIdentity.same(store.display(task).title, node.text)
        default:
            return true
        }
    }

    /// Re-read through the live handoff path even when a pending display
    /// callback has not yet retired the old paragraph or its disclosure.
    func permits(_ passage: VaporScene.Passage, target: VaporScene.Target? = nil) -> Bool {
        guard let panel else { return false }
        if let target {
            guard target.intent == .action("review"), target.edit == passage.revision,
                  panel.epoch == target.epoch, panel.source.id == target.session else { return false }
        }
        guard let current = current(handoff: true), current.source == panel.source,
              !needsRecovery(current, panel), store.canReadLocalChapters || !store.allowConnections else { return false }
        let summary = store.summaries.summary(current.task)
        if passages.permits(passage, owner: panel.epoch, summary: summary) { return true }
        if earlierActive(), let revision = earlierTurns.revision(panel.source.id, summary: summary, store: store,
                                                                visit: model.forumImageVisit),
           earlierTurns.permits(passage, revision: revision) { return true }
        guard let revision = originalRevision(panel.source.id),
              let parent = passages.originals.parent(of: passage, revision: revision) else { return false }
        return passages.permits(parent, owner: panel.epoch, summary: summary)
    }

    private func retirePanel() {
        passages.clear()
        earlierTurns.clear()
        panel = nil
        previousSubmission = nil
        confirmedSubmission = nil
        observed = nil
        retained = nil
        refreshed = nil
        field = nil
        sending = nil
    }

    func detach() {
        retirePanel()
        cards.removeAll()
    }
}
