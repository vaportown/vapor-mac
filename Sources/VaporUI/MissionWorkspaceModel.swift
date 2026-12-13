// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

@MainActor
@Observable
final class MissionWorkspaceModel {
    enum Screen { case list, detail, editor }
    enum Interview { case mission, routing, sharedFuel }
    var screen = Screen.list
    var host: String?
    var rows: [VaporMission] = []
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
    var alert: String?
    var answer = ""
    var keep = false
    var grant = ""
    var eventId = ""
    var notes = ""
    var showingGrant = false
    var confirmingEnd = false
    var draft = MissionDraft() {
        didSet {
            if draft.project != oldValue.project || draft.cwd != oldValue.cwd { clearInteraction() }
            else if draft.workClass != oldValue.workClass { preview = nil }
        }
    }
    private var editorOrigin: MissionDraft?
    var hasUnsentInput: Bool {
        (screen == .editor && draft != editorOrigin) || !answer.isEmpty
            || !eventId.isEmpty || !notes.isEmpty || !grant.isEmpty
    }
    private(set) var listCursor: String?
    private(set) var passCursor: String?
    private(set) var nextList: String?
    private(set) var nextPass: String?
    private var active: Task<Void, Never>?
    private let client: VaporClient
    private let changed: @MainActor () -> Void
    private let journal: MissionCommandJournal

    init(client: VaporClient, host: String?, journal: MissionCommandJournal = .shared, changed: @escaping @MainActor () -> Void = {}) {
        self.changed = changed
        self.journal = journal
        self.client = client
        self.host = host
    }

    private func clearInteraction() {
        notes = ""
        grant = ""
        eventId = ""
        answer = ""
        keep = false
        confirmingEnd = false
        showingGrant = false
        interview = nil
        routing = nil
        fuelPool = nil
        preview = nil
        question = nil
        historicQuestion = nil
    }

    private func adopt(_ mission: VaporMission) {
        if current?.host != mission.host || current?.id != mission.id || current?.brief.project != mission.brief.project || current?.brief.cwd != mission.brief.cwd {
            clearInteraction()
        } else if current?.nextWorkClass != mission.nextWorkClass || current?.brief.workClass != mission.brief.workClass {
            preview = nil
        }
        if current?.brief.wake.kind != mission.brief.wake.kind || current?.brief.wake.questionId != mission.brief.wake.questionId {
            question = nil
            answer = ""
            keep = false
        }
        if current?.fundingPool != mission.fundingPool { fuelPool = nil }
        current = mission
    }

    var linkedQuestion: ForumQuestion? {
        guard let current, current.host == host, current.brief.wake.kind == .question,
              let question, question.project == current.brief.project, question.id == current.brief.wake.questionId else { return nil }
        return question
    }

    static func state(_ mission: VaporMission, question: ForumQuestion? = nil) -> String {
        if mission.status != .active { return mission.status.rawValue.capitalized }
        if mission.activeRunId != nil { return "Pass admitted" }
        if mission.pendingWake { return mission.balanceMicrofuel < mission.brief.estimateMicrofuel ? "Waiting for fuel" : "Ready for a pass" }
        switch mission.brief.wake.kind {
        case .question:
            guard let question, question.id == mission.brief.wake.questionId,
                  question.project == mission.brief.project else { return "Linked Forum question" }
            // Older ledgers omit an answered wake until admission. A later pass can also reuse a consumed question.
            return question.answer == nil ? "Waiting for a Forum answer" : "Forum answer received"
        case .event: return "Waiting for an event"
        case .at, .interval: return "Scheduled"
        case .manual: return "Waiting for you"
        }
    }

    func readFuelShares() async throws {
        fuelPool = nil
        guard let host, let mission = current, let poolId = mission.fundingPool else { return }
        let pool = try await client.missionFuelPool(host: host, id: poolId)
        try Task.checkCancellation()
        guard self.host == host, current?.id == mission.id, current?.fundingPool == poolId else { return }
        guard pool.weights[mission.id] != nil else {
            throw VaporClientError.httpError(statusCode: 409, message: "This Mission’s share changed on its host. Reload the Mission to see its current allocation.")
        }
        fuelPool = pool
    }

    func stop() {
        active?.cancel()
        active = nil
        busy = false
    }

    func work(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        alert = nil
        active = Task {
            defer { if !Task.isCancelled { self.busy = false } }
            do { try await operation() }
            catch where Task.isCancelled {}
            catch VaporClientError.httpError(404, _) {
                self.alert = self.screen == .list ? "Missions need Vapor 0.7.0 or later on the selected host. Check its version and reconnect." : "This record is unavailable on the selected host. Refresh to check again."
            }
            catch { self.alert = error.localizedDescription }
        }
    }

    func list(after: String? = nil) async throws {
        let page = try await client.missions(host: host, after: after)
        try Task.checkCancellation()
        host = page.host
        pending = try await journal.pending(client.mode, host: page.host)
        try Task.checkCancellation()
        rows = page.missions
        listCursor = after
        nextList = page.nextCursor
        loaded = true
        screen = .list
    }

    func open(_ id: String) async throws {
        guard let host else { return }
        let mission = try await client.mission(host: host, id: id)
        try Task.checkCancellation()
        guard self.host == host else { return }
        try await showDetail(mission)
    }

    func openFromGrid(_ id: String) async throws {
        guard let host else { throw VaporClientError.invalidResponse }
        pending = try await journal.pending(client.mode, host: host)
        try Task.checkCancellation()
        do { try await open(id) } catch VaporClientError.httpError(404, _) {
            alert = "This Mission is unavailable on the selected host."
        }
    }

    private func showDetail(_ mission: VaporMission) async throws {
        let host = mission.host
        adopt(mission)
        passes = []
        recentPassFuel = RecentPassFuel()
        passCursor = nil
        nextPass = nil
        screen = .detail
        // Keep the live brief visible if either ancillary read is unavailable.
        var failures: [String] = []
        if let questionId = mission.brief.wake.questionId, mission.brief.wake.kind == .question {
            do {
                let reply = try await client.missionQuestion(host: host, project: mission.brief.project, id: questionId)
                try Task.checkCancellation()
                guard self.host == host, current == mission else { return }
                question = reply
                if reply.answer != nil { answer = ""; keep = false }
            } catch {
                try Task.checkCancellation()
                guard self.host == host, current == mission else { return }
                question = nil
                failures.append("Forum question: " + error.localizedDescription)
            }
        }
        do { try await history(after: nil) }
        catch { failures.append("Pass history: " + error.localizedDescription) }
        try Task.checkCancellation()
        if !failures.isEmpty { alert = failures.joined(separator: "\n") }
    }

    func refreshLive(_ id: String) async throws {
        guard let host, let prior = current, prior.id == id else { return }
        let updated = try await client.mission(host: host, id: id)
        try Task.checkCancellation()
        guard self.host == host, current == prior else { return }
        if updated.revision != prior.revision || (updated.brief.wake.kind == .question && linkedQuestion?.answer == nil) {
            try await showDetail(updated)
        } else {
            current = updated
            try await history(after: nil)
        }
    }

    func history(after: String?) async throws {
        guard let host, let current else { return }
        let page = try await client.missionPasses(host: host, mission: current.id, after: after)
        try Task.checkCancellation()
        guard self.host == host, self.current?.id == current.id else { return }
        if after == nil { recentPassFuel = RecentPassFuel(page.passes) }
        passes = page.passes
        nextPass = page.nextCursor
        passCursor = after
    }

    func edit(_ record: VaporMission?, seed: TaskRecord?, project: ProjectInfo?) {
        clearInteraction()
        current = record
        draft = MissionDraft(record: record, seed: seed, project: project)
        editorOrigin = draft
        screen = .editor
        alert = nil
    }

    func issue(_ action: MissionCommand.Action) {
        guard pending == nil, let host else { return }
        pending = MissionCommand(missionId: current?.id ?? UUID().uuidString.lowercased(), host: host,
                                 expectedRevision: current?.revision ?? 0, action: action)
        retry()
    }

    func retry() {
        guard let pending, pending.host == host else { return }
        work {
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
            self.pending = nil
            self.adopt(record)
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

    func interview(_ topic: Interview, notes: String, project: String, cwd: String) {
        guard let host else { return }
        let purpose: String
        switch topic {
        case .routing:
            purpose = "Help me choose my Vapor routing preferences on this host. Run vapor routing show. Interview me about taste, complex and routine work. Preview eligible models with vapor routing preview. After I accept the family order, save with vapor routing set --json-stdin."
        case .sharedFuel:
            guard let mission = current, mission.brief.project == project, mission.brief.cwd == cwd else { return }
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
            guard (response.task.hostId == host || (response.task.hostId == nil && !self.client.mode.isCloudRelay)),
                  response.task.project == project, response.task.cwd == cwd else { throw VaporClientError.invalidResponse }
            self.interview = response.task
        }
    }

    func openPastQuestion(_ id: String, project: String) {
        guard let host else { return }
        work {
            let result = try await self.client.missionQuestion(host: host, project: project, id: id)
            try Task.checkCancellation()
            self.historicQuestion = result
        }
    }

    func submitAnswer() {
        guard let host, let question = linkedQuestion, let current, question.isUnansweredOwnerQuestion else { return }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        work {
            let reply = try await self.client.answerForumQuestion(questionId: question.id, payload: .init(answer: text, keepDecision: self.keep),
                                                                  hostId: host, project: question.project)
            try Task.checkCancellation()
            guard reply.id == question.id, reply.project == question.project, reply.answer == text else { throw VaporClientError.invalidResponse }
            try await self.open(current.id)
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
            guard !event.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw invalid("Enter the event name this Mission waits for.") }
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
