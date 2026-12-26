// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore
import VaporTabLink

/// Both surfaces edit the same draft. A turn leaves the draft only when it gets
/// its own request ID. A lost reply can be checked, never sent a second time.
@MainActor @Observable
final class SessionInput {
    static let feature = DaemonCapabilitySet.sessionInput
    struct Target: Codable, Equatable {
        let subject: SessionApprovalSubject
        let instance, generation: String
    }
    private struct Offer: Decodable {
        let target: Target
        let prompt_revision: UInt64
        let idle: Bool
        let steer_turn: String?
    }
    enum Timing: String, Encodable { case reply, queue, steer }
    struct Intent: Equatable {
        let target: Target
        let promptRevision: UInt64
        let timing: Timing
        let steerTurn: String?
        let edit: UUID
    }
    private struct Send: Encodable {
        let target: Target
        let prompt_revision: UInt64
        let request_id: String
        let timing: Timing
        let steer_turn: String?
        let text: String
    }
    struct Key: Codable, Hashable {
        let subject: SessionApprovalSubject
        let request_id: String
    }
    enum Phase: String, Decodable {
        case queued, submitted, refused, cancelled, expired
        case unknown = "outcome_unknown"
    }
    private struct Receipt: Decodable {
        let request_id: String
        let phase: Phase
    }
    struct Item: Identifiable, Equatable {
        let id: String
        // Keep exactly what the person typed. Never infer an attachment
        // by trimming or parsing a command they may have typed themselves.
        let text: String
        var phase: Phase
        var offerID: UUID?
        var steering = false
        var confirmedByCheck = false
        fileprivate var attachedRequest: String?
        var hasBrowserContext: Bool { attachedRequest != nil }
        var unsettled: Bool { phase == .queued || phase == .unknown }
    }

    private let subject: SessionApprovalSubject
    private let run: SessionApprovalModel.Run
    private let receipts: SessionReplyKeys?
    private(set) var receiptError: String?
    private var offer: Offer?
    private var offerID = UUID()
    private var edit = UUID()
    private var reading: UUID?
    private(set) var readRequest = 0
    private(set) var items: [Item] = []
    // A new confirmation can show a short outgoing message in the open
    // reader. Removing a later receipt cannot promote an older one.
    private var latestSendID: String?
    var submittedReplyID: String? {
        guard let latestSendID, let last = items.last, last.id == latestSendID, last.phase == .submitted else { return nil }
        return latestSendID
    }
    enum Operation: String { case send, status, cancel }
    private struct Request: Equatable {
        let operation: Operation
        let token = UUID()
    }
    private var busy: [String: Request] = [:]
    func operation(_ item: Item) -> Operation? { busy[item.id]?.operation }
    struct FollowUp: Equatable {
        let id: String
        let state: TaskState
    }
    // A manual check can put an older reply back at the front of the queue.
    // Keep the reads already spent with each pending request.
    private struct Schedule {
        var state: TaskState?
        var next = 0
        var blocked = false
    }
    private var schedules: [String: Schedule] = [:]
    private(set) var resumeChecks = 0
    private(set) var sending: String?
    // Keep a correction editable until the host confirms delivery. A later
    // edit, even back to the same text, belongs to a different draft.
    fileprivate private(set) var steeringDraftID: String?
    var draft = "" {
        didSet {
            if !draft.utf8.elementsEqual(oldValue.utf8) {
                edit = UUID()
                steeringDraftID = nil
            }
        }
    }
    private(set) var browserAttachment: SessionBrowserAttachment?
    private var browserCheck: UUID?
    private(set) var browserCheckFailed = false

    var checkingBrowser: Bool { browserCheck != nil }

    /// A point request can start with an empty draft. The editor's revision
    /// changes on every edit and when it reads a different reply prompt.
    var browserIntent: UUID? {
        guard timing != nil, browserAttachment == nil, sending == nil else { return nil }
        return edit
    }

    func attach(_ context: SessionBrowserAttachment) {
        guard browserAttachment == nil, context.belongs(to: subject), context.available else { return }
        browserAttachment = context
        steeringDraftID = nil
        edit = UUID()
    }

    func removeBrowserAttachment() {
        browserCheck = nil
        browserCheckFailed = false
        browserAttachment = nil
        steeringDraftID = nil
        edit = UUID()
    }

    private var replyText: String {
        guard let browserAttachment else { return draft }
        return draft + " " + browserAttachment.reference
    }

    var remainingDraftBytes: Int {
        guard let browserAttachment else { return Self.byteLimit }
        return max(0, Self.byteLimit - 1 - browserAttachment.reference.utf8.count)
    }

    var draftCorrection: String? {
        if browserAttachment != nil {
            let available = remainingDraftBytes
            if draft.utf8.prefix(available + 1).count > available {
                return "Shorten your reply to \(available) bytes or remove the browser context."
            }
        }
        return Self.correction(for: draft)
    }

    init(subject: SessionApprovalSubject, receipts: SessionReplyKeys? = nil, run: @escaping SessionApprovalModel.Run) {
        self.receipts = receipts
        items = receipts?.pending[subject, default: []].map { Item(id: $0, text: "", phase: .unknown) } ?? []
        self.subject = subject
        self.run = run
    }

    private static let byteLimit = SessionInputText.byteLimit
    static func fits(_ text: String) -> Bool { SessionInputText.fits(text) }
    static func valid(_ text: String) -> Bool { SessionInputText.valid(text) }
    static func correction(for text: String) -> String? { SessionInputText.correction(for: text) }

    nonisolated static func isID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var loading: Bool { reading != nil }

    var timing: Timing? {
        guard let offer else { return nil }
        return offer.idle && !items.contains(where: \.unsettled) ? .reply : .queue
    }

    fileprivate var pendingDraftID: String? {
        guard !items.isEmpty, Self.fits(draft) else { return nil }
        let text = replyText
        return items.first { $0.unsettled && ($0.attachedRequest ?? $0.text).utf8.elementsEqual(text.utf8) }?.id
    }

    // A lost reply must keep blocking the same draft after an eviction.
    // Only the request ID goes to disk. A fresh check resolves its status.
    fileprivate func restoreDraft(_ text: String, pendingID: String?, steering: Bool) {
        draft = text
        guard let pendingID else { return }
        if steering { steeringDraftID = pendingID }
        let item = Item(id: pendingID, text: text, phase: .unknown, steering: steering)
        if let index = items.firstIndex(where: { $0.id == pendingID }) {
            items[index] = item
        } else if receipts == nil {
            items.append(item)
        }
    }

    // After relaunch there is no saved text to compare with a retyped draft.
    var needsStatusCheck: Bool { items.contains { $0.phase == .unknown && $0.text.isEmpty } }

    var canSubmit: Bool {
        timing != nil && sending == nil && !draft.isEmpty && !needsStatusCheck &&
            !checkingBrowser && browserAttachment?.available != false &&
            items.filter { $0.phase != .submitted }.count < 8 && pendingDraftID == nil
    }

    private var prompt: Intent? {
        guard let offer, let timing else { return nil }
        return Intent(target: offer.target, promptRevision: offer.prompt_revision, timing: timing,
                      steerTurn: nil, edit: edit)
    }

    var intent: Intent? {
        guard canSubmit, draftCorrection == nil else { return nil }
        return prompt
    }

    /// Text input and Return can both arrive before the next SwiftUI update.
    /// Advance just this field's draft revision on its own keystrokes. Changes
    /// to the offer, timing, browser context or another field need a redraw.
    @MainActor final class Keyboard {
        private let editor: SessionInput
        private var displayed: Intent?

        init(_ editor: SessionInput) {
            self.editor = editor
            displayed = editor.prompt
        }

        func type(_ value: String) {
            let current = displayed == editor.prompt
            editor.draft = value
            if current { displayed = editor.prompt }
        }

        var intent: Intent? { displayed == editor.prompt ? editor.intent : nil }
    }

    // spec[impl session.live.steer]
    // The token names one live turn. A busy prompt alone only permits Queue.
    var offersSteering: Bool {
        guard let offer, !offer.idle, let turn = offer.steer_turn else { return false }
        return Self.isID(turn)
    }

    var steerIntent: Intent? {
        guard offersSteering, let turn = offer?.steer_turn, let intent else { return nil }
        return Intent(target: intent.target, promptRevision: intent.promptRevision, timing: .steer,
                      steerTurn: turn, edit: intent.edit)
    }

    private func matches(_ displayed: Intent) -> Bool {
        displayed == (displayed.timing == .steer ? steerIntent : intent)
    }

    func invalidate() {
        latestSendID = nil
        removeBrowserAttachment()
        reading = nil
        offer = nil
        busy.removeAll()
        schedules.removeAll()
        sending = nil
    }

    private func call<T: Decodable>(_ operation: String, _ body: some Encodable) async throws -> T? {
        let data = try await run(["sessions", "input", operation, "--stdin"],
                                 JSONEncoder().encode(body), .defaultLocal)
        guard data.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    func read(in state: TaskState? = nil,
              onOffer: (() -> Void)? = nil,
              wait: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) },
              while current: () -> Bool) async {
        guard current(), !Task.isCancelled else { return }
        let opening = (state == .working || state == .idle) && offer == nil
            && draft.isEmpty && sending == nil && items.isEmpty
        let id = UUID()
        reading = id
        // Retire a stale press across failed reads, even if a later read returns the same prompt.
        edit = UUID()
        offer = nil
        let initial = edit
        func stillOpening() -> Bool {
            opening && reading == id && edit == initial && !Task.isCancelled && current()
        }
        // The session can appear before its wrapper registers. Only retry a failed
        // read on a blank editor. A malformed response must stay unavailable.
        func readOffer() async -> Offer? {
            do {
                return try await call("read", subject)
            } catch is CancellationError {
                return nil
            } catch let error as URLError where error.code == .timedOut || error.code == .cancelled {
                // The CLI already waited for the host, or the caller closed the read.
                return nil
            } catch {
                guard stillOpening() else { return nil }
                await wait(.seconds(1))
                guard stillOpening() else { return nil }
                let retry: Offer? = try? await call("read", subject)
                return stillOpening() ? retry : nil
            }
        }
        let reply = await readOffer()
        guard reading == id else { return }
        reading = nil
        // The other surface lost its offer when this read began. Only an
        // interrupted latest read can ask it to check the prompt again.
        guard current(), !Task.isCancelled else {
            readRequest &+= 1
            return
        }
        guard let reply, reply.target.subject == subject,
              Self.isID(reply.target.instance), Self.isID(reply.target.generation) else { return }
        offerID = id
        offer = reply
        // This read won the handoff. A later refresh can change its timing.
        onOffer?()

        // The working row can arrive before the wrapper sees a steerable
        // turn. Recheck once without taking Queue away or changing its target.
        if state == .working, !reply.idle, reply.steer_turn == nil {
            func stillWorking() -> Bool {
                offerID == id && offer != nil && sending == nil && !Task.isCancelled && current()
            }
            await wait(.seconds(6))
            guard stillWorking(), let fresh: Offer = try? await call("read", subject),
                  stillWorking(), fresh.target == reply.target, !fresh.idle,
                  fresh.prompt_revision >= reply.prompt_revision,
                  fresh.steer_turn.map(Self.isID) == true else { return }
            offer = fresh
            return
        }

        // An idle row can arrive before the wrapper confirms its empty prompt.
        // Check once after its five-second poll. Keep Queue usable throughout.
        guard state == .idle, !reply.idle, draft.isEmpty, sending == nil,
              !items.contains(where: \.unsettled) else { return }
        let original = edit
        func unchanged() -> Bool {
            guard offerID == id, edit == original, offer != nil else { return false }
            guard current(), !Task.isCancelled else {
                readRequest &+= 1
                return false
            }
            return true
        }
        await wait(.seconds(6))
        guard unchanged() else { return }
        let fresh: Offer? = try? await call("read", subject)
        guard unchanged() else { return }
        offer = fresh?.target == reply.target ? fresh : nil
    }

    func send(_ displayed: Intent, while current: () -> Bool) async {
        guard current(), !Task.isCancelled, matches(displayed) else { return }
        if let browserAttachment {
            // The person may change the draft, switch sessions, or remove the
            // attachment before Browser confirms this document is current.
            let check = UUID()
            browserCheck = check
            browserCheckFailed = false
            let fresh = await browserAttachment.check()
            guard browserCheck == check else { return }
            browserCheck = nil
            guard current(), !Task.isCancelled, matches(displayed) else { return }
            guard fresh else { browserCheckFailed = true; return }
        }
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let request = Send(target: displayed.target, prompt_revision: displayed.promptRevision,
                           request_id: id, timing: displayed.timing, steer_turn: displayed.steerTurn, text: replyText)
        // A quit between issuing the command and receiving its receipt must
        // leave a way to inspect this exact turn. An unsaved turn stays a draft.
        if receipts?.add(Key(subject: subject, request_id: id)) == false {
            receiptError = "Couldn’t save the reply ID. Your draft hasn’t been sent."
            return
        }
        receiptError = nil
        latestSendID = id
        items.removeAll { $0.phase == .submitted }
        let steering = displayed.timing == .steer
        items.append(Item(id: id, text: draft, phase: .unknown, offerID: offerID, steering: steering,
                          attachedRequest: browserAttachment == nil ? nil : request.text))
        if steering {
            steeringDraftID = id
        } else {
            removeBrowserAttachment()
            draft = ""
        }
        sending = id
        await exchange(id, operation: .send, body: request)
        if sending == id { sending = nil }
    }

    func check(_ item: Item, cancel: Bool = false, while current: () -> Bool) async {
        guard current(), !Task.isCancelled, items.contains(item), item.unsettled,
              !cancel || item.phase == .queued,
              busy[item.id] == nil || (cancel && operation(item) == .status) else { return }
        await lookup(item.id, cancel: cancel)
    }

    private func lookup(_ id: String, cancel: Bool = false) async {
        await exchange(id, operation: cancel ? .cancel : .status, body: Key(subject: subject, request_id: id))
    }

    private static let delays = ReplyChecks.seconds

    // A fresh send may lose its receipt before the first status read.
    // An in-flight send or a key restored from disk must wait for its own result or a person.
    private var nextCheck: Item? {
        // A steer can finish before the next queued turn starts. Give it
        // its own bounded receipt checks, then resume the queue's schedule.
        items.first { $0.steering && $0.phase == .unknown && schedules[$0.id] != nil }
            ?? items.first { $0.phase == .queued || ($0.phase == .unknown && schedules[$0.id] != nil) }
    }

    func checksStatus(of item: Item) -> Bool {
        guard let head = nextCheck, head.id == item.id || item.phase == .queued else { return false }
        guard let schedule = schedules[head.id] else { return true }
        return schedule.next < Self.delays.count || operation(head) == .status
    }

    func followUp(in state: TaskState) -> FollowUp? {
        nextCheck.map { FollowUp(id: $0.id, state: state) }
    }

    // Only the first queued reply can reach the prompt. Both windows claim
    // each check here before awaiting the CLI. Closing a view cancels its wait.
    func follow(_ turn: FollowUp, while current: () -> Bool,
                wait: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async {
        guard current(), !Task.isCancelled, let head = nextCheck, head.id == turn.id else { return }
        let id = turn.id
        if schedules[id]?.state != turn.state {
            // The host can report outcome_unknown between claiming a turn
            // and acknowledging it. A state change cannot restart those reads.
            let next = head.phase == .queued ? 0 : schedules[id]?.next ?? 0
            schedules[id] = Schedule(state: turn.state, next: next)
        }
        while let schedule = schedules[id], schedule.next < Self.delays.count {
            guard current(), !Task.isCancelled, schedule.state == turn.state,
                  nextCheck?.id == id else { return }
            let index = schedule.next
            do { try await wait(.seconds(Self.delays[index])) } catch { return }
            guard current(), !Task.isCancelled, schedules[id]?.state == turn.state,
                  let item = nextCheck, item.id == turn.id else { return }
            // The other window can advance the check, or Cancel can race
            // a claim and restart the wait. Follow the shared position.
            guard schedules[id]?.next == index else { continue }
            guard busy[item.id] == nil else {
                schedules[id]?.blocked = true
                return
            }
            schedules[id]?.next = index + 1
            await lookup(item.id)
        }
    }

    private func exchange(_ id: String, operation: Operation, body: some Encodable) async {
        // Cancel can overtake a slow status read. Its late snapshot must not restore the queue.
        let request = Request(operation: operation)
        busy[id] = request
        let reply: Receipt? = try? await call(operation.rawValue, body)
        guard busy[id] == request else { return }
        busy[id] = nil
        // Wake a waiting surface only if a check is due for this same turn.
        // A manual check or a cancellation may have owned the request.
        defer {
            if schedules[id]?.blocked == true {
                schedules[id]?.blocked = false
                resumeChecks &+= 1
            }
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        // A missing status is not a claim. Keep Cancel and the remaining
        // checks until a matching receipt says the wrapper took the turn.
        var phase = reply.flatMap { $0.request_id == id ? $0.phase : nil }
        if items[index].steering {
            // A steer never enters the queue. Treat an impossible receipt
            // like a lost one and check the original request ID.
            if phase != .submitted && phase != .refused { phase = nil }
            if steeringDraftID == id, phase == .submitted {
                removeBrowserAttachment()
                draft = ""
            }
        }
        // A slow queue can use the last check just as the host claims the
        // reply. Give that claim its own time to reach the terminal.
        if items[index].phase == .queued, phase == .unknown {
            var schedule = schedules[id] ?? Schedule()
            if schedule.next == Self.delays.count { schedule.blocked = true }
            schedule.next = 0
            schedules[id] = schedule
        }
        let exhausted = schedules[id]?.next == Self.delays.count
        if operation == .status && phase == nil && (items[index].phase == .queued || !exhausted) { return }
        items[index].phase = phase ?? .unknown
        items[index].confirmedByCheck = phase == .submitted && operation != .send
        if operation == .send && items[index].phase == .unknown {
            schedules[id] = Schedule()
        } else if !items[index].unsettled || (items[index].phase == .unknown && exhausted) {
            schedules[id] = nil
        }
        // An idle prompt may advance without a task state change. Request a
        // fresh read in place, without discarding a later read by the other view.
        let consumedPrompt = offer?.idle == true && (phase == .submitted || phase == .refused || phase == .expired)
        if items[index].offerID == offerID {
            if phase != .queued, operation == .send || consumedPrompt { offer = nil }
            if phase == .submitted, offer == nil, reading == nil { readRequest &+= 1 }
        }
        if !items[index].unsettled { forget(id) }
    }

    private func forget(_ id: String) {
        receiptError = receipts?.remove(Key(subject: subject, request_id: id)) == false
            ? "Couldn’t update this receipt. Check its status again if you reopen Vapor." : nil
    }

    func dismiss(_ item: Item) {
        guard item.phase != .queued, busy[item.id] == nil, items.contains(item) else { return }
        schedules[item.id] = nil
        if item.unsettled { forget(item.id) }
        if latestSendID == item.id { latestSendID = nil }
        items.removeAll { $0 == item }
    }
}

/// The host owns the queue. Keep only the lookup keys, in delivery order.
/// Opening a session after relaunch never sends text or initiates a cancellation.
@MainActor
final class SessionReplyKeys {
    typealias Key = SessionInput.Key
    private let file: URL
    private var readable = true
    private(set) var pending: [SessionApprovalSubject: [String]] = [:]

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: file), data.count <= 1_048_576,
              let keys = try? JSONDecoder().decode([Key].self, from: data),
              keys.count <= 1024, Set(keys).count == keys.count,
              keys.allSatisfy({ key in
                  let target = key.subject
                  return SessionInput.isID(key.request_id) && target.createdAtSecs <= Int64.max
                      && [target.hostID, target.taskID, target.sessionID].allSatisfy(CompletionScope.identifier)
              }) else {
            readable = false
            return
        }
        for key in keys { pending[key.subject, default: []].append(key.request_id) }
    }

    func add(_ key: Key) -> Bool {
        var next = pending
        next[key.subject, default: []].append(key.request_id)
        return save(next)
    }

    func remove(_ key: Key) -> Bool {
        var next = pending
        next[key.subject]?.removeAll { $0 == key.request_id }
        if next[key.subject]?.isEmpty == true { next[key.subject] = nil }
        return save(next)
    }

    // The grid is capped. A missing row may have a live queue, even if
    // another row was removed and the list is below its limit again.
    func retireFinished(in state: PoolState) {
        guard !pending.isEmpty, state.hasCurrentHosts else { return }
        var next = pending
        for task in state.tasks where task.state == .exited || task.state == .failed {
            guard let host = task.hostId, let wrapper = task.sessionId,
                  state.uniqueHost(host)?.online == true else { continue }
            next[.init(hostID: host, taskID: task.id, createdAtSecs: task.createdAtSecs, sessionID: wrapper)] = nil
        }
        if next.count != pending.count { _ = save(next) }
    }

    private func save(_ next: [SessionApprovalSubject: [String]]) -> Bool {
        let keys = next.flatMap { subject, ids in ids.map { Key(subject: subject, request_id: $0) } }
        guard readable, keys.count <= 1024 else { return false }
        do {
            try SessionMarksFile.writePrivately(JSONEncoder().encode(keys), to: file)
            pending = next
            return true
        } catch {
            return false
        }
    }
}

/// Store a draft only for a conversation that someone opens. Both the menu
/// and the window can disappear or change rows while the host is replying.
@MainActor @Observable
final class SessionInputs {
    @ObservationIgnored private var rows: [SessionApprovalSubject: (pid: UInt32, editor: SessionInput)] = [:]
    @ObservationIgnored private var displaced: [(subject: SessionApprovalSubject, pid: UInt32, text: String, pendingID: String?, steering: Bool)] = []
    @ObservationIgnored private var retained: SessionListRevision?
    private let run: SessionApprovalModel.Run
    var expanded: SessionApprovalMount?

    private let receipts: SessionReplyKeys?

    init(file: URL? = nil, run: @escaping SessionApprovalModel.Run = CloudHostLinker.runInstalledCLI) {
        receipts = file.map { SessionReplyKeys(file: $0) }
        self.run = run
    }

    func editor(_ mount: SessionApprovalMount) -> SessionInput {
        if let row = rows[mount.subject], row.pid == mount.pid { return row.editor }
        let editor = SessionInput(subject: mount.subject, receipts: receipts, run: run)
        rows[mount.subject] = (mount.pid, editor)
        return editor
    }

    func invalidate() {
        expanded = nil
        displaced.removeAll()
        for row in rows.values { row.editor.invalidate() }
    }

    func hasReceipts(_ mount: SessionApprovalMount) -> Bool {
        guard let row = rows[mount.subject], row.pid == mount.pid else {
            return receipts?.pending[mount.subject] != nil
        }
        return !row.editor.items.isEmpty
    }

    func retainActive(in state: PoolState) {
        guard !rows.isEmpty || !displaced.isEmpty || receipts?.pending.isEmpty == false,
              state.subscriptionRequired || retained != state.sessionListRevision else { return }
        retained = state.sessionListRevision
        let tasks = state.subscriptionRequired ? [] : state.tasks
        receipts?.retireFinished(in: state)
        func listed(_ subject: SessionApprovalSubject) -> TaskRecord? {
            tasks.first { SessionIdentity.same($0.id, subject.taskID) && SessionIdentity.same($0.hostId, subject.hostID) }
        }
        func matches(_ task: TaskRecord, _ subject: SessionApprovalSubject, _ pid: UInt32) -> Bool {
            task.state.isActive && task.pid == pid && task.createdAtSecs == subject.createdAtSecs
                && SessionIdentity.same(task.sessionId, subject.sessionID)
        }

        // A full list can push a live wrapper out of view. Keep only bounded
        // draft text for this connection. A returning row must read a new offer.
        if state.subscriptionRequired { displaced.removeAll() }
        displaced.removeAll { draft in
            guard let task = listed(draft.subject) else { return false }
            if matches(task, draft.subject, draft.pid) {
                let editor = SessionInput(subject: draft.subject, receipts: receipts, run: run)
                editor.restoreDraft(draft.text, pendingID: draft.pendingID, steering: draft.steering)
                rows[draft.subject] = (draft.pid, editor)
            }
            return true
        }
        for (subject, row) in rows {
            if let task = listed(subject) {
                if matches(task, subject, row.pid) { continue }
            } else if tasks.count == PoolState.maxTrackedTasks, !row.editor.draft.isEmpty,
                      SessionInput.fits(row.editor.draft) {
                if displaced.count == PoolState.maxTrackedTasks { displaced.removeFirst() }
                let pending = row.editor.browserAttachment == nil ? row.editor.pendingDraftID : nil
                displaced.append((subject, row.pid, row.editor.draft, pending,
                                  pending != nil && row.editor.steeringDraftID == pending))
            }
            row.editor.invalidate()
            rows[subject] = nil
            if expanded?.subject == subject { expanded = nil }
        }
    }
}

extension PoolStore {
    // spec[impl naming.compat.features]
    func inputMount(_ task: TaskRecord, listed: Bool = false) -> SessionApprovalMount? {
        guard supportsSessionInput else { return nil }
        return inputTarget(task, listed: listed)
    }

    func waitingForReplyUpdate(_ task: TaskRecord) -> Bool {
        task.acceptsSessionInput && !state.subscriptionRequired && daemonFeatures?.updatePending != nil
            && daemonFeatures?.features.contains(SessionInput.feature) == false
            && inputTarget(task, listed: false) != nil
    }

    private func inputTarget(_ task: TaskRecord, listed: Bool) -> SessionApprovalMount? {
        guard task.createdAtSecs <= Int64.max else { return nil }
        // Mission passes use a private mailbox instead of the session input channel.
        for id in [task.id, task.sessionId ?? ""] where id.hasPrefix("mission-") {
            if SessionInput.isID(String(id.dropFirst("mission-".count))) { return nil }
        }
        // Rendering every menu row must not scan the entire list for each one.
        // At action time require one current match, including the prompt state.
        let matches = listed ? [task] : state.tasks.filter {
            SessionIdentity.same($0.id, task.id) && SessionIdentity.same($0.hostId, task.hostId)
        }
        guard matches.count == 1, let live = matches.first, live.state == task.state,
              live.needsYou == task.needsYou else { return nil }
        return SessionApprovalMount.selected(task: task, features: daemonFeatures,
            managed: confirmedApprovalHost != nil, currentTasks: matches, hostRevision: sessionApprovalRevision)
    }
}
