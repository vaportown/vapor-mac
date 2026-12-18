// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import Observation
import VaporMacCore

private extension ForumQuestion {
    func matchesReference(_ id: String?, project: String) -> Bool {
        SessionIdentity.same(self.id, id) && SessionIdentity.same(self.project, project)
    }
}

extension MissionCommand {
    var retryTitle: String {
        switch action.kind {
        case .create: "Retry creating Mission"
        case .edit: "Retry saving brief"
        case .pause: "Retry pausing Mission"
        case .resume: "Retry resuming Mission"
        case .end: "Retry ending Mission"
        case .wake: "Retry waking Mission"
        case .signal: "Retry sending event"
        case .grant: "Retry adding " + (action.microfuel.map(MissionFuel.format) ?? "") + " fuel"
        case .disableSpareCapacity: "Retry removing capacity condition"
        }
    }
}

extension MissionWake {
    // The host reserves this namespace for replies to an outstanding request.
    var waitsForReply: Bool { kind == .event && key?.hasPrefix("vapor.request.v1/") == true }

    var signalKey: String? {
        guard kind == .event, let key, Self.validEventPart(key) else { return nil }
        return key
    }

    static func validEventPart(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 46, 58, 95: true
            default: false
            }
        }
    }

    static let eventGuidance = "Use 1 to 128 letters (A to Z or a to z), digits, hyphens, underscores, periods, or colons."
}

/// The source of a one-time review. The prompt remains in its editor while the Mac answers.
/// spec[impl list.create-target]
public struct MissionPromptReview: Equatable {
    public let host: String
    private let directory: String
    private let document: UUID
    private let revision: UInt64

    @MainActor public init?(_ prompt: CurrentPromptDraft, projects: [ProjectInfo]) {
        guard let host = prompt.body.destination?.host, !host.isEmpty,
              let brief = MissionWorkspaceModel.briefFromPrompt(prompt, projects: projects, host: host, local: false) else { return nil }
        self.host = host
        directory = brief.cwd
        document = prompt.editorState.documentID
        revision = prompt.revision
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.document == rhs.document && lhs.revision == rhs.revision
            && SessionIdentity.same(lhs.host, rhs.host) && SessionIdentity.same(lhs.directory, rhs.directory)
    }
}

@MainActor
@Observable
final class MissionWorkspaceModel {
    enum Screen { case list, detail, editor }
    enum Interview { case mission, routing, sharedFuel }
    private(set) var navigationRevision = 0
    var screen = Screen.list {
        didSet {
            if screen != oldValue {
                navigationRevision &+= 1
                confirmingEnd = false
            }
        }
    }
    var host: String? {
        didSet {
            if !SessionIdentity.same(host, oldValue) {
                interaction &+= 1
                invalidatePages()
            }
        }
    }
    var rows: [VaporMission] = []
    var returningMissionID: String?
    var current: VaporMission?
    var passes: [MissionPass] = []
    var recentPassFuel = RecentPassFuel()
    var question: ForumQuestion?
    var historicQuestion: ForumQuestion?
    var fuelPool: MissionFuelPool?
    var routing: MissionRoutePreferences?
    var preview: MissionRoutePreview?
    var interview: TaskRecord?
    var pending: MissionCommand?
    var busy = false
    var loaded = false
    // A background retry owns its warning. It cannot dismiss a failed action.
    private var actionAlert: String?
    private var readAlert: String?
    var alert: String? {
        get { actionAlert ?? readAlert }
        set {
            actionAlert = newValue
            if newValue == nil { readAlert = nil }
        }
    }
    var answer = ""
    private(set) var needsAnswerCheck = false
    var draftMatchesAnswer: Bool {
        !answer.isEmpty && linkedQuestion?.answer?.utf8.elementsEqual(answer.utf8) == true
    }
    var keep = false
    var grant = ""
    var eventId = ""
    var notes = ""
    var chatDraft = "" {
        didSet { if !chatUnconfirmed { chatNotice = nil } }
    }
    var chatUnconfirmed = false {
        didSet {
            if !chatUnconfirmed {
                chatAttempt = nil
                chatCheckedWithoutMatch = false
            }
        }
    }
    var chatAttempt: MissionQuestion.Attempt?
    private(set) var chatCheckedWithoutMatch = false
    var chatSession: TaskRecord?
    var chatNotice: String?
    #if os(macOS)
    var chatEdit = MissionEditFlow()
    let editScroll = VaporScrollController(wheelTargetsViewport: true)
    private var needsEditCheck: Bool { chatEdit.needsCheck }
    #else
    private var needsEditCheck: Bool { false }
    #endif
    var showingGrant = false
    var showingSignal = false
    var showingBudget = false
    var showingRouting = false
    var confirmingEnd = false
    var draft = MissionDraft() {
        didSet {
            if !SessionIdentity.same(draft.project, oldValue.project) || !SessionIdentity.same(draft.cwd, oldValue.cwd) { clearInteraction() }
            else if draft.workClass != oldValue.workClass { preview = nil }
        }
    }
    private var editorOrigin: MissionDraft?
    var fieldDrafts = Set<UUID>() {
        didSet { if oldValue != fieldDrafts { interaction &+= 1 } }
    }
    var hasUnsentInput: Bool {
        (screen == .editor && draft != editorOrigin) || !answer.isEmpty || keep
            || !eventId.isEmpty || !notes.isEmpty || !grant.isEmpty || !chatDraft.isEmpty || chatUnconfirmed
            || needsEditCheck
    }
    var needsInitialLoad: Bool { screen == .list && !loaded && !busy && !hasUnsentInput }
    var canRefresh: Bool { !busy && pending == nil && !hasUnsentInput && !confirmingEnd && fieldDrafts.isEmpty }

    /// Lives only inside one host visit. Keep the person's unsent edits across
    /// a socket interruption, never a command, a confirmation, or the old page.
    @MainActor @Observable
    final class Interruption {
        private struct Edit {
            let mode: RelayConnectionMode
            let host: String
            let mission: String?
            let revision: UInt64?
            let brief: SHA256Digest?
            let question: SHA256Digest?
            let editor: MissionDraft?
            let origin: MissionDraft?
            let answer, notes, event, grant, chatDraft: String
            let chatUnconfirmed: Bool
            let chatAttempt: MissionQuestion.Attempt?
            #if os(macOS)
            var editCheck: MissionEditFlow.PendingRead?
            #endif
        }

        private weak var active: MissionWorkspaceModel?
        private var saved: Edit?
        private(set) var waiting = false
        var hasInput: Bool { saved != nil }

        // The offline view can report its preference before onDisappear
        // moves the editor's input into the recovery record.
        var protectsInput: Bool {
            hasInput || active?.hasUnsentInput == true || active?.fieldDrafts.isEmpty == false
        }

        private static func stamp(_ value: some Encodable) -> SHA256Digest? {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? encoder.encode(value)).map { SHA256.hash(data: $0) }
        }

        func attach(_ page: MissionWorkspaceModel) -> Bool {
            active = page
            waiting = false
            if page.hasUnsentInput { saved = nil }
            return hasInput
        }

        func detach(_ page: MissionWorkspaceModel) {
            page.stop()
            guard active === page else { return }
            active = nil
            let field = !page.fieldDrafts.isEmpty && page.screen == .detail
            guard page.hasUnsentInput || field, page.pending == nil, let host = page.host else { return }
            let editing = page.screen == .editor
            defer {
                page.clearInteraction()
                page.editorOrigin = nil
                page.draft = MissionDraft()
                page.current = nil
                page.invalidatePages()
                page.fieldDrafts = []
                page.screen = .list
            }
            guard field || editing || page.needsEditCheck || !page.answer.isEmpty || !page.notes.isEmpty
                    || !page.eventId.isEmpty || !page.grant.isEmpty || !page.chatDraft.isEmpty || page.chatUnconfirmed else { return }
            saved = Edit(mode: page.client.mode, host: host, mission: page.current?.id,
                         revision: page.current?.revision, brief: page.current.flatMap { Self.stamp($0.brief) },
                         question: page.linkedQuestion.flatMap(Self.stamp),
                         editor: editing ? page.draft : nil, origin: editing ? page.editorOrigin : nil,
                         answer: page.answer, notes: page.notes, event: page.eventId, grant: page.grant,
                         chatDraft: page.chatDraft, chatUnconfirmed: page.chatUnconfirmed,
                         chatAttempt: page.chatAttempt)
            #if os(macOS)
            if page.screen == .detail {
                saved?.editCheck = MissionEditFlow.PendingRead(page.chatEdit, mission: page.current)
            }
            #endif
        }

        /// Reauthorize before publishing anything to the replacement editor.
        /// A retry reads its sources again. It never retries a write.
        func recover(_ page: MissionWorkspaceModel, seed: TaskRecord? = nil) async {
            guard let saved, active === page else { return }
            if page.hasUnsentInput { self.saved = nil; return }
            let ticket = page.interaction
            func current() -> Bool {
                !Task.isCancelled && active === page && page.interaction == ticket && !page.hasUnsentInput
                    && page.screen == .list && page.pending == nil
            }
            guard current() else { return }
            waiting = false
            let client = page.client, host = saved.host
            do {
                guard client.mode == saved.mode,
                      SessionIdentity.same(host, page.host) || (page.host == nil && client.mode.isLocalLoopback),
                      try await page.journal.pending(client.mode, host: host) == nil else {
                    throw VaporClientError.invalidResponse
                }
                guard current() else { return }
                var record: VaporMission?
                var detail: Detail?
                if let id = saved.mission {
                    let fresh = try await client.mission(host: host, id: id)
                    guard current() else { return }
                    guard SessionIdentity.same(fresh.host, host), SessionIdentity.same(fresh.id, id),
                          let revision = saved.revision, let digest = saved.brief else {
                        throw VaporClientError.invalidResponse
                    }
                    let unchanged = fresh.revision == revision && Self.stamp(fresh.brief) == digest
                    #if os(macOS)
                    if let check = saved.editCheck {
                        guard check.matches(fresh) else { throw VaporClientError.invalidResponse }
                        // The host may have committed the save before this read caught up.
                        // Never publish settings older than the verified receipt.
                        guard fresh.revision >= max(revision, check.receipt ?? 0) else {
                            waiting = true
                            return
                        }
                        if fresh.revision > revision {
                            guard saved.editor == nil, saved.answer.isEmpty, saved.notes.isEmpty,
                                  saved.event.isEmpty, saved.grant.isEmpty, !saved.chatUnconfirmed,
                                  saved.chatAttempt == nil else { throw VaporClientError.invalidResponse }
                        } else if !unchanged { throw VaporClientError.invalidResponse }
                    } else if !unchanged { throw VaporClientError.invalidResponse }
                    #else
                    guard unchanged else { throw VaporClientError.invalidResponse }
                    #endif
                    record = fresh
                    if saved.editor == nil {
                        detail = try await page.readDetail(fresh, strict: true)
                        if !saved.answer.isEmpty {
                            // The stamp includes the stored answer. An unchanged comparison can
                            // reopen read-only, but a question answered while offline cannot.
                            guard let question = detail?.question, question.responder == "owner",
                                  question.answer?.isEmpty != true,
                                  let previous = saved.question, Self.stamp(question) == previous else {
                                throw VaporClientError.invalidResponse
                            }
                        }
                    }
                } else {
                    let list = try await client.missions(host: host)
                    guard current() else { return }
                    guard saved.editor != nil, SessionIdentity.same(list.host, host) else { throw VaporClientError.invalidResponse }
                    if let id = saved.origin?.sourceTaskId {
                        let rows = try await client.fetchTasks().filter {
                            SessionIdentity.same($0.id, id) && (SessionIdentity.same($0.hostId, host)
                                || (!client.mode.isCloudRelay && $0.hostId == nil))
                        }
                        guard rows.count == 1, let row = rows.first, let seed,
                              row.hasSameArchiveBinding(as: seed), row.provider == seed.provider,
                              SessionIdentity.same(row.accountId, seed.accountId),
                              SessionIdentity.Native(row) == SessionIdentity.Native(seed),
                              MissionDraft(seed: row) == saved.origin else { throw VaporClientError.invalidResponse }
                    }
                }
                guard current() else { return }
                page.host = host
                page.current = record
                if let editor = saved.editor {
                    page.draft = editor
                    page.editorOrigin = saved.origin
                    page.screen = .editor
                } else if let detail {
                    page.apply(detail)
                    page.screen = .detail
                }
                page.answer = saved.answer
                page.notes = saved.notes
                page.chatDraft = saved.chatDraft
                page.chatUnconfirmed = saved.chatUnconfirmed
                page.chatAttempt = saved.chatAttempt
                #if os(macOS)
                if let check = saved.editCheck { page.chatEdit = check.restored }
                #endif
                page.grant = saved.grant
                page.eventId = saved.event
                page.showingSignal = !saved.event.isEmpty
                page.showingGrant = !saved.grant.isEmpty
                self.saved = nil
            } catch {
                guard current() else { return }
                if VaporClientError.canRetryDraftRead(error) {
                    waiting = true
                } else {
                    self.saved = nil
                    page.alert = "Vapor couldn't verify the same Mission and access. Reopen the Mission to continue."
                }
            }
        }
    }

    enum Destination { case list, edit, cancel, discardAnswer }

    /// A discard choice belongs to one visit. It carries no draft or answer text.
    struct Departure {
        fileprivate let destination: Destination
        var answerOnly: Bool { destination == .discardAnswer }
        fileprivate let ticket: Int
        fileprivate let position: Int
        fileprivate let host: String?
    }

    func requestDeparture(_ destination: Destination) -> Departure? {
        guard !busy else { return nil }
        interaction &+= 1
        confirmingEnd = false
        let request = Departure(destination: destination, ticket: interaction, position: navigationRevision, host: host)
        if hasUnsentInput || !fieldDrafts.isEmpty { return request }
        discardAndLeave(request)
        return nil
    }

    func discardAndLeave(_ request: Departure) {
        guard !busy, interaction == request.ticket, navigationRevision == request.position,
              SessionIdentity.same(host, request.host) else { return }
        interaction &+= 1
        switch (screen, request.destination) {
        case (.detail, .discardAnswer):
            guard linkedQuestion?.answer != nil else { return }
            clearAnswer()
        case (.detail, .list):
            // Keep the loaded rows and cursor, updating only the open Mission.
            // A new Mission or a detail opened directly needs a first page.
            if let current, SessionIdentity.same(current.host, host), loaded,
               let index = rows.firstIndex(where: { $0.id == current.id && SessionIdentity.same($0.host, host) }) {
                rows[index] = current
                returningMissionID = current.id
            } else {
                invalidatePages()
            }
            clearInteraction()
            clearPassHistory()
            current = nil
            if pending == nil { alert = nil }
            screen = .list
            if !loaded { work { try await self.list() } }
        case (.detail, .edit):
            guard let current, pending == nil, SessionIdentity.same(current.host, host) else { return }
            edit(current, seed: nil, project: nil)
        case (.editor, .cancel):
            guard pending == nil else { return }
            if let current {
                work { try await self.open(current.id) }
            } else {
                clearInteraction()
                screen = .list
            }
        default: break
        }
    }
    private(set) var passCursor: String?
    private(set) var nextList: String?
    private(set) var nextPass: String?
    private var active: Task<Void, Never>?
    private let client: VaporClient
    private let changed: @MainActor () -> Void
    private let journal: MissionCommandJournal
    let answerReview: MissionAnswerReview?

    init(client: VaporClient, host: String?, journal: MissionCommandJournal = .shared,
         answerReview: MissionAnswerReview? = nil, changed: @escaping @MainActor () -> Void = {}) {
        self.changed = changed
        self.journal = journal
        self.answerReview = answerReview
        self.client = client
        self.host = host
    }

    private func clearAnswer() {
        answer = ""
        keep = false
        needsAnswerCheck = false
    }

    private func clearInteraction() {
        #if os(macOS)
        chatEdit = MissionEditFlow()
        #endif
        readAlert = nil
        notes = ""
        chatDraft = ""
        chatUnconfirmed = false
        chatSession = nil
        chatNotice = nil
        grant = ""
        eventId = ""
        clearAnswer()
        confirmingEnd = false
        showingGrant = false
        showingSignal = false
        showingBudget = false
        showingRouting = false
        interview = nil
        routing = nil
        fuelPool = nil
        preview = nil
        question = nil
        historicQuestion = nil
    }

    private func adopt(_ mission: VaporMission) {
        if current?.host.utf8.elementsEqual(mission.host.utf8) != true
            || current?.id.utf8.elementsEqual(mission.id.utf8) != true
            || current?.brief.project.utf8.elementsEqual(mission.brief.project.utf8) != true
            || current?.brief.cwd.utf8.elementsEqual(mission.brief.cwd.utf8) != true {
            if screen == .detail { navigationRevision &+= 1 }
            clearInteraction()
        } else if current?.nextWorkClass != mission.nextWorkClass || current?.brief.workClass != mission.brief.workClass {
            preview = nil
        }
        if current?.brief.wake.kind != mission.brief.wake.kind
            || !SessionIdentity.same(current?.brief.wake.questionId, mission.brief.wake.questionId) {
            question = nil
            clearAnswer()
        }
        if current?.brief.wake.signalKey != mission.brief.wake.signalKey || mission.status == .ended {
            eventId = ""
            showingSignal = false
        }
        if current?.revision != mission.revision || current?.status != mission.status {
            confirmingEnd = false
        }
        if current?.fundingPool != mission.fundingPool {
            fuelPool = nil
            grant = ""
            showingGrant = false
        }
        current = mission
    }

    var linkedQuestion: ForumQuestion? {
        guard let current, SessionIdentity.same(current.host, host), current.brief.wake.kind == .question,
              let question, question.matchesReference(current.brief.wake.questionId, project: current.brief.project) else { return nil }
        if let answerReview, !answerReview.matches(current, mode: client.mode) || !answerReview.matches(question) { return nil }
        return question
    }

    static func state(_ mission: VaporMission, question: ForumQuestion? = nil) -> String {
        if mission.status != .active { return mission.status.rawValue.capitalized }
        if mission.activeRunId != nil { return "Pass admitted" }
        if mission.pendingWake { return mission.balanceMicrofuel < mission.brief.estimateMicrofuel ? "Waiting for fuel" : "Ready for a pass" }
        switch mission.brief.wake.kind {
        case .question:
            guard let question, question.matchesReference(mission.brief.wake.questionId, project: mission.brief.project)
            else { return "Linked Forum question" }
            // Older ledgers omit an answered wake until admission. A later pass can also reuse a consumed question.
            return question.answer == nil ? "Waiting for a Forum answer" : "Forum answer received"
        case .event: return mission.brief.wake.waitsForReply ? "Waiting for a reply" : "Waiting for an event"
        case .at, .interval: return "Scheduled"
        case .manual: return "Waiting for you"
        }
    }

    func readFuelShares(whileReading: Bool = false) async throws {
        if !whileReading { fuelPool = nil }
        guard let host, let mission = current, let poolId = mission.fundingPool else { return }
        let ticket = interaction
        func acceptsUpdate() -> Bool {
            !Task.isCancelled && SessionIdentity.same(self.host, host) && current == mission
                && ticket == interaction && (!whileReading || (reading && fuelPool != nil))
        }
        do {
            let pool = try await client.missionFuelPool(host: host, id: poolId)
            try Task.checkCancellation()
            guard acceptsUpdate() else { return }
            guard pool.weights[mission.id] != nil else {
                throw VaporClientError.httpError(statusCode: 409, message: "This Mission’s share changed on its host. Check the allocation before using this budget.")
            }
            if fuelPool != pool { fuelPool = pool }
        } catch {
            guard acceptsUpdate() else { return }
            fuelPool = nil
            throw error
        }
    }

    static func fuelBalance(_ microfuel: Int64) -> String {
        let value = MissionFuel.format(microfuel)
        if microfuel < 0 { return String(value.dropFirst()) + " fuel over budget" }
        return value + " fuel available"
    }

    @ObservationIgnored private var interaction = 0

    private var reading: Bool {
        screen == .detail && passCursor == nil && canRefresh && !showingGrant && !showingSignal
    }

    // Reconcile a quiet read in one pass. A periodic check must never disable
    // controls, empty the history, or replace an answer the person started typing.
    func refreshWhileReading() async {
        guard reading, let record = current else { return }
        let ticket = interaction
        do {
            try await refreshLive(record.id, whileReading: true)
            if reading, interaction == ticket, current == record, fuelPool != nil {
                try await readFuelShares(whileReading: true)
            }
        }
        catch {
            guard !Task.isCancelled, reading, interaction == ticket, current == record else { return }
            if answerReview != nil && !VaporClientError.canRetryDraftRead(error) { question = nil }
            readAlert = error.localizedDescription
        }
    }

    func stop() {
        #if os(macOS)
        chatEdit.interrupt()
        #endif
        interaction &+= 1
        confirmingEnd = false
        active?.cancel()
        active = nil
        busy = false
    }

    #if os(macOS)
    /// A confirmed edit can outlive the panel. Read only the same host and
    /// Mission. A failed refresh must never resubmit the helper or the change.
    func loadEditedMission(_ original: VaporMission, confirmed: Bool, source: MissionConversation) async throws -> VaporMission {
        let attempt = chatEdit.id
        let minimum = max(original.revision, chatEdit.receipt ?? 0)
        if confirmed { changed() }
        guard screen == .detail, SessionIdentity.same(host, original.host), source.available(),
              let record = try await readPage(while: {
                  source.available() && self.screen == .detail && self.chatEdit.id == attempt && self.chatEdit.needsCheck
                      && SessionIdentity.same(self.current?.id, original.id) && self.current?.revision == original.revision
              }, { try await client.mission(host: original.host, id: original.id) }),
              SessionIdentity.same(record.host, original.host), SessionIdentity.same(record.id, original.id),
              SessionIdentity.same(record.brief.project, original.brief.project),
              SessionIdentity.same(record.brief.cwd, original.brief.cwd),
              record.revision >= minimum else { throw VaporClientError.invalidResponse }
        // A revision identifies exactly one brief, even on a second read
        // after reconnect. Never let a conflicting read replace the draft.
        if record.revision == original.revision {
            guard try MissionWire.encode(record.brief) == MissionWire.encode(original.brief) else {
                throw VaporClientError.invalidResponse
            }
        }
        adopt(record)
        if let i = rows.firstIndex(where: { SessionIdentity.same($0.host, record.host) && SessionIdentity.same($0.id, record.id) }) {
            rows[i] = record
        }
        return record
    }
    #endif

    func work(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        interaction &+= 1
        busy = true
        alert = nil
        active = Task {
            defer { if !Task.isCancelled { self.busy = false } }
            do {
                try Task.checkCancellation()
                try await operation()
            }
            catch is CancellationError {}
            catch where Task.isCancelled {}
            catch VaporClientError.httpError(404, _) {
                self.alert = self.screen == .list ? "Missions need Vapor 0.7.0 or later on the selected host. Check its version and reconnect." : "This record is unavailable on the selected host."
            }
            catch { self.alert = error.localizedDescription }
        }
    }

    private func clearPassHistory() {
        passes = []
        recentPassFuel = RecentPassFuel()
        historicQuestion = nil
        passCursor = nil
        nextPass = nil
    }

    private func invalidatePages() {
        rows = []
        nextList = nil
        loaded = false
        returningMissionID = nil
        clearPassHistory()
    }

    // Ignore a late reply, including a denial, after navigation or an action.
    // A dropped connection can retry the same cursor. A rejected read must
    // withdraw the previous pages without changing a draft or pending command.
    private func readPage<Value>(while eligible: () -> Bool = { true },
                                 _ read: @MainActor () async throws -> Value) async throws -> Value? {
        let owner = host, revision = navigationRevision, ticket = interaction
        func accepts() -> Bool {
            !Task.isCancelled && interaction == ticket && navigationRevision == revision
                && SessionIdentity.same(host, owner) && eligible()
        }
        do {
            let result = try await read()
            return accepts() ? result : nil
        } catch {
            guard accepts() else { return nil }
            if !VaporClientError.canRetryRead(error) {
                invalidatePages()
                readAlert = error.localizedDescription
            }
            throw error
        }
    }

    func list() async throws {
        let result = try await readPage {
            let page = try await client.missions(host: host)
            try Task.checkCancellation()
            return (page, try await journal.pending(client.mode, host: page.host))
        }
        try Task.checkCancellation()
        guard let (page, command) = result else { throw CancellationError() }
        if loaded && screen == .list { navigationRevision &+= 1 }
        host = page.host
        pending = command
        if current != nil {
            clearInteraction()
            current = nil
        }
        readAlert = nil
        returningMissionID = nil
        rows = page.missions
        nextList = page.nextCursor
        loaded = true
        screen = .list
    }

    // Paging is a read, independent of the command journal.
    func moreMissions(after cursor: String) async throws {
        guard screen == .list, !busy, pending == nil, let host, nextList == cursor else { return }
        let page = try await readPage(while: { nextList == cursor }) {
            try await client.missions(host: host, after: cursor)
        }
        guard let page else { return }
        rows.append(contentsOf: page.missions)
        nextList = page.nextCursor
    }

    func open(_ id: String) async throws {
        guard let host else { return }
        if answerReview != nil { question = nil }
        let result = try await readPage { try await client.mission(host: host, id: id) }
        guard let mission = result else { return }
        if let answerReview, !answerReview.matches(mission, mode: client.mode) {
            alert = "The Mission has changed. Reopen it to review its questions."
            return
        }
        try await showDetail(mission)
    }

    func openFromGrid(_ id: String) async throws {
        guard let host else { throw VaporClientError.invalidResponse }
        if let answerReview, !answerReview.matches(host: host, id: id, mode: client.mode) { throw VaporClientError.invalidResponse }
        pending = try await journal.pending(client.mode, host: host)
        try Task.checkCancellation()
        do { try await open(id) } catch VaporClientError.httpError(404, _) {
            alert = "This Mission is unavailable on the selected host."
        }
    }

    private func showDetail(_ mission: VaporMission) async throws {
        let host = mission.host
        if screen == .editor { clearInteraction() }
        adopt(mission)
        clearPassHistory()
        screen = .detail
        let other = try await readDetail(mission)
        guard SessionIdentity.same(self.host, host), current == mission else { return }
        apply(other)
    }

    private struct Detail {
        var question: ForumQuestion?
        var history: MissionPassPage?
        var historyRejected = false
        var failures: [String] = []
    }

    private func readDetail(_ mission: VaporMission, cached: ForumQuestion? = nil, strict: Bool = false) async throws -> Detail {
        var detail = Detail()
        if let questionId = mission.brief.wake.questionId, mission.brief.wake.kind == .question {
            if let cached, cached.answer != nil, cached.matchesReference(questionId, project: mission.brief.project) {
                detail.question = cached
            } else {
                do {
                    detail.question = try await client.missionQuestion(host: mission.host, project: mission.brief.project, id: questionId)
                } catch {
                    if strict { throw error }
                    detail.failures.append("Forum question: " + error.localizedDescription)
                }
                try Task.checkCancellation()
            }
        }
        guard answerReview == nil else { return detail }
        do { detail.history = try await client.missionPasses(host: mission.host, mission: mission.id) }
        catch {
            if strict { throw error }
            detail.historyRejected = !VaporClientError.canRetryRead(error)
            detail.failures.append("Pass history: " + error.localizedDescription)
        }
        try Task.checkCancellation()
        return detail
    }

    private func apply(_ detail: Detail) {
        if let old = question, let fresh = detail.question, !fresh.matchesOwnerQuestion(old) { clearAnswer() }
        if answerReview != nil || question != detail.question { question = detail.question }
        if detail.historyRejected { invalidatePages() }
        if let page = detail.history { apply(page) }
        readAlert = detail.failures.isEmpty ? nil : detail.failures.joined(separator: "\n")
    }

    func refreshLive(_ id: String, whileReading: Bool = false) async throws {
        guard let host, let prior = current, prior.id == id else { return }
        let ticket = interaction
        let position = navigationRevision
        func acceptsUpdate() -> Bool {
            SessionIdentity.same(self.host, host) && current == prior && navigationRevision == position
                && interaction == ticket && (!whileReading || reading)
        }
        let result = try await readPage(while: acceptsUpdate) { try await client.mission(host: host, id: id) }
        guard let updated = result else { return }
        if let answerReview, !answerReview.matches(updated, mode: client.mode) {
            question = nil
            return
        }
        let reuse = prior.revision == updated.revision && prior.brief.wake == updated.brief.wake
        let detail = try await readDetail(updated, cached: reuse ? linkedQuestion : nil)
        guard acceptsUpdate() else { return }
        if prior != updated { adopt(updated) }
        apply(detail)
    }

    func history(after: String?) async throws {
        guard screen == .detail, let host, let current,
              after == nil || (!busy && pending == nil && nextPass == after) else { return }
        let page = try await readPage(while: { self.current == current && (after == nil || nextPass == after) }) {
            let page = try await client.missionPasses(host: host, mission: current.id, after: after)
            if after != nil {
                let seen = Set(passes.map(\.id))
                guard page.passes.allSatisfy({ !seen.contains($0.id) }) else { throw VaporClientError.invalidResponse }
            }
            return page
        }
        guard let page else { return }
        if let after {
            passes.append(contentsOf: page.passes)
            nextPass = page.nextCursor
            passCursor = after
        } else {
            apply(page)
        }
    }

    private func apply(_ page: MissionPassPage) {
        // A checkpoint, route, or fuel settlement can change under the same pass ID.
        // Keep the recent comparison group in sync when returning from older pages.
        if passCursor != nil || passes != page.passes {
            recentPassFuel = RecentPassFuel(page.passes)
            passes = page.passes
        }
        nextPass = page.nextCursor
        passCursor = nil
    }

    // spec[impl list.create-target]
    /// Copy only a complete text prompt. A Mission brief cannot carry a file or a pending capture.
    func briefFromPrompt(_ prompt: CurrentPromptDraft, projects: [ProjectInfo]) -> MissionDraft? {
        Self.briefFromPrompt(prompt, projects: projects, host: host, local: !client.mode.isCloudRelay)
    }

    fileprivate static func briefFromPrompt(_ prompt: CurrentPromptDraft, projects: [ProjectInfo],
                                            host: String?, local: Bool) -> MissionDraft? {
        let body = prompt.body
        guard !prompt.hasMarkedText, !prompt.hasUnfinishedSpeech, prompt.appliedShareID == nil,
              body.capture == nil, body.attachments.isEmpty,
              !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let target = body.destination?.host, !SessionIdentity.same(target, host) { return nil }

        // The editor requires a directory. Only an explicit picker choice identifies one.
        var project: ProjectInfo?
        if let name = body.destination?.project {
            let matches = projects.filter {
                SessionIdentity.same($0.name, name) &&
                    (SessionIdentity.same($0.hostId, host) || (local && $0.hostId == nil))
            }
            guard matches.count == 1 else { return nil }
            project = matches.first
        }
        var brief = MissionDraft(project: project)
        brief.instructions = body.text
        return brief
    }

    func beginBrief(_ review: MissionPromptReview, prompt: CurrentPromptDraft, projects: [ProjectInfo]) {
        guard SessionIdentity.same(host, review.host), review == MissionPromptReview(prompt, projects: projects),
              let brief = briefFromPrompt(prompt, projects: projects) else { return }
        beginBrief(brief)
    }

    // spec[impl list.create-target] spec[impl writing.send.draft-only]
    func startBrief(prompt: CurrentPromptDraft?, projects: [ProjectInfo]) async throws {
        guard screen == .list, pending == nil else { return }
        let revision = prompt?.revision
        let document = prompt?.editorState.documentID
        try await list()
        guard pending == nil else { return }
        // An attachment, a different host, or typing during the read cannot
        // change which prompt the person chose. Leave the original intact.
        if let prompt, prompt.revision == revision, prompt.editorState.documentID == document,
           let brief = briefFromPrompt(prompt, projects: projects) {
            edit(nil, draft: brief)
        } else {
            edit(nil, draft: MissionDraft(project: projects.count == 1 ? projects.first : nil))
        }
    }

    func beginBrief(_ brief: MissionDraft) {
        guard loaded, screen == .list, canRefresh else { return }
        edit(nil, draft: brief)
    }

    func edit(_ record: VaporMission?, seed: TaskRecord?, project: ProjectInfo?) {
        edit(record, draft: MissionDraft(record: record, seed: seed, project: project))
    }

    private func edit(_ record: VaporMission?, draft: MissionDraft) {
        clearInteraction()
        current = record
        self.draft = draft
        editorOrigin = draft
        screen = .editor
        alert = nil
    }

    func issue(_ action: MissionCommand.Action) {
        guard !busy, pending == nil, let host else { return }
        if let current, !SessionIdentity.same(current.host, host) { return }
        if action.kind == .signal {
            guard let key = current?.brief.wake.signalKey, action.key == key,
                  let id = action.eventId, MissionWake.validEventPart(id) else { return }
        }
        if action.kind == .wake && current?.brief.wake.waitsForReply == true { return }
        if action.kind == .end && !confirmingEnd { return }
        pending = MissionCommand(missionId: current?.id ?? UUID().uuidString.lowercased(), host: host,
                                 expectedRevision: current?.revision ?? 0, action: action)
        retry()
    }

    func retry() {
        guard let pending, let host, SessionIdentity.same(pending.host, host) else { return }
        if let current, !SessionIdentity.same(current.host, host) || current.id != pending.missionId { return }
        work {
            guard SessionIdentity.same(self.host, host) else { return }
            do {
                try await self.journal.reserve(pending, mode: self.client.mode)
            } catch VaporClientError.httpError(409, _) {
                let saved = try await self.journal.pending(self.client.mode, host: pending.host)
                try Task.checkCancellation()
                self.pending = saved
                self.alert = saved == nil ? "The earlier change finished. Reload the Mission before making another change." : "An earlier change awaits confirmation. Retry it before making another change."
                return
            }
            try Task.checkCancellation()
            guard SessionIdentity.same(self.host, host) else { return }
            let record: VaporMission
            do {
                record = try await self.client.sendMission(pending)
            } catch VaporClientError.httpError(let status, let message) where [400, 409, 422].contains(status) {
                try await self.journal.resolve(pending, mode: self.client.mode)
                self.pending = nil
                let recovery = status == 409 ? " Reload the Mission before making another change." : ""
                throw VaporClientError.httpError(statusCode: status, message: message + recovery)
            }
            try await self.journal.resolve(pending, mode: self.client.mode)
            try Task.checkCancellation()
            guard SessionIdentity.same(self.host, host) else { return }
            self.pending = nil
            self.adopt(record)
            if pending.action.kind == .grant {
                self.grant = ""
                self.showingGrant = false
            }
            if pending.action.kind == .signal {
                self.eventId = ""
                self.showingSignal = false
            }
            self.changed()
            self.screen = .detail
            try await self.open(record.id)
        }
    }

    func quote(project: String, cwd: String, workClass: MissionWork) {
        guard let host else { return }
        work {
            let preferences = try await self.client.missionRouting(host: host)
            try Task.checkCancellation()
            self.routing = preferences
            self.preview = nil
            let preview = try await self.client.previewMission(host: host, project: project, cwd: cwd, work: workClass)
            try Task.checkCancellation()
            self.preview = preview
        }
    }

    func canReviewPhoneChat(_ mission: VaporMission) -> Bool {
        !busy && answerReview == nil && screen == .detail && current == mission && SessionIdentity.same(host, mission.host)
    }

    func canAskFromPhone(_ mission: VaporMission) -> Bool {
        canReviewPhoneChat(mission) && !chatUnconfirmed && pending == nil && MissionQuestion.valid(chatDraft)
    }

    func askFromPhone(_ mission: VaporMission, authorized: @escaping @MainActor (String) -> Bool) {
        guard canAskFromPhone(mission), authorized(mission.host) else { return }
        let text = chatDraft
        chatNotice = nil
        work {
            @MainActor func stillHere() -> Bool {
                !Task.isCancelled && self.screen == .detail && self.current == mission &&
                    SessionIdentity.same(self.host, mission.host) && self.pending == nil &&
                    SessionIdentity.same(self.chatDraft, text) && authorized(mission.host)
            }
            guard stillHere() else { return }
            let fresh: VaporMission
            do { fresh = try await self.client.mission(host: mission.host, id: mission.id) }
            catch {
                if stillHere() { self.chatNotice = "Couldn’t check this Mission. Nothing sent. Try again." }
                return
            }
            guard stillHere() else { return }
            guard SessionIdentity.same(mission.host, fresh.host), SessionIdentity.same(mission.id, fresh.id),
                  SessionIdentity.same(mission.brief.project, fresh.brief.project),
                  SessionIdentity.same(mission.brief.cwd, fresh.brief.cwd) else {
                self.chatNotice = "The destination changed. Nothing sent. Reopen the Mission."
                return
            }
            guard mission.revision == fresh.revision, mission.status == fresh.status else {
                self.chatNotice = "This Mission changed. Nothing sent. Review it before asking again."
                if self.answer.isEmpty && self.eventId.isEmpty && !self.keep && self.fieldDrafts.isEmpty {
                    try await self.showDetail(fresh)
                }
                return
            }
            let request = try MissionQuestion.request(mission, question: text)
            let attempt = MissionQuestion.Attempt(request, draft: text, previous: self.chatSession)
            self.chatAttempt = attempt
            self.chatUnconfirmed = true
            guard let reply = try? await self.client.dispatchTask(request), stillHere(),
                  self.chatAttempt == attempt, attempt.matches(reply.task, for: mission) else { return }
            self.chatUnconfirmed = false
            self.chatDraft = ""
            self.chatSession = reply.task
        }
    }

    // spec[impl mission.reader.composer] spec[impl mission.reader.target]
    func checkPhoneChat(_ mission: VaporMission, authorized: @escaping @MainActor (String) -> Bool) {
        guard canReviewPhoneChat(mission), chatUnconfirmed, pending == nil, authorized(mission.host) else { return }
        let attempt = chatAttempt
        chatNotice = nil
        chatCheckedWithoutMatch = false
        work {
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.screen == .detail && self.current == mission &&
                    SessionIdentity.same(self.host, mission.host) && self.answerReview == nil &&
                    self.pending == nil && self.chatUnconfirmed && self.chatAttempt == attempt && authorized(mission.host)
            }
            guard current() else { return }
            let tasks = try? await self.client.fetchTasks()
            guard current() else { return }
            guard let tasks else {
                self.chatNotice = "Couldn’t check Sessions. Try again when your Mac is online."
                return
            }
            switch attempt?.find(in: tasks, for: mission) {
            case .missing, nil:
                self.chatNotice = "Chat not found yet. Starting another may send the question twice."
                self.chatCheckedWithoutMatch = true
            case .ambiguous:
                self.chatNotice = "Multiple sessions match. Review them in Sessions before sending again."
            case .found(let task):
                self.chatSession = task
                self.chatUnconfirmed = false
                if attempt?.stillOriginal(self.chatDraft) == true { self.chatDraft = "" }
                self.chatNotice = "Found your chat in Sessions."
            }
        }
    }

    func interview(_ topic: Interview, notes: String, project: String, cwd: String) {
        guard let host else { return }
        let purpose: String
        switch topic {
        case .routing:
            purpose = "Help me choose my Vapor routing preferences on this host. Run vapor routing show. Interview me about taste, complex and routine work. Preview eligible models with vapor routing preview. After I accept the family order, save with vapor routing set --json-stdin."
        case .sharedFuel:
            guard let mission = current, SessionIdentity.same(mission.host, host), SessionIdentity.same(mission.brief.project, project), SessionIdentity.same(mission.brief.cwd, cwd) else { return }
            purpose = "Help me share a daily fuel allowance with Vapor Mission \(mission.id) on this host. Read this Mission and the participating Missions with vapor mission show. Inspect their current pools with vapor mission pool. Ask which Missions to include, their weights, and the total daily fuel. Show every affected Mission, including any that would leave the pool. Wait for me to approve, then use vapor mission share with the latest pool revision. If it changed, review the new allocation with me."
        case .mission:
            if let current {
                purpose = "Help me revise Vapor Mission \(current.id). Inspect its current brief. Ask me about scope, fuel, and when to return. Show the new terms and use vapor mission edit only after I agree."
            } else {
                purpose = "Help me create a Vapor Mission here. Ask about the standing responsibility, scope, fuel, and when to return. Show the proposed brief and use vapor mission create only after I agree."
            }
        }
        let text = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = text.isEmpty ? purpose : purpose + "\n\nMy starting brief:\n" + text
        work {
            self.interview = nil
            let response = try await self.client.dispatchTask(.init(prompt: prompt, project: project, cwd: cwd, hostId: host))
            try Task.checkCancellation()
            guard (SessionIdentity.same(response.task.hostId, host) || (response.task.hostId == nil && !self.client.mode.isCloudRelay)),
                  SessionIdentity.same(response.task.project, project), SessionIdentity.same(response.task.cwd, cwd) else { throw VaporClientError.invalidResponse }
            self.interview = response.task
        }
    }

    func pastQuestion(_ id: String, project: String) -> ForumQuestion? {
        guard let historicQuestion, historicQuestion.matchesReference(id, project: project) else { return nil }
        return historicQuestion
    }

    func openPastQuestion(_ id: String, project: String) {
        guard let host else { return }
        work {
            let result = try await self.client.missionQuestion(host: host, project: project, id: id)
            try Task.checkCancellation()
            self.historicQuestion = result
        }
    }

    func submitAnswer(checkOnly: Bool = false, authorized: (@MainActor () -> Bool)? = nil) {
        func permitted() -> Bool { answerReview == nil || authorized?() == true }
        guard pending == nil, permitted(), let host, let question = linkedQuestion, let current,
              question.isUnansweredOwnerQuestion, checkOnly == needsAnswerCheck else { return }
        func stillOpen() -> Bool {
            permitted() && SessionIdentity.same(self.host, host) && self.current == current && self.linkedQuestion == question
        }
        if checkOnly {
            // A read shows the stored answer. It cannot tell us who sent it, even when the text matches.
            work {
                guard stillOpen() else { return }
                let fresh = try await self.client.missionQuestion(host: host, project: question.project, id: question.id)
                try Task.checkCancellation()
                guard stillOpen() else { return }
                guard fresh.matchesOwnerQuestion(question), fresh.answer?.isEmpty != true else {
                    throw VaporClientError.invalidResponse
                }
                if fresh.answer == nil {
                    let mission = try await self.client.mission(host: host, id: current.id)
                    try Task.checkCancellation()
                    guard stillOpen() else { return }
                    guard SessionIdentity.same(mission.brief.project, question.project), mission.brief.wake.kind == .question,
                          SessionIdentity.same(mission.brief.wake.questionId, question.id) else {
                        self.alert = "This Mission changed. Copy your draft and reopen the Mission."
                        return
                    }
                }
                self.question = fresh
                self.needsAnswerCheck = false
            }
            return
        }
        let submitted = answer
        let text = submitted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let keepDecision = keep
        work {
            guard stillOpen() else { return }
            defer {
                if self.current == current, self.linkedQuestion == question { self.needsAnswerCheck = true }
            }
            let reply: ForumQuestion
            do {
                reply = try await self.client.answerForumQuestion(questionId: question.id, payload: .init(answer: text, keepDecision: keepDecision),
                                                                   hostId: host, project: question.project)
            } catch {
                guard !Task.isCancelled, stillOpen() else { return }
                if case VaporClientError.httpError(409, _) = error {
                    self.alert = "This question may already have an answer. Check before sending again."
                } else if VaporClientError.canRetryDraftRead(error) {
                    self.alert = "Vapor couldn’t confirm your answer. Check before sending again."
                } else { throw error }
                return
            }
            try Task.checkCancellation()
            guard stillOpen() else { return }
            guard reply.confirmsAnswer(to: question), self.answerReview?.matches(reply) != false else {
                throw VaporClientError.invalidResponse
            }
            self.question = reply
            guard self.answer.utf8.elementsEqual(submitted.utf8), self.keep == keepDecision else { return }
            self.clearAnswer()
            // A session visit has its receipt. Only the full Mission needs a new pass and budget read.
            if self.answerReview == nil { try await self.refreshLive(current.id) }
        }
    }
}

struct MissionDraft: Equatable {
    var title: String
    var instructions: String
    var project: String
    var cwd: String
    var workClass: MissionWork
    var daily: String
    var capacity: String
    var estimate: String
    var sourceTaskId: String?
    var spareOnly: Bool
    var reserve: String
    var within: String
    var wake: MissionWakeKind
    var question: String
    var event: String
    var date: String
    var interval: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Keep byte-distinct prompts and directory names distinct in the editor.
        let same = SessionIdentity.same
        return same(lhs.title, rhs.title) && same(lhs.instructions, rhs.instructions)
            && same(lhs.project, rhs.project) && same(lhs.cwd, rhs.cwd) && lhs.workClass == rhs.workClass
            && same(lhs.daily, rhs.daily) && same(lhs.capacity, rhs.capacity) && same(lhs.estimate, rhs.estimate)
            && same(lhs.sourceTaskId, rhs.sourceTaskId) && lhs.spareOnly == rhs.spareOnly
            && same(lhs.reserve, rhs.reserve) && same(lhs.within, rhs.within) && lhs.wake == rhs.wake
            && same(lhs.question, rhs.question) && same(lhs.event, rhs.event)
            && same(lhs.date, rhs.date) && same(lhs.interval, rhs.interval)
    }

    init(record: VaporMission? = nil, seed: TaskRecord? = nil, project: ProjectInfo? = nil) {
        let brief = record?.brief
        title = brief?.title ?? seed?.title ?? ""
        instructions = brief?.instructions ?? seed?.prompt ?? ""
        self.project = brief?.project ?? seed?.project ?? project?.name ?? ""
        cwd = brief?.cwd ?? seed?.cwd ?? project?.path ?? ""
        workClass = brief?.workClass ?? .complex
        daily = brief.map { MissionFuel.format($0.dailyMicrofuel) } ?? ""
        capacity = brief.map { MissionFuel.format($0.capacityMicrofuel) } ?? ""
        estimate = brief.map { MissionFuel.format($0.estimateMicrofuel) } ?? ""
        sourceTaskId = brief?.sourceTaskId ?? seed?.id
        spareOnly = brief?.spareCapacity != nil
        reserve = brief?.spareCapacity.map { MissionFuel.format($0.interactiveReserveMicrofuel) } ?? ""
        within = brief?.spareCapacity.map { String($0.withinSecs) } ?? ""
        wake = brief?.wake.kind ?? .manual
        question = brief?.wake.questionId ?? ""
        event = brief?.wake.key ?? ""
        let time = brief?.wake.atSecs ?? brief?.wake.nextAtSecs
        date = time.map { Date(timeIntervalSince1970: TimeInterval($0)).ISO8601Format() } ?? ""
        interval = brief?.wake.everySecs.map(String.init) ?? ""
    }

    func brief() throws -> MissionBrief {
        func invalid(_ text: String) -> NSError { NSError(domain: "Vapor.Mission", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !project.isEmpty, cwd.hasPrefix("/") else { throw invalid("Enter a title, a standing brief and a project directory on this host.") }
        guard let daily = MissionFuel.parse(daily), let capacity = MissionFuel.parse(capacity),
              let estimate = MissionFuel.parse(estimate), estimate > 0, capacity >= estimate else {
            throw invalid("Enter fuel amounts with up to six decimal places. The savings cap must cover one positive pass estimate.")
        }
        let when: MissionWake
        switch wake {
        case .manual: when = .init(.manual)
        case .event:
            guard MissionWake.validEventPart(event) else { throw invalid("Enter an event name. " + MissionWake.eventGuidance) }
            when = .init(.event, key: event)
        case .question:
            guard !question.isEmpty else { throw invalid("Enter the Forum question ID for this project.") }
            when = .init(.question, questionId: question)
        case .at, .interval:
            guard let parsed = ISO8601DateFormatter().date(from: date), parsed.timeIntervalSince1970 >= 0 else {
                throw invalid("Enter a date and time with a time zone, such as 2027-01-10T15:00:00Z.")
            }
            let secs = UInt64(parsed.timeIntervalSince1970)
            if wake == .at { when = .init(.at, atSecs: secs) }
            else {
                guard let n = UInt64(interval), n > 0 else { throw invalid("Enter a positive interval in seconds.") }
                when = .init(.interval, everySecs: n, nextAtSecs: secs)
            }
        }
        var spare: MissionSpareCapacity?
        if spareOnly {
            guard let protected = MissionFuel.parse(reserve), let window = UInt64(within), (1...604_800).contains(window),
                  protected <= (1 << 52), estimate <= (1 << 52) - protected else {
                throw invalid("Enter a nonnegative interactive fuel reserve and a reset window of 1 to 604800 seconds.")
            }
            spare = MissionSpareCapacity(interactiveReserveMicrofuel: protected, withinSecs: window)
        }
        return MissionBrief(title: title, project: project, cwd: cwd, instructions: instructions, workClass: workClass,
                            dailyMicrofuel: daily, capacityMicrofuel: capacity, estimateMicrofuel: estimate, wake: when, sourceTaskId: sourceTaskId, spareCapacity: spare)
    }
}
