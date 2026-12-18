// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporUI
#if DEBUG
@testable import VaporApp
#endif

final class MissionTestProtocol: URLProtocol, @unchecked Sendable {
    final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [Data] = []
        private var revision = 2
        private var eventKey: String?

        func event(_ key: String?, revision: Int) {
            lock.withLock {
                self.eventKey = key
                self.revision = revision
            }
        }
        private var grants = 0
        private var pageLimit: Int?
        private var listPages: [[String]] = []
        func list(_ pages: [[String]]) { lock.withLock { listPages = pages } }
        private var explicitCursor = true
        private var requests: [(Int, String?)] = []
        private var poolNeedsUpdate = false
        enum QuestionRead { case unanswered, answered, lostReceipt, conflict, changedWake, expired, otherHost, otherProject, otherQuestion, changedBody }
        private var questionRead: QuestionRead?
        private var passReads = 0
        private var historyPage: Data?
        func history(_ page: Data) { lock.withLock { historyPage = page } }
        func passReadCount() -> Int { lock.withLock { passReads } }
        private var questionReads = 0
        private var answers = 0
        func answerCount() -> Int { lock.withLock { answers } }
        func question(_ response: QuestionRead) { lock.withLock { questionRead = response } }
        func questionReadCount() -> Int { lock.withLock { questionReads } }
        static let poolUpdateMessage = "Remote fuel pools require a stable Vapor host 0.7.2 or later. Update the selected host or run vapor mission pool and vapor mission share directly on it."

        func paging(maximum: Int, explicit: Bool) {
            lock.withLock { pageLimit = maximum; explicitCursor = explicit; requests = [] }
        }
        func seenLimits() -> [Int] { lock.withLock { requests.map(\.0) } }
        func seenCursors() -> [String?] { lock.withLock { requests.map(\.1) } }

        func reset() { lock.withLock { chats = []; reportedChat = nil; listed = []; loseReceipt = false; writes = []; revision = 2; eventKey = nil; grants = 0; pageLimit = nil; listPages = []; requests = []; reportedHost = "studio"; poolNeedsUpdate = false; questionRead = nil; questionReads = 0; passReads = 0; historyPage = nil; answers = 0; outage = nil } }
        func evidence() -> ([Data], Int) { lock.withLock { (writes, grants) } }

        private var chats: [DispatchRequest] = []
        private var listed: [TaskRecord] = []
        private var loseReceipt = false
        func loseNextChatReceipt() { lock.withLock { loseReceipt = true } }
        func listChats(_ tasks: [TaskRecord]) { lock.withLock { listed = tasks } }
        func listedChats() -> [TaskRecord] { lock.withLock { listed } }
        private var reportedChat: (task: String, session: String?)?
        func reportNextChat(task: String, session: String?) { lock.withLock { reportedChat = (task, session) } }
        func dispatched() -> [DispatchRequest] { lock.withLock { chats } }
        func revise() { lock.withLock { revision += 1 } }
        private var reportedHost = "studio"
        private var outage: Int?
        func failReads(_ status: Int?) { lock.withLock { outage = status } }

        func report(host: String) { lock.withLock { reportedHost = host } }
        func requirePoolUpdate(_ required: Bool) { lock.withLock { poolNeedsUpdate = required } }

        private func payload(_ request: URLRequest) throws -> Data {
            if let data = request.httpBody { return data }
            guard let stream = request.httpBodyStream else { throw URLError(.badURL) }
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                guard count >= 0 else { throw URLError(.networkConnectionLost) }
                if count == 0 { return data }
                data.append(contentsOf: bytes.prefix(count))
            }
        }

        func respond(_ request: URLRequest) throws -> (Int, Data) {
            try lock.withLock {
                if let outage {
                    if outage == 0 { throw URLError(.networkConnectionLost) }
                    return (outage, Data())
                }
                guard let url = request.url else { throw VaporClientError.invalidURL }
                if url.lastPathComponent == "tasks", request.httpMethod == "GET" {
                    return (200, try JSONEncoder().encode(listed))
                }
                if url.lastPathComponent == "dispatch" {
                    let input = try JSONDecoder().decode(DispatchRequest.self, from: payload(request))
                    guard input.hostId == "studio", let project = input.project, let cwd = input.cwd else { throw VaporClientError.invalidURL }
                    chats.append(input)
                    let id = reportedChat?.task ?? (chats.count == 1 ? "talk" : "talk-\(chats.count)")
                    let task = TaskRecord(id: id, prompt: input.prompt, title: "Shared fuel", provider: .codex, cwd: cwd,
                                          project: project, rexSession: "app", sessionId: reportedChat?.session,
                                          state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: reportedHost)
                    reportedChat = nil
                    listed.append(task)
                    if loseReceipt {
                        loseReceipt = false
                        throw URLError(.networkConnectionLost)
                    }
                    return (200, try JSONEncoder().encode(DispatchResponse(task: task)))
                }
                guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
                    URLQueryItem(name: "host_id", value: "studio")) == true else { throw VaporClientError.invalidURL }
                func row() -> [String: Any] {
                    if questionRead != nil, questionRead != .changedWake {
                        // Vapor 0.7.3 list and detail after a 500-fuel pass on a 400-fuel balance.
                        return ["id":"welcome", "host":"studio", "revision":5, "status":"active", "pending_wake":false,
                                "balance_microfuel": -99_965_278, "goals":[], "next_work_class":"complex",
                                "brief":["title":"Keep the synth guide playable", "project":"app", "cwd":"/work/app",
                                         "instructions":"Repair the sample project", "work_class":"taste", "daily_microfuel":200_000_000,
                                         "estimate_microfuel":200_000_000, "capacity_microfuel":400_000_000,
                                         "wake":["kind":"question", "question_id":"q-preset"]]]
                    }
                    let wake = eventKey.map { ["kind": "event", "key": $0] } ?? ["kind": "manual"]
                    return ["id":"welcome", "host":"studio", "revision":revision, "status":"active",
                     "funding_pool":"studio-days", "balance_microfuel": 100 + 10 * grants, "pending_wake":false, "goals":[],
                     "brief":["title":"Review onboarding", "project":"app", "cwd":"/work/app", "instructions":"Check the welcome screen.",
                              "work_class":"taste", "daily_microfuel":10, "estimate_microfuel":10, "capacity_microfuel":150, "wake":wake]]
                }
                if !listPages.isEmpty, url.lastPathComponent == "missions" {
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    let after = query?.first { $0.name == "after" }?.value
                    let index = after == nil ? 0 : (listPages.firstIndex { $0.last == after } ?? listPages.count) + 1
                    guard listPages.indices.contains(index) else { throw VaporClientError.invalidURL }
                    requests.append((listPages[index].count, after))
                    let rows = listPages[index].map { row().merging(["id": $0]) { _, id in id } }
                    var page: [String: Any] = ["host": "studio", "missions": rows, "next_cursor": NSNull()]
                    if index + 1 < listPages.count { page["next_cursor"] = listPages[index].last }
                    return (200, try JSONSerialization.data(withJSONObject: page))
                }
                if let pageLimit {
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let after = query.first { $0.name == "after" }?.value
                    let limit = Int(query.first { $0.name == "limit" }?.value ?? "") ?? -1
                    requests.append((limit, after))
                    guard limit <= pageLimit else { return (413, Data()) }
                    let next = after == nil ? "m1" : "m2"
                    let isHistory = url.lastPathComponent == "passes"
                    var mission = row()
                    mission["id"] = next
                    let pass: [String:Any] = ["id":next, "mission_id":"welcome", "started_at_secs":4, "reserved_microfuel":10,
                                              "launch_claimed":false, "estimated_settlement":false, "routes":[]]
                    var payload: [String:Any] = ["host":"studio", isHistory ? "passes" : "missions":after == "m2" ? [] : [isHistory ? pass : mission]]
                    if explicitCursor { payload["next_cursor"] = after == nil ? next as Any : NSNull() }
                    return (200, try JSONSerialization.data(withJSONObject: payload))
                }
                let result: Any
                switch url.lastPathComponent {
                case "answer":
                    guard request.httpMethod == "POST", url.path == "/api/relay/v1/forum/questions/q-preset/answer" else {
                        throw VaporClientError.invalidURL
                    }
                    answers += 1
                    if questionRead == .lostReceipt {
                        questionRead = .conflict
                        throw URLError(.networkConnectionLost)
                    }
                    if questionRead == .conflict { return (409, Data()) }
                    let changed = questionRead == .otherQuestion
                    outage = questionRead == .expired ? 0 : nil
                    result = ["id":"q-preset", "project":"app", "audience":"owner", "author":"mission",
                              "question": changed ? "Which preset closes the guide?" : "Which preset opens the guide?",
                              "answer": questionRead == .answered ? "[redacted]" : "Lantern",
                              "answered_by":"owner", "promoted_decision_id":"decision-1",
                              "created_at_secs":12, "updated_at_secs":24]
                case "q-preset":
                    questionReads += 1
                    guard let questionRead, url.path == "/api/relay/v1/forum/questions/q-preset",
                          request.value(forHTTPHeaderField: "Authorization") == "Bearer preview",
                          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(
                            URLQueryItem(name: "project", value: "app")) == true else { return (403, Data()) }
                    if questionRead == .expired { return (401, Data()) }
                    var question: [String: Any] = ["id": questionRead == .otherQuestion ? "other" : "q-preset",
                        "project": questionRead == .otherProject ? "docs" : "app", "audience":"owner", "author":"mission",
                        "question":"Which preset opens the guide?", "created_at_secs":12, "updated_at_secs":23]
                    if questionRead == .changedBody { question["question"] = "A different prompt" }
                    else if questionRead != .unanswered, questionRead != .changedWake {
                        question["answer"] = "Lantern"
                        if questionRead != .conflict { question["promoted_decision_id"] = "decision-1" }
                    }
                    result = ["host": questionRead == .otherHost ? "other" : "studio", "question":question]
                case "studio-days":
                    if poolNeedsUpdate {
                        let error = ["error": ["code": "HOST_UPDATE_REQUIRED", "message": Self.poolUpdateMessage]]
                        return (409, try JSONSerialization.data(withJSONObject: error))
                    }
                    result = ["host":reportedHost, "id":"studio-days", "revision":3, "daily_microfuel":90_000_000,
                              "weights":["welcome":2, "config_dir":1, "transcript_path":3]]
                case "missions": result = ["host":"studio", "missions":[row()]]
                case "welcome": result = row()
                case "docs":
                    var other = row()
                    other["id"] = "docs"
                    var brief = other["brief"] as! [String: Any]
                    brief["project"] = "docs"
                    brief["cwd"] = "/work/docs"
                    other["brief"] = brief
                    result = other
                case "passes":
                    passReads += 1
                    if let historyPage { return (200, historyPage) }
                    result = ["host":"studio", "passes":[]]
                case "commands":
                    let body = try payload(request)
                    let input = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                    guard input?["expected_revision"] as? Int == 2, input?["mission_id"] as? String == "welcome",
                          (input?["action"] as? [String:Any])?["kind"] as? String == "grant" else { throw URLError(.badURL) }
                    if writes.isEmpty {
                        writes.append(body)
                        grants += 1
                        revision += 1
                        throw URLError(.networkConnectionLost)
                    }
                    guard writes.first == body else { return (409, Data(#"{"error":"Mission revision changed."}"#.utf8)) }
                    writes.append(body)
                    result = row()
                default: return (404, Data())
                }
                return (200, try JSONSerialization.data(withJSONObject: result))
            }
        }
    }

    static let host = Host()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, bytes) = try Self.host.respond(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
final class MissionRecoveryTests: XCTestCase {
    // spec[verify list.create-target]
    func testNewMissionOpensAnUnsentEditorWithoutChangingThePrompt() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = MissionCommandJournal(root: root)
        let prompt = CurrentPromptDraft()
        let project = ProjectInfo(name: "Letters", path: "/work/b", activeRexSession: false, hostId: "studio")
        prompt.edit(text: "Review the invitation")
        prompt.setDestination(host: "studio", project: project.name)
        let revision = prompt.revision
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        try await model.startBrief(prompt: prompt, projects: [project])
        XCTAssertEqual(model.screen, .editor)
        XCTAssertNil(model.current)
        XCTAssertEqual(model.draft.instructions, prompt.body.text)
        XCTAssertEqual(model.draft.project, project.name)
        XCTAssertEqual(prompt.revision, revision)
        model.draft.instructions = "Private change"
        try await model.startBrief(prompt: nil, projects: [])
        XCTAssertEqual(model.draft.instructions, "Private change")
        XCTAssertEqual(prompt.body.text, "Review the invitation")
        prompt.setDestination(host: "office", project: project.name)
        let other = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        try await other.startBrief(prompt: prompt, projects: [project])
        XCTAssertEqual(other.screen, .editor)
        XCTAssertTrue(other.draft.instructions.isEmpty)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    // spec[verify list.create-target]
    func testPromptStartsAnUnsentBriefOnTheSelectedHostAndProject() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://relay.example")!, token: "preview"), session: .shared)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        model.loaded = true
        let prompt = CurrentPromptDraft()
        let text = "  Review cafe\u{301}.\nKeep the accents.\n"
        prompt.edit(text: text)
        let other = ProjectInfo(name: "Archive", path: "/work/a", activeRexSession: false, hostId: "studio")
        let selected = ProjectInfo(name: "Letters", path: "/work/b", activeRexSession: false, hostId: "studio")
        let projects = [other, selected]
        prompt.setDestination(host: "other", project: selected.name)
        XCTAssertNil(model.briefFromPrompt(prompt, projects: projects))
        prompt.setDestination(host: "studio", project: selected.name)
        XCTAssertNil(model.briefFromPrompt(prompt, projects: [other]))
        XCTAssertNil(model.briefFromPrompt(prompt, projects: [selected, selected]))
        let revision = prompt.revision
        let brief = try XCTUnwrap(model.briefFromPrompt(prompt, projects: projects))
        model.beginBrief(brief)
        XCTAssertEqual(model.screen, .editor)
        XCTAssertTrue(model.draft.instructions.utf8.elementsEqual(text.utf8))
        XCTAssertEqual(model.draft.project, selected.name)
        XCTAssertEqual(model.draft.cwd, selected.path)
        XCTAssertEqual(model.draft.wake, .manual)
        XCTAssertNil(model.draft.sourceTaskId)
        XCTAssertNil(model.pending)
        XCTAssertTrue(model.draft.title.isEmpty && model.draft.daily.isEmpty)
        XCTAssertTrue(prompt.body.text.utf8.elementsEqual(text.utf8))
        XCTAssertEqual(prompt.revision, revision)
        model.draft.instructions = "Revised"
        model.beginBrief(brief)
        XCTAssertEqual(model.draft.instructions, "Revised")
        XCTAssertTrue(model.hasUnsentInput)
    }

    // spec[verify list.create-target] spec[verify compose.send.observed-revision]
    func testPromptReviewRequiresTheSameDraftAndProjectAfterLoadingMissions() throws {
        let prompt = CurrentPromptDraft()
        prompt.edit(text: "Review the sample.")
        let project = ProjectInfo(name: "Letters", path: "/work/café", activeRexSession: false, hostId: "studio")
        let moved = ProjectInfo(name: "Letters", path: "/work/cafe\u{301}", activeRexSession: false, hostId: "studio")
        prompt.setDestination(host: nil, project: project.name)
        XCTAssertNil(MissionPromptReview(prompt, projects: [project]))
        prompt.setDestination(host: "studio", project: project.name)
        XCTAssertNil(MissionPromptReview(prompt, projects: [project, project]))
        let review = try XCTUnwrap(MissionPromptReview(prompt, projects: [project]))
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal)), host: "studio")
        func open(_ projects: [ProjectInfo]) {
            model.beginBrief(review, prompt: prompt, projects: projects)
        }
        open([project])
        XCTAssertEqual(model.screen, .list)
        model.loaded = true
        model.pending = .init(missionId: "welcome", host: "studio", expectedRevision: 4, action: .init(.pause))
        open([project])
        XCTAssertEqual(model.screen, .list)
        model.pending = nil
        model.host = "other"
        open([project])
        XCTAssertEqual(model.screen, .list)
        model.host = "studio"
        XCTAssertFalse(model.loaded)
        model.loaded = true
        open([moved])
        XCTAssertEqual(model.screen, .list)
        prompt.edit(text: "Another request.")
        prompt.edit(text: "Review the sample.")
        open([project])
        XCTAssertEqual(model.screen, .list)
        let latest = try XCTUnwrap(MissionPromptReview(prompt, projects: [project]))
        model.beginBrief(latest, prompt: prompt, projects: [project])
        XCTAssertEqual(model.screen, .editor)
        XCTAssertTrue(model.draft.cwd.utf8.elementsEqual(project.path.utf8))
        XCTAssertEqual(model.draft.instructions, prompt.body.text)
        XCTAssertNil(model.pending)
        XCTAssertFalse(model.hasUnsentInput)
        prompt.edit(capture: ReviewedCapture(kind: .text, data: Data("private".utf8)))
        XCTAssertNil(MissionPromptReview(prompt, projects: [project]))
    }

    func testOnlyCompleteTextCanBecomeABriefAndTheProjectIsNeverGuessed() throws {
        let client = VaporClient(mode: .local(.defaultLocal), session: .shared)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        model.loaded = true
        let projects = ["One", "Two"].map { ProjectInfo(name: $0, path: "/work/" + $0, activeRexSession: false) }
        let prompt = CurrentPromptDraft()
        func brief() -> MissionDraft? { model.briefFromPrompt(prompt, projects: projects) }
        prompt.edit(text: " \n")
        XCTAssertNil(brief())
        prompt.edit(text: "@other Check the installation guide.")
        let unscoped = try XCTUnwrap(model.briefFromPrompt(prompt, projects: [projects[0]]))
        XCTAssertEqual(unscoped.project, "")
        XCTAssertEqual(unscoped.cwd, "")
        let editor = UUID()
        prompt.compositionChanged(editor, active: true)
        XCTAssertNil(brief())
        prompt.compositionChanged(editor, active: false)
        prompt.edit(attachments: [ComposerAttachment(kind: .text, path: "/work/note")])
        XCTAssertNil(brief())
        prompt.edit(attachments: [])
        let draft = try XCTUnwrap(brief())
        XCTAssertEqual(draft.project, "")
        XCTAssertEqual(draft.cwd, "")
        model.busy = true
        model.beginBrief(draft)
        XCTAssertEqual(model.screen, .list)
        model.busy = false
        prompt.beginSpeech(UUID(), at: nil)
        XCTAssertNil(brief())
    }

    #if DEBUG
    // spec[verify list.create-target]
    func testNewMissionActionsOpenTheEditorAtCompactAndWideWidths() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let fixture = MissionTestProtocol.host
        fixture.reset()
        defer { fixture.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = MissionCommandJournal(root: root)
        let walk = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        for (width, copy) in [(320, true), (780, false)] {
            let text = copy ? "Check the installation guide." : ""
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [], dispatchPrompt: text)
            let window = MainWindowModel(defaults: nil)
            if !copy { window.request(.write(.expanded), store: store) }
            let sidebar = MainSidebarView(store: store, model: window, overlayCoordinator: VaporOverlayCoordinator(),
                                          isCompact: copy, route: store.promptRoute, composerID: UUID(),
                                          needsSetup: false, status: nil, showsComposer: true)
                .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
                .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
            let size = CGSize(width: width, height: 540)
            try SnapshotRenderer.renderPNG(view: sidebar, to: scratch, size: size) { host in
                let create = try SnapshotRenderer.element(in: host, id: "vapor.main.newMission", enabled: true)
                if copy, let walk {
                    try SnapshotRenderer.writePNG(host, to: walk.appendingPathComponent("mission-choice.png"), size: size)
                }
                XCTAssertEqual(create.accessibilityPerformPress?(), true)
            }
            XCTAssertTrue(window.showsMissions)
            XCTAssertNil(window.missionAnswer)
            let model = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
            try await model.startBrief(prompt: store.currentDraft, projects: [])
            XCTAssertEqual(model.screen, .editor)
            XCTAssertEqual(model.draft.instructions, text)
            XCTAssertEqual(store.currentDraft.body.text, text)
            XCTAssertTrue(fixture.evidence().0.isEmpty)
            var page = MissionPageView(journey: model)
            page.startsBrief = true
            page.close = {}
            let view = page.foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
                .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
            let file = walk?.appendingPathComponent(copy ? "prompt-brief.png" : "blank-brief.png") ?? scratch
            try SnapshotRenderer.renderPNG(view: view, to: file, size: size) { host in
                _ = try SnapshotRenderer.element(in: host, text: "New Mission", inScroll: true)
            }
            try await SessionMissionWalk.exercise(width: size.width, images: walk)
        }
    }
    #endif

    // spec[verify field.forum.discussions]
    func testConfirmedAnswerSurvivesRedactionAndRefreshLossButNotAChangedQuestion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MissionTestProtocol.host
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        for outcome in [MissionTestProtocol.Host.QuestionRead.answered, .expired, .otherQuestion] {
            host.reset()
            defer { host.reset() }
            host.question(.unanswered)
            let model = MissionWorkspaceModel(client: client, host: "studio")
            try await model.open("welcome")
            model.answer = "Lantern"
            model.keep = true
            let requestsBefore = host.answerCount()
            host.question(outcome)
            model.submitAnswer()
            try await finish(model)
            XCTAssertEqual(host.answerCount() - requestsBefore, 1)
            if outcome == .otherQuestion {
                XCTAssertNotNil(model.alert)
                XCTAssertEqual(model.answer, "Lantern")
                XCTAssertTrue(model.keep)
                XCTAssertNil(model.linkedQuestion?.answer)
            } else {
                XCTAssertEqual(model.linkedQuestion?.answer, outcome == .answered ? "[redacted]" : "Lantern")
                XCTAssertEqual(model.linkedQuestion?.keptDecisionId, "decision-1")
                XCTAssertFalse(model.hasUnsentInput)
                XCTAssertTrue(model.canRefresh)
                XCTAssertEqual(model.alert != nil, outcome == .expired)
                model.submitAnswer()
                XCTAssertFalse(model.busy)
                XCTAssertEqual(host.answerCount() - requestsBefore, 1)
            }
        }
    }

    func testASecondOutageRetainsANewBriefUntilAnExplicitReadSucceeds() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = MissionCommandJournal(root: root)
        let first = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        let fresh = MissionWorkspaceModel(client: client, host: nil, journal: journal)
        let hold = MissionWorkspaceModel.Interruption()
        _ = hold.attach(first)
        first.edit(nil, seed: nil, project: nil)
        first.draft.instructions = "Check the notes"
        hold.detach(first)
        XCTAssertTrue(first.draft.instructions.isEmpty)
        XCTAssertTrue(hold.attach(first))
        await hold.recover(first)
        XCTAssertEqual(first.draft.instructions, "Check the notes")
        hold.detach(first)
        XCTAssertTrue(hold.attach(fresh))
        for code in [0, 503, 408, 429, 502, 504] {
            host.failReads(code)
            await hold.recover(fresh)
            XCTAssertTrue(hold.hasInput, "Lost the draft after status \(code)")
            XCTAssertTrue(hold.waiting)
            XCTAssertTrue(fresh.draft.instructions.isEmpty)
        }
        host.failReads(nil)
        await hold.recover(fresh)
        XCTAssertEqual(fresh.draft.instructions, "Check the notes")
        XCTAssertEqual(fresh.host, "studio")
        XCTAssertFalse(hold.hasInput)
        XCTAssertFalse(hold.waiting)
        fresh.pending = MissionCommand(missionId: "welcome", host: "studio", expectedRevision: 2, action: .init(.pause))
        hold.detach(fresh)
        XCTAssertFalse(hold.hasInput, "The command journal owns pending writes.")
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testOnlyTheSameMissionCanResumeAnInterruptedBrief() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let journal = MissionCommandJournal(root: root)
        func page(_ host: String = "studio", token: String = "preview") -> MissionWorkspaceModel {
            let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: token),
                                     session: session)
            return MissionWorkspaceModel(client: client, host: host, journal: journal)
        }
        let hold = MissionWorkspaceModel.Interruption()
        let first = page()
        XCTAssertFalse(hold.attach(first))
        try await first.open("welcome")
        first.fieldDrafts = [UUID()]
        hold.detach(first)
        let reader = page()
        XCTAssertTrue(hold.attach(reader))
        await hold.recover(reader)
        XCTAssertEqual(reader.screen, .detail)
        XCTAssertEqual(reader.current?.id, "welcome")
        XCTAssertTrue(reader.fieldDrafts.isEmpty)
        first.fieldDrafts = []
        XCTAssertFalse(hold.attach(first))
        try await first.open("welcome")
        first.edit(first.current, seed: nil, project: nil)
        first.draft.instructions = "  preserve these exact bytes cafe\u{301}\n"
        let instructions = first.draft.instructions
        first.confirmingEnd = true
        hold.detach(first)
        XCTAssertTrue(hold.hasInput)
        let restored = page()
        XCTAssertTrue(hold.attach(restored))
        await hold.recover(restored)
        XCTAssertFalse(hold.hasInput)
        XCTAssertEqual(restored.screen, .editor)
        XCTAssertTrue(SessionIdentity.same(restored.draft.instructions, instructions))
        XCTAssertTrue(restored.hasUnsentInput)
        XCTAssertFalse(restored.confirmingEnd)
        XCTAssertFalse(restored.keep)
        XCTAssertFalse(restored.busy)
        XCTAssertNil(restored.pending)

        restored.draft.instructions = "the more recent edit"
        hold.detach(restored)
        hold.detach(first)
        let latest = page()
        XCTAssertTrue(hold.attach(latest))
        await hold.recover(latest)
        XCTAssertEqual(latest.draft.instructions, "the more recent edit")
        for replacement in [page("another"), page(token: "new-pairing"), page()] {
            host.event(nil, revision: 2)
            try await latest.open("welcome")
            latest.edit(latest.current, seed: nil, project: nil)
            latest.draft.instructions = "another edit"
            _ = hold.attach(latest)
            hold.detach(latest)
            host.event(nil, revision: 3)
            XCTAssertTrue(hold.attach(replacement))
            await hold.recover(replacement)
            XCTAssertFalse(hold.hasInput)
            XCTAssertFalse(replacement.hasUnsentInput)
            XCTAssertTrue(replacement.draft.instructions.isEmpty)
            XCTAssertNil(replacement.current)
        }
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testAnOfflineMacKeepsAnUnsentAnswerForTheSameQuestion() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        host.question(.unanswered)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let mode = RelayConnectionMode.cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview")
        let client = VaporClient(mode: mode, session: session)
        let other = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "other"),
                                session: session)
        final class Edits {
            var present = false {
                didSet { if oldValue && !present { dropped = true } }
            }
            var dropped = false
        }
        let edits = Edits()
        func workspace(online: Bool, listed: Bool = true, useOtherAccount: Bool = false) -> some View {
            let row = HostSummary(hostId: "studio", name: "Studio", online: online, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
            return VaporMissionWorkspace(client: useOtherAccount ? other : client, hosts: listed ? [row] : [],
                                         host: row.hostId, projects: [], online: true, allowFieldReads: false,
                                         seed: nil, initialMission: "welcome", close: {}) { _ in }
                .onPreferenceChange(VaporMissionHasInput.self) { edits.present = $0 }
        }
        let view = NSHostingView(rootView: workspace(online: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }

        func answer(_ node: NSView) -> NSTextField? {
            if let field = node as? NSTextField, field.isEditable { return field }
            for child in node.subviews {
                if let field = answer(child) { return field }
            }
            return nil
        }
        func settle(until ready: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(2)
            repeat {
                view.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < end
        }

        try await settle { answer(view) != nil }
        let field = try XCTUnwrap(answer(view))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Review Thursday", replacementRange: editor.selectedRange())
        XCTAssertTrue(window.makeFirstResponder(nil))
        try await settle { edits.present }
        XCTAssertTrue(edits.present)
        XCTAssertEqual(field.stringValue, "Review Thursday")

        view.rootView = workspace(online: false)
        try await settle { answer(view) == nil }
        XCTAssertNil(answer(view))
        XCTAssertEqual(host.questionReadCount(), 1)
        XCTAssertTrue(edits.present)
        view.rootView = workspace(online: true)
        try await settle { answer(view) != nil }
        XCTAssertEqual(host.questionReadCount(), 2)
        XCTAssertFalse(edits.dropped, "The grid can close an editor as soon as its input preference falls.")
        XCTAssertEqual(answer(view)?.stringValue, "Review Thursday")

        // Retiring the host or the pairing during sleep must end the editor visit.
        for removeHost in [true, false] {
            let next = try XCTUnwrap(answer(view))
            XCTAssertTrue(window.makeFirstResponder(next))
            let input = try XCTUnwrap(next.currentEditor() as? NSTextView)
            input.insertText("Private note", replacementRange: input.selectedRange())
            XCTAssertTrue(window.makeFirstResponder(nil))
            try await settle { edits.present }
            XCTAssertTrue(edits.present)
            view.rootView = workspace(online: false)
            try await settle { answer(view) == nil }
            XCTAssertTrue(edits.present)
            view.rootView = workspace(online: false, listed: !removeHost, useOtherAccount: !removeHost)
            try await settle { !edits.present }
            XCTAssertFalse(edits.present)
            view.rootView = workspace(online: true)
            try await settle { answer(view) != nil }
            XCTAssertEqual(answer(view)?.stringValue, "")
        }
        XCTAssertEqual(host.answerCount(), 0)
    }

    func testInterruptionChecksAnAnswerAgainAndRejectsALateResume() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"),
                                 session: session)
        let journal = MissionCommandJournal(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        func page() -> MissionWorkspaceModel { MissionWorkspaceModel(client: client, host: "studio", journal: journal) }
        let hold = MissionWorkspaceModel.Interruption()
        let first = page()
        func interrupt() async throws {
            host.question(.unanswered)
            try await first.open("welcome")
            first.answer = "Let me check"
            first.keep = true
            first.confirmingEnd = true
            _ = hold.attach(first)
            hold.detach(first)
        }
        for response in [MissionTestProtocol.Host.QuestionRead.unanswered, .answered, .expired, .otherQuestion, .otherHost] {
            try await interrupt()
            host.question(response)
            let second = page()
            XCTAssertTrue(hold.attach(second))
            await hold.recover(second)
            XCTAssertEqual(second.answer, response == .unanswered ? "Let me check" : "")
            XCTAssertFalse(second.confirmingEnd)
            XCTAssertFalse(second.keep)
            XCTAssertFalse(hold.hasInput)
        }
        try await interrupt()
        let second = page()
        XCTAssertTrue(hold.attach(second))
        let latest = page()
        XCTAssertTrue(hold.attach(latest))
        latest.answer = "newer"
        await hold.recover(second)
        XCTAssertTrue(second.answer.isEmpty)
        await hold.recover(latest)
        XCTAssertEqual(latest.answer, "newer")
        XCTAssertFalse(hold.hasInput)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testMissionBackEditRefreshAndReappearanceProtectUnsentReplies() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        host.question(.unanswered)
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))
        try await model.open("welcome")
        model.answer = "Choose the second option"
        host.question(.answered)
        XCTAssertFalse(model.canRefresh)
        XCTAssertFalse(model.needsInitialLoad)
        let back = try XCTUnwrap(model.requestDeparture(.list))
        XCTAssertEqual(model.screen, .detail)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.answer, "Choose the second option")
        // Keeping the reply leaves no queued action. A later edit gets its own choice.
        let edit = try XCTUnwrap(model.requestDeparture(.edit))
        model.discardAndLeave(back)
        XCTAssertFalse(model.busy)
        model.discardAndLeave(edit)
        XCTAssertEqual(model.screen, .editor)
        XCTAssertEqual(model.answer, "")
        XCTAssertFalse(model.hasUnsentInput)
        model.notes = "Keep this with the editor"
        model.discardAndLeave(try XCTUnwrap(model.requestDeparture(.cancel)))
        try await finish(model)
        XCTAssertEqual(model.screen, .detail)
        XCTAssertEqual(model.notes, "")
        XCTAssertTrue(model.canRefresh)
        model.grant = "20"
        model.discardAndLeave(try XCTUnwrap(model.requestDeparture(.list)))
        try await finish(model)
        XCTAssertEqual(model.screen, .list)
        XCTAssertFalse(model.hasUnsentInput)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testMissionDiscardCannotOutliveItsRecordOrLeaveNotesOnTheList() throws {
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: URLSession.shared), host: "studio")
        model.edit(nil, seed: nil, project: nil)
        model.notes = "Discuss the next pass"
        let cancel = try XCTUnwrap(model.requestDeparture(.cancel))
        model.confirmingEnd = true
        model.stop()
        XCTAssertFalse(model.confirmingEnd)
        model.discardAndLeave(cancel)
        XCTAssertEqual(model.screen, .editor)
        XCTAssertEqual(model.notes, "Discuss the next pass")
        model.discardAndLeave(try XCTUnwrap(model.requestDeparture(.cancel)))
        XCTAssertEqual(model.screen, .list)
        XCTAssertFalse(model.hasUnsentInput)
        model.edit(nil, seed: nil, project: nil)
        XCTAssertNil(model.requestDeparture(.cancel))
        XCTAssertEqual(model.screen, .list)
    }

    func testLeavingAMissionProtectsTheKeepDecisionAndExactBriefEdits() {
        let client = VaporClient(mode: .local(.defaultLocal), session: URLSession.shared)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        model.screen = .detail
        model.keep = true
        XCTAssertTrue(model.hasUnsentInput)
        model.keep = false
        XCTAssertFalse(model.hasUnsentInput)

        let original = "Record at the caf\u{e9}"
        let seed = TaskRecord(id: "t", prompt: original, title: "Recording", provider: .codex, cwd: "/work/app",
                              project: "app", rexSession: "app", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        model.edit(nil, seed: seed, project: nil)
        XCTAssertFalse(model.hasUnsentInput)
        model.draft.instructions = "Record at the cafe\u{301}"
        XCTAssertTrue(model.hasUnsentInput)
        model.draft.instructions = original
        XCTAssertFalse(model.hasUnsentInput)
    }

    func testLeavingAPristineMissionDoesNotAskToDiscardAnything() {
        let client = VaporClient(mode: .local(.defaultLocal), session: URLSession.shared)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        model.edit(nil, seed: nil, project: nil)
        XCTAssertFalse(model.hasUnsentInput)
        model.draft.title = "Save a recording"
        XCTAssertTrue(model.hasUnsentInput)
        model.draft.title = ""
        XCTAssertFalse(model.hasUnsentInput)
        model.screen = .detail
        model.answer = "Choose the second option"
        XCTAssertTrue(model.hasUnsentInput)
        model.answer = ""
        XCTAssertFalse(model.hasUnsentInput)
    }

    // spec[verify mission.reader.target]
    // spec[verify mission.reader.composer] spec[verify mission.reader.target]
    func testPhoneMissionChatRechecksTheRecordAndRequiresTheSameVisit() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.openFromGrid("welcome")
        let mission = try XCTUnwrap(model.current)
        let draft = "Could we change the schedule?"
        model.chatDraft = draft
        model.askFromPhone(mission) { _ in false }
        XCTAssertFalse(model.busy)
        var checks = 0
        model.askFromPhone(mission) { _ in checks += 1; return checks < 3 }
        try await finish(model)
        XCTAssertEqual(checks, 3)
        XCTAssertTrue(host.dispatched().isEmpty)
        XCTAssertEqual(model.chatDraft, draft)
        XCTAssertFalse(model.chatUnconfirmed)

        host.revise()
        model.askFromPhone(mission) { $0 == "studio" }
        try await finish(model)
        XCTAssertTrue(host.dispatched().isEmpty)
        XCTAssertTrue(model.chatNotice?.contains("Nothing sent") == true)
        XCTAssertEqual(model.chatDraft, draft)
        let reviewed = try XCTUnwrap(model.current)
        XCTAssertNotEqual(reviewed.revision, mission.revision)
        XCTAssertFalse(model.canAskFromPhone(mission))
        model.askFromPhone(reviewed) { $0 == "studio" }
        model.askFromPhone(reviewed) { _ in true }
        try await finish(model)
        XCTAssertEqual(host.dispatched().count, 1)
        let request = try XCTUnwrap(host.dispatched().first)
        XCTAssertEqual(request.hostId, "studio")
        XCTAssertEqual(request.project, "app")
        XCTAssertEqual(request.cwd, "/work/app")
        XCTAssertTrue(request.prompt.contains("Do not start work"))
        XCTAssertTrue(request.prompt.contains("welcome"))
        XCTAssertTrue(request.prompt.hasSuffix(draft))
        XCTAssertFalse(request.prompt.contains("Check the welcome screen."))
        XCTAssertTrue(host.evidence().0.isEmpty)
        XCTAssertEqual(model.chatSession?.id, "talk")
        XCTAssertTrue(model.chatDraft.isEmpty)
        XCTAssertFalse(model.chatUnconfirmed)
        // The last conversation remains reachable while the next question
        // still addresses the selected Mission and rechecks its revision.
        model.chatDraft = "Could we move the review to Tuesday?"
        XCTAssertTrue(model.canAskFromPhone(reviewed))
        XCTAssertTrue(model.canReviewPhoneChat(reviewed))
        XCTAssertFalse(model.canReviewPhoneChat(mission))
        XCTAssertFalse(model.canAskFromPhone(mission))
        model.askFromPhone(reviewed) { _ in false }
        XCTAssertEqual(host.dispatched().count, 1)
        XCTAssertEqual(model.chatSession?.id, "talk")
        model.askFromPhone(reviewed) { $0 == "studio" }
        try await finish(model)
        XCTAssertEqual(host.dispatched().count, 2)
        XCTAssertTrue(host.dispatched().last?.prompt.hasSuffix("Could we move the review to Tuesday?") == true)
        XCTAssertEqual(model.chatSession?.id, "talk-2")
        XCTAssertTrue(model.chatDraft.isEmpty)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    // spec[verify mission.reader.composer] spec[verify mission.reader.target]
    func testPhoneMissionNewChatRejectsThePreviousTaskOrWrapper() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.openFromGrid("welcome")
        let mission = try XCTUnwrap(model.current)
        host.reportNextChat(task: "first", session: "wrapper")
        model.chatDraft = "When is the next review?"
        model.askFromPhone(mission) { $0 == "studio" }
        try await finish(model)
        let previous = try XCTUnwrap(model.chatSession)
        let draft = "How much fuel remains?"
        model.chatDraft = draft
        for (task, wrapper) in [("first", "other"), ("second", "wrapper")] {
            host.reportNextChat(task: task, session: wrapper)
            model.askFromPhone(mission) { $0 == "studio" }
            try await finish(model)
            XCTAssertTrue(model.chatUnconfirmed)
            XCTAssertEqual(model.chatDraft, draft)
            XCTAssertEqual(model.chatSession, previous)
            XCTAssertTrue(model.canReviewPhoneChat(mission))
            XCTAssertFalse(model.canAskFromPhone(mission))
            model.askFromPhone(mission) { _ in true }
            XCTAssertFalse(model.busy)
            model.chatUnconfirmed = false
        }
        XCTAssertEqual(host.dispatched().count, 3)
        model.askFromPhone(mission) { $0 == "studio" }
        try await finish(model)
        XCTAssertEqual(model.chatSession?.id, "talk-4")
        XCTAssertTrue(model.chatDraft.isEmpty)
        XCTAssertFalse(model.chatUnconfirmed)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testPhoneMissionChatPreservesDraftAcrossLostOrMismatchedReceipts() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.openFromGrid("welcome")
        let mission = try XCTUnwrap(model.current)
        model.chatDraft = "What is due?"
        host.failReads(503)
        model.askFromPhone(mission) { _ in true }
        try await finish(model)
        XCTAssertTrue(host.dispatched().isEmpty)
        XCTAssertFalse(model.chatUnconfirmed)
        host.failReads(nil)
        host.report(host: "other")
        model.askFromPhone(mission) { _ in true }
        try await finish(model)
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertEqual(model.chatDraft, "What is due?")
        XCTAssertNil(model.chatSession)
        XCTAssertNotNil(model.requestDeparture(.list))
        model.askFromPhone(mission) { _ in true }
        XCTAssertEqual(host.dispatched().count, 1)
        XCTAssertFalse(model.busy)
        model.chatUnconfirmed = false
        host.report(host: "studio")
        var checks = 0
        model.askFromPhone(mission) { _ in checks += 1; return checks < 4 }
        try await finish(model)
        XCTAssertEqual(host.dispatched().count, 2)
        XCTAssertNil(model.chatSession)
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertEqual(model.chatDraft, "What is due?")
    }

    // spec[verify mission.reader.composer] spec[verify mission.reader.target]
    func testPhoneChecksTheExactLostChatWithoutRepeatingTheDispatch() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        try await model.openFromGrid("welcome")
        let mission = try XCTUnwrap(model.current)
        let draft = "When is the next review?"
        model.chatDraft = draft
        model.askFromPhone(mission) { $0 == "studio" }
        try await finish(model)
        let previous = try XCTUnwrap(model.chatSession)
        model.chatDraft = draft
        host.loseNextChatReceipt()
        model.askFromPhone(mission) { $0 == "studio" }
        try await finish(model)
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertEqual(host.dispatched().count, 2)
        let actual = try XCTUnwrap(host.listedChats().last)
        XCTAssertNotEqual(previous.prompt, actual.prompt)
        XCTAssertTrue(actual.prompt.hasSuffix(draft))
        func check() async throws {
            model.checkPhoneChat(mission) { $0 == "studio" }
            model.askFromPhone(mission) { _ in true }
            try await finish(model)
            XCTAssertEqual(host.dispatched().count, 2)
            XCTAssertTrue(host.evidence().0.isEmpty)
        }
        model.checkPhoneChat(mission) { _ in false }
        XCTAssertFalse(model.busy)
        host.failReads(503)
        try await check()
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertFalse(model.chatCheckedWithoutMatch)
        host.failReads(nil)
        host.listChats([previous])
        try await check()
        XCTAssertTrue(model.chatCheckedWithoutMatch)
        XCTAssertEqual(model.chatSession, previous)
        host.listChats([actual, actual])
        try await check()
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertFalse(model.chatCheckedWithoutMatch)
        XCTAssertEqual(model.chatDraft, draft)
        host.listChats([previous, actual])
        var calls = 0
        model.checkPhoneChat(mission) { _ in calls += 1; return calls < 3 }
        try await finish(model)
        XCTAssertTrue(model.chatUnconfirmed)
        XCTAssertEqual(model.chatSession, previous)
        model.chatDraft = "Could the schedule move to Tuesday?"
        try await check()
        XCTAssertEqual(model.chatSession, actual)
        XCTAssertEqual(model.chatDraft, "Could the schedule move to Tuesday?")
        XCTAssertFalse(model.chatUnconfirmed)
        XCTAssertNil(model.chatAttempt)
        XCTAssertTrue(model.canAskFromPhone(mission))
    }

    // spec[verify mission.reader.composer] spec[verify mission.reader.target]
    func testPhoneRecoversChatEvidenceOnlyWithinTheSameVisit() async throws {
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func page() -> MissionWorkspaceModel {
            let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://relay.example/api/relay")!,
                                                        token: "preview"), session: session)
            return MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))
        }
        let hold = MissionWorkspaceModel.Interruption()
        let original = page()
        XCTAssertFalse(hold.attach(original))
        try await original.open("welcome")
        let mission = try XCTUnwrap(original.current)
        original.chatDraft = "What is due?"
        host.loseNextChatReceipt()
        original.askFromPhone(mission) { $0 == "studio" }
        try await finish(original)
        XCTAssertTrue(original.chatUnconfirmed)
        hold.detach(original)
        let resumed = page()
        XCTAssertTrue(hold.attach(resumed))
        await hold.recover(resumed)
        XCTAssertEqual(resumed.chatDraft, "What is due?")
        XCTAssertTrue(resumed.chatUnconfirmed)
        let current = try XCTUnwrap(resumed.current)
        resumed.checkPhoneChat(current) { $0 == "studio" }
        try await finish(resumed)
        XCTAssertEqual(resumed.chatSession?.id, "talk")
        XCTAssertFalse(resumed.chatUnconfirmed)
        XCTAssertTrue(resumed.chatDraft.isEmpty)
        XCTAssertFalse(resumed.hasUnsentInput)
        XCTAssertEqual(host.dispatched().count, 1)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testMissionChatChecksItsExactRevisionAndNeverWakesAPass() async throws {
        MissionTestProtocol.host.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.openFromGrid("welcome")
        let mission = try XCTUnwrap(model.current)
        model.chatDraft = "Move the start to Tuesday."
        XCTAssertTrue(model.hasUnsentInput)
        XCTAssertNotNil(model.requestDeparture(.list))
        XCTAssertFalse(MissionConversation.valid("  "))
        XCTAssertFalse(MissionConversation.valid(String(repeating: "é", count: 2049)))
        XCTAssertFalse(MissionConversation.valid("bad\u{0000}input"))
        let conversation = MissionConversation(host: "studio") { args, payload in
            if args.last == "--capabilities" {
                return Data(#"{"feature":"mission-chat-v1","max_prompt_bytes":4096}"#.utf8)
            }
            XCTAssertEqual(args, ["mission", "chat", "--json-stdin"])
            var response = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            XCTAssertEqual(response.removeValue(forKey: "prompt") as? String, model.chatDraft)
            XCTAssertEqual(response["revision"] as? UInt64, mission.revision)
            XCTAssertEqual(response["id"] as? String, mission.id)
            response["task_id"] = "chat"
            return try JSONSerialization.data(withJSONObject: response)
        } open: { _ in XCTFail("Opening requires a user action"); return false }
        let supported = await conversation.supported()
        XCTAssertTrue(supported)
        let receipt = try await conversation.start(mission, prompt: model.chatDraft)
        XCTAssertEqual(receipt.task_id, "chat")
        XCTAssertTrue(MissionTestProtocol.host.evidence().0.isEmpty)
        let stale = MissionConversation(host: "studio") { _, _ in
            Data(#"{"id":"welcome","host":"studio","revision":900,"task_id":"wrong"}"#.utf8)
        } open: { _ in false }
        do {
            _ = try await stale.start(mission, prompt: model.chatDraft)
            XCTFail("Accepted an unrelated revision")
        } catch {}
    }

    func testOpeningAGridMissionReadsTheNamedRecordAndKeepsTheHostsPendingCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        MissionTestProtocol.host.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let journal = MissionCommandJournal(root: root)
        let pending = MissionCommand(missionId: "other", host: "studio", expectedRevision: 1, action: .init(.pause))
        try await journal.reserve(pending, mode: client.mode)
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        try await model.openFromGrid("welcome")
        XCTAssertEqual(model.current?.host, "studio")
        XCTAssertEqual(model.current?.id, "welcome")
        XCTAssertEqual(model.pending, pending)
        XCTAssertTrue(model.rows.isEmpty)
        model.retry()
        XCTAssertFalse(model.busy, "A different Mission must never resend this command")
        let saved = try await journal.pending(client.mode, host: "studio")
        XCTAssertEqual(saved, pending)
    }
    func testLostAcknowledgementReopensAndRetriesOriginalGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        MissionTestProtocol.host.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let journal = MissionCommandJournal(root: root)
        let first = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        let concurrent = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        try await first.open("welcome")
        try await concurrent.open("welcome")
        first.issue(.init(.grant, microfuel: 10))
        try await finish(first)
        XCTAssertNotNil(first.pending)
        XCTAssertNotNil(first.alert)
        concurrent.issue(.init(.pause))
        try await finish(concurrent)
        XCTAssertEqual(concurrent.pending, first.pending)
        XCTAssertEqual(MissionTestProtocol.host.evidence().0.count, 1)
        let second = MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))
        try await second.list()
        XCTAssertEqual(second.pending, first.pending)
        second.retry()
        try await finish(second)
        let (writes, grants) = MissionTestProtocol.host.evidence()
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes.first, writes.last)
        XCTAssertEqual(grants, 1)
        XCTAssertNil(second.pending)
        XCTAssertNil(second.alert)
        XCTAssertEqual(second.current?.revision, 3)
        XCTAssertEqual(second.current?.balanceMicrofuel, 110)
        let stale = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        stale.pending = .init(missionId: "welcome", host: "studio", expectedRevision: 2, action: .init(.grant, microfuel: 10))
        stale.retry()
        try await finish(stale)
        XCTAssertNil(stale.pending)
        XCTAssertEqual(stale.alert, "Mission revision changed. Reload the Mission before making another change.")
        XCTAssertEqual(MissionTestProtocol.host.evidence().1, 1)
    }

    #if DEBUG
    // spec[verify ui.surfaces.shared]
    func testBackRevealsTheOpenedMissionOnPageThreeEvenWhenTheHostCannotRead() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let first = (1...8).map { "a\($0)" }
        let second = (1...8).map { "b\($0)" }
        let third = ["welcome"] + (1...8).map { "x\($0)" }
        server.list([first, second, third, ["z"]])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session),
                                          host: "studio", journal: MissionCommandJournal(root: root))
        try await model.list()
        for _ in 0..<2 { try await model.moreMissions(after: XCTUnwrap(model.nextList)) }
        let frame = NSRect(x: 0, y: 0, width: 400, height: 340)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MissionPageView(journey: model).environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        window.contentView = host
        host.frame = frame
        defer { window.contentView = nil }
        _ = try SnapshotRenderer.element(in: host, id: "mission.row.a1", inScroll: true)
        try await model.open("welcome")
        let back = try SnapshotRenderer.element(in: host, text: "All Missions", enabled: true)
        server.failReads(503)
        XCTAssertEqual(back.accessibilityPerformPress?(), true)
        try await finish(model)
        XCTAssertEqual(model.screen, .list)
        XCTAssertNil(model.current)
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.rows.map(\.id), first + second + third)
        XCTAssertEqual(model.nextList, third.last)
        // A local Back finishes before SwiftUI measures the replacement document.
        let deadline = ContinuousClock.now + .seconds(3)
        while model.returningMissionID != nil, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(model.returningMissionID)
        XCTAssertNoThrow(try SnapshotRenderer.element(in: host, id: "mission.row.welcome", inScroll: true))

        server.failReads(nil)
        try await model.moreMissions(after: XCTUnwrap(model.nextList))
        XCTAssertEqual(model.rows.last?.id, "z")
        XCTAssertEqual(server.seenCursors(), [nil, "a8", "b8", "x8"])
        try await model.list()
        XCTAssertEqual(model.rows.map(\.id), first)
        XCTAssertEqual(model.nextList, "a8")
        XCTAssertNoThrow(try SnapshotRenderer.element(in: host, id: "mission.row.a1", inScroll: true))
        model.host = "another"
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.nextList)
        XCTAssertFalse(model.loaded)
    }
    #endif

    // spec[verify ui.surfaces.shared]
    func testMissionAndPassContinuationPreserveOnlyRetryableReads() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session),
                                          host: "studio", journal: MissionCommandJournal(root: root))
        server.paging(maximum: 5, explicit: true)
        try await model.list()
        let cursor = try XCTUnwrap(model.nextList)
        for status in [503, 403] {
            server.failReads(status)
            do {
                try await model.moreMissions(after: cursor)
                XCTFail("The failed read must reach the reader")
            } catch {
                XCTAssertEqual(VaporClientError.canRetryRead(error), status == 503)
            }
            XCTAssertEqual(model.rows.map(\.id), status == 503 ? ["m1"] : [])
            XCTAssertEqual(model.nextList, status == 503 ? cursor : nil)
            XCTAssertEqual(model.loaded, status == 503)
        }
        server.reset()
        try await model.list()
        XCTAssertFalse(model.rows.isEmpty)
        server.failReads(401)
        do {
            try await model.open("welcome")
            XCTFail("Access was withdrawn while opening a Mission")
        } catch {
            XCTAssertFalse(VaporClientError.canRetryRead(error))
        }
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertFalse(model.loaded)

        server.reset()
        try await model.list()
        try await model.open("welcome")
        server.paging(maximum: 5, explicit: true)
        try await model.history(after: nil)
        let pass = try XCTUnwrap(model.nextPass)
        model.answer = "Keep this unsent reply"
        for status in [503, 403] {
            server.failReads(status)
            do {
                try await model.history(after: pass)
                XCTFail("The failed read must reach the reader")
            } catch {
                XCTAssertEqual(VaporClientError.canRetryRead(error), status == 503)
            }
            XCTAssertEqual(model.passes.map(\.id), status == 503 ? ["m1"] : [])
            XCTAssertEqual(model.nextPass, status == 503 ? pass : nil)
            XCTAssertEqual(model.answer, "Keep this unsent reply")
        }
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertTrue(server.evidence().0.isEmpty)
    }

    // spec[verify ui.surfaces.shared]
    func testMoreMissionsAndPassesAppendWithoutNavigatingOrEditingAnAnswer() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))

        server.paging(maximum: 5, explicit: true)
        try await model.list()
        let listPosition = model.navigationRevision
        let next = try XCTUnwrap(model.nextList)
        try await model.moreMissions(after: next)
        try await model.moreMissions(after: next)
        XCTAssertEqual(model.rows.map(\.id), ["m1", "m2"])
        XCTAssertEqual(model.navigationRevision, listPosition)
        XCTAssertNil(model.nextList)

        server.reset()
        try await model.open("welcome")
        server.paging(maximum: 1, explicit: false)
        try await model.history(after: nil)
        let reading = model.navigationRevision
        model.answer = "An unanswered draft"
        try await model.history(after: XCTUnwrap(model.nextPass))
        try await model.history(after: XCTUnwrap(model.nextPass))
        XCTAssertEqual(model.passes.map(\.id), ["m1", "m2"])
        XCTAssertNil(model.nextPass)
        XCTAssertEqual(model.navigationRevision, reading)
        XCTAssertEqual(model.answer, "An unanswered draft")
        XCTAssertFalse(model.busy)
    }

    func testShortModernAndLegacyPagesRetryAtTheSameCursor() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let server = MissionTestProtocol.host
        defer { server.reset() }
        server.paging(maximum: 5, explicit: true)
        let first = try await client.missions(host: "studio")
        XCTAssertEqual(first.missions.map(\.id), ["m1"])
        XCTAssertEqual(first.nextCursor, "m1")
        XCTAssertEqual(server.seenLimits(), [20, 10, 5])
        XCTAssertEqual(server.seenCursors(), [nil, nil, nil])
        let last = try await client.missions(host: "studio", after: first.nextCursor)
        XCTAssertEqual(last.missions.map(\.id), ["m2"])
        XCTAssertNil(last.nextCursor)
        XCTAssertEqual(Array(server.seenCursors().suffix(3)), ["m1", "m1", "m1"])

        server.paging(maximum: 1, explicit: false)
        let older = try await client.missionPasses(host: "studio", mission: "welcome")
        XCTAssertEqual(older.passes.map(\.id), ["m1"])
        XCTAssertEqual(older.nextCursor, "m1")
        XCTAssertEqual(server.seenLimits(), [20, 10, 5, 2, 1])
        let second = try await client.missionPasses(host: "studio", mission: "welcome", after: older.nextCursor)
        XCTAssertEqual(second.nextCursor, "m2")
        let end = try await client.missionPasses(host: "studio", mission: "welcome", after: second.nextCursor)
        XCTAssertNil(end.nextCursor)
        XCTAssertTrue(end.passes.isEmpty)

        server.paging(maximum: 0, explicit: true)
        do {
            _ = try await client.missions(host: "studio", after: "m1")
            XCTFail("Should report an oversized individual record")
        } catch VaporClientError.httpError(let status, let message) {
            XCTAssertEqual(status, 413)
            XCTAssertTrue(message.contains("owning host"))
        }
        XCTAssertEqual(server.seenCursors(), Array(repeating: "m1", count: 5))
    }

    func testRefreshingTheBriefBindsEventDraftsToTheKeyAndEndToOneRevision() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        host.event("guides.ready", revision: 4)
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.open("welcome")
        let position = model.navigationRevision
        model.eventId = "guide-draft"
        model.showingSignal = true
        model.confirmingEnd = true
        try await model.open("welcome")
        XCTAssertEqual(model.eventId, "guide-draft")
        XCTAssertTrue(model.confirmingEnd)
        host.event("guides.ready", revision: 5)
        try await model.open("welcome")
        XCTAssertEqual(model.eventId, "guide-draft")
        XCTAssertFalse(model.confirmingEnd)
        host.event("build.ready", revision: 6)
        try await model.open("welcome")
        XCTAssertEqual(model.eventId, "")
        XCTAssertFalse(model.showingSignal)
        model.issue(.init(.signal, key: "guides.ready", eventId: "guide-draft"))
        XCTAssertNil(model.pending)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(position, model.navigationRevision)
        model.eventId = "build-1"
        host.event(nil, revision: 7)
        try await model.refreshLive("welcome")
        XCTAssertEqual(model.eventId, "")
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    private func scheduled(_ wake: MissionWake, status: MissionStatus = .active, pending: Bool = false,
                           running: Bool = false, balance: Int64 = 30_000_000, capacity: Int64 = 80_000_000,
                           localSummaries: Bool = true) throws -> VaporMission {
        let brief = MissionBrief(title: "Builds", project: "release", cwd: "/work", instructions: "Report changes.",
                                 workClass: .taste, dailyMicrofuel: 40_000_000, capacityMicrofuel: capacity,
                                 estimateMicrofuel: 10_000_000, wake: wake)
        var record: [String: Any] = [
            "id": "build", "host": "studio", "revision": 5, "pending_wake": pending,
            "status": status.rawValue, "balance_microfuel": balance, "goals": [],
            "brief": try JSONSerialization.jsonObject(with: MissionWire.encode(brief)),
            "last_result": "Both Mac builds passed. The iPhone build is still running.\n\n## Checks\n\nWait for iPhone.",
            "last_summary": "Both Macs passed. The iPhone build is still running.",
        ]
        if running { record["active_run_id"] = "pass" }
        return try MissionWire.decode(VaporMission.self, from: JSONSerialization.data(withJSONObject: record), localSummaries: localSummaries)
    }

    // spec[verify mission.reader.latest]
    func testOverviewShowsTheLastOutcomeAndOnlyAnActiveSchedulePromisesANextRun() throws {
        let wake = MissionWake(.interval, everySecs: 7200, nextAtSecs: 1_830_340_800)
        let active = try scheduled(wake)
        XCTAssertTrue(MissionOverview(active).state.hasPrefix("Every 2 hours · next "))
        XCTAssertNil(MissionOverview(active).schedule)
        XCTAssertEqual(active.lastSummary, "Both Macs passed. The iPhone build is still running.")
        XCTAssertTrue(MissionResult.folds(try XCTUnwrap(active.lastResult)))
        XCTAssertEqual(MissionFuelMeter.fraction(for: active), 0.375)
        let remote = try scheduled(wake, localSummaries: false)
        XCTAssertNil(remote.lastSummary)
        XCTAssertEqual(remote.lastResult, active.lastResult)
        XCTAssertTrue(MissionResult.folds(try XCTUnwrap(remote.lastResult)))
        let paused = MissionOverview(try scheduled(wake, status: .paused))
        XCTAssertEqual(paused.state, "Paused")
        XCTAssertEqual(paused.schedule, "Every 2 hours")
        let busy = MissionOverview(try scheduled(wake, running: true))
        XCTAssertEqual(busy.state, "Pass admitted")
        XCTAssertEqual(busy.schedule, "Every 2 hours")
        let pending = MissionOverview(try scheduled(wake, pending: true, balance: 0))
        XCTAssertEqual(pending.state, "Waiting for fuel")
        XCTAssertEqual(pending.schedule, "Every 2 hours")
        let ended = MissionOverview(try scheduled(wake, status: .ended))
        XCTAssertEqual(ended.state, "Ended")
        XCTAssertNil(ended.schedule)
    }

    // spec[verify mission.reader.latest]
    func testOverviewSeparatesRealEventsFromPrivateRepliesAndBoundsTheGauge() throws {
        let event = MissionOverview(try scheduled(.init(.event, key: "release.ready")))
        XCTAssertEqual(event.state, "Waiting for event release.ready")
        XCTAssertNil(event.schedule)
        let reply = MissionWake(.event, key: "vapor.request.v1/secret")
        XCTAssertEqual(MissionOverview(try scheduled(reply)).state, "Waiting for a reply")
        XCTAssertEqual(MissionOverview(try scheduled(reply, status: .paused)).schedule, "Reply to a request")
        XCTAssertEqual(MissionOverview(try scheduled(.init(.manual))).state, "Waiting for you")
        XCTAssertEqual(MissionOverview(try scheduled(.init(.interval, everySecs: 0))).state, "Interval unavailable")
        XCTAssertTrue(MissionOverview(try scheduled(.init(.at, atSecs: 1_830_340_800))).state.hasPrefix("Scheduled for "))
        XCTAssertEqual(MissionFuelMeter.fraction(for: try scheduled(reply, balance: -1)), 0)
        XCTAssertEqual(MissionFuelMeter.fraction(for: try scheduled(reply, balance: 0)), 0)
        XCTAssertEqual(MissionFuelMeter.fraction(for: try scheduled(reply, balance: .max)), 1)
        XCTAssertNil(MissionFuelMeter.fraction(for: try scheduled(reply, capacity: 0)))
    }

    func testFuelBalancesDistinguishAnOverrunFromAnAvailableAmount() {
        XCTAssertEqual(MissionWorkspaceModel.fuelBalance(240_000_000), "240 fuel available")
        XCTAssertEqual(MissionWorkspaceModel.fuelBalance(0), "0 fuel available")
        XCTAssertEqual(MissionWorkspaceModel.fuelBalance(-99_965_278), "99.965278 fuel over budget")
        XCTAssertEqual(MissionWorkspaceModel.fuelBalance(.min), "9223372036854.775808 fuel over budget")
    }

    func testRefreshLeavesAnOpenControlOrActiveCommandAlone() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        host.event("weekly", revision: 4)
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.open("welcome")
        let position = model.navigationRevision
        host.event("monthly", revision: 5)
        model.showingSignal = true
        await model.refreshWhileReading()
        XCTAssertEqual(model.current?.revision, 4)
        XCTAssertTrue(model.showingSignal)
        model.showingSignal = false
        model.confirmingEnd = true
        await model.refreshWhileReading()
        XCTAssertEqual(model.current?.revision, 4)
        model.confirmingEnd = false
        model.pending = .init(missionId: "welcome", host: "studio", expectedRevision: 4, action: .init(.pause))
        await model.refreshWhileReading()
        XCTAssertEqual(model.current?.revision, 4)
        model.pending = nil
        await model.refreshWhileReading()
        XCTAssertEqual(model.current?.revision, 5)
        XCTAssertEqual(model.navigationRevision, position)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testMailboxWaitsAndInvalidEventNamesCannotBeReissuedAsOrdinaryEvents() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let host = MissionTestProtocol.host
        host.reset()
        defer { host.reset() }
        host.event("vapor.request.v1/inbox/4", revision: 8)
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.open("welcome")
        let record = try XCTUnwrap(model.current)
        XCTAssertEqual(MissionWorkspaceModel.state(record), "Waiting for a reply")
        model.issue(.init(.wake))
        XCTAssertNil(model.pending)
        XCTAssertFalse(model.busy)
        XCTAssertNil(record.brief.wake.signalKey)
        model.edit(record, seed: nil, project: nil)
        for key in ["a/b", " space", "local id", "vapor.request.v1/private", "é", String(repeating: "a", count: 129)] {
            model.draft.event = key
            XCTAssertThrowsError(try model.draft.brief(), key)
        }
        for key in ["release.queued", "docs:preview-12_ok", String(repeating: "x", count: 128)] {
            model.draft.event = key
            XCTAssertEqual(try model.draft.brief().wake.key, key)
        }
        XCTAssertTrue(host.evidence().0.isEmpty)
    }

    func testProjectAndMissionSwitchDiscardPrivateInputsWhileRefreshKeepsThem() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        MissionTestProtocol.host.reset()
        let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session), host: "studio")
        try await model.open("welcome")
        let task = TaskRecord(id: "t", prompt: "Discuss app", title: "Interview", provider: .codex, cwd: "/work/app",
                              project: "app", rexSession: "app", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        model.notes = "App interview notes"
        model.interview = task
        model.grant = "40"
        model.eventId = "app-review"
        model.showingGrant = true
        try await model.open("welcome")
        XCTAssertEqual(model.notes, "App interview notes")
        XCTAssertEqual(model.interview, task)
        try await model.open("docs")
        XCTAssertEqual(model.notes, "")
        XCTAssertNil(model.interview)
        XCTAssertEqual(model.grant, "")
        XCTAssertEqual(model.eventId, "")
        XCTAssertFalse(model.showingGrant)
        model.edit(nil, seed: nil, project: nil)
        model.draft.project = "app"
        model.interview = task
        model.notes = "App workspace"
        model.draft.cwd = "/work/other"
        XCTAssertNil(model.interview)
        XCTAssertEqual(model.notes, "")
    }

    func testChangingHostCannotApplyAnActionToThePreviousMission() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))
        try await model.open("welcome")
        model.host = "laptop"
        model.issue(.init(.pause))
        XCTAssertNil(model.pending)
        XCTAssertFalse(model.busy)
        model.stop()
        model.pending = MissionCommand(missionId: "welcome", host: "laptop", expectedRevision: 2, action: .init(.pause))
        model.retry()
        XCTAssertFalse(model.busy)
        model.stop()
        XCTAssertTrue(server.evidence().0.isEmpty)
    }

    func testBackgroundReadClearsOnlyItsOwnWarningAfterRecovery() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        server.question(.unanswered)
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        try await model.open("welcome")
        server.question(.expired)
        await model.refreshWhileReading()
        XCTAssertNotNil(model.alert)
        XCTAssertNil(model.linkedQuestion)
        server.question(.unanswered)
        await model.refreshWhileReading()
        XCTAssertNil(model.alert)
        XCTAssertNotNil(model.linkedQuestion)
        model.alert = "Check the pending request."
        server.question(.otherHost)
        await model.refreshWhileReading()
        XCTAssertEqual(model.alert, "Check the pending request.")
        server.question(.answered)
        await model.refreshWhileReading()
        XCTAssertEqual(model.alert, "Check the pending request.")
        XCTAssertEqual(model.linkedQuestion?.answer, "Lantern")
        XCTAssertTrue(server.evidence().0.isEmpty)
    }

    private func answerReview(_ client: VaporClient) async throws -> (ForumQuestion, MissionAnswerReview) {
        let row = TaskRecord(id: "run", prompt: "", title: "", provider: .codex, cwd: "/work/app", project: "app",
                             rexSession: "", state: .exited, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: "studio",
                             facets: ["vapor.mission": ["mission_id": "welcome", "run_id": "run"]])
        let pass = try XCTUnwrap(SessionQuestionPass(row, mode: client.mode))
        let question = try await client.missionQuestion(host: "studio", project: "app", id: "q-preset")
        let review = try XCTUnwrap(MissionAnswerReview(pass, question: question))
        return (question, review)
    }

    // spec[verify field.forum.discussions]
    func testLostAnswerReceiptRequiresAReadBeforeRetry() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        defer { server.reset() }
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        for outcome in [MissionTestProtocol.Host.QuestionRead.lostReceipt, .conflict, .unanswered] {
            server.reset()
            server.question(.unanswered)
            let (_, review) = try await answerReview(client)
            var model = MissionWorkspaceModel(client: client, host: "studio", answerReview: outcome == .conflict ? nil : review)
            try await model.open("welcome")
            model.answer = outcome == .conflict ? "Daylight" : "Lantern"
            model.keep = true
            server.question(outcome == .conflict ? .conflict : .lostReceipt)
            model.submitAnswer { true }
            try await finish(model)
            let warning = try XCTUnwrap(model.alert)
            XCTAssertFalse(warning.contains("NSURLErrorDomain") || warning.contains("HTTP 409"))
            XCTAssertTrue(model.needsAnswerCheck)
            XCTAssertEqual(server.answerCount(), 1)
            XCTAssertNil(model.linkedQuestion?.answer)
            if outcome == .conflict { model.answer += " (edited)" }
            let draft = model.answer
            let reads = server.questionReadCount()
            model.submitAnswer { true }
            if model.answerReview != nil { model.submitAnswer(checkOnly: true) { false } }
            XCTAssertFalse(model.busy)
            XCTAssertEqual(server.questionReadCount(), reads)
            if outcome == .unanswered {
                for failure in [MissionTestProtocol.Host.QuestionRead.expired, .otherHost, .changedBody, .changedWake] {
                    server.question(failure)
                    model.submitAnswer(checkOnly: true) { true }
                    try await finish(model)
                    XCTAssertNotNil(model.alert)
                    XCTAssertTrue(model.needsAnswerCheck)
                    XCTAssertNil(model.linkedQuestion?.answer)
                    XCTAssertEqual(model.answer, draft)
                }
                server.question(.unanswered)
            }
            let before = server.questionReadCount()
            model.submitAnswer(checkOnly: true) { true }
            try await finish(model)
            XCTAssertNil(model.alert)
            XCTAssertFalse(model.needsAnswerCheck)
            XCTAssertEqual(server.questionReadCount(), before + 1)
            XCTAssertEqual(server.answerCount(), 1)
            XCTAssertEqual(model.answer, draft)
            XCTAssertTrue(model.keep)
            if outcome == .unanswered {
                XCTAssertNil(model.linkedQuestion?.answer)
                model.submitAnswer { true }
                try await finish(model)
                XCTAssertEqual(server.answerCount(), 2)
                XCTAssertFalse(model.hasUnsentInput)
            }
            XCTAssertEqual(model.linkedQuestion?.answer, "Lantern")
            if outcome != .unanswered {
                XCTAssertFalse(model.canRefresh)
                try await model.refreshLive("welcome")
                XCTAssertEqual(model.answer, draft)
                XCTAssertTrue(model.keep)
                XCTAssertEqual(model.draftMatchesAnswer, outcome == .lostReceipt)
                model.answer = "Lantern "
                XCTAssertFalse(model.draftMatchesAnswer)
                model.answer = draft
                model.notes = "Other edits"
                if outcome == .conflict {
                    let hold = MissionWorkspaceModel.Interruption()
                    _ = hold.attach(model)
                    hold.detach(model)
                    model = MissionWorkspaceModel(client: client, host: "studio")
                    XCTAssertTrue(hold.attach(model))
                    await hold.recover(model)
                    XCTAssertEqual(model.answer, draft)
                    XCTAssertEqual(model.notes, "Other edits")
                    XCTAssertEqual(model.linkedQuestion?.answer, "Lantern")
                    model.submitAnswer()
                    XCTAssertFalse(model.busy)
                    XCTAssertEqual(server.answerCount(), 1)
                }
                let stale = try XCTUnwrap(model.requestDeparture(.discardAnswer))
                let discard = try XCTUnwrap(model.requestDeparture(.discardAnswer))
                model.discardAndLeave(stale)
                XCTAssertEqual(model.answer, draft)
                model.discardAndLeave(discard)
                XCTAssertTrue(model.answer.isEmpty)
                XCTAssertFalse(model.keep)
                XCTAssertEqual(model.notes, "Other edits")
                XCTAssertFalse(model.canRefresh)
                model.notes = ""
                XCTAssertTrue(model.canRefresh)
                XCTAssertEqual(model.linkedQuestion?.answer, "Lantern")
                XCTAssertEqual(server.answerCount(), 1)
            }
        }
    }

    // spec[verify field.forum.discussions]
    func testAnswerFromSessionRechecksQuestionAndAccessBeforeSending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        server.question(.unanswered)
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        let (question, review) = try await answerReview(client)
        let journal = MissionCommandJournal(root: root)
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: journal, answerReview: review)
        let other = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "other"), session: session)
        for (owner, host, id) in [(other, "studio", "welcome"), (client, "elsewhere", "welcome"), (client, "studio", "docs")] {
            let wrong = MissionWorkspaceModel(client: owner, host: host, journal: journal, answerReview: review)
            do {
                try await wrong.openFromGrid(id)
                XCTFail("A different account, host, or Mission opened the editor")
            } catch VaporClientError.invalidResponse {}
            XCTAssertNil(wrong.current)
        }
        for changed in [MissionTestProtocol.Host.QuestionRead.expired, .otherHost, .otherQuestion, .otherProject, .changedBody] {
            server.question(changed)
            try await model.openFromGrid("welcome")
            XCTAssertNil(model.linkedQuestion)
            model.answer = "Do not send"
            model.submitAnswer { true }
            XCTAssertFalse(model.busy)
            model.answer = ""
        }
        server.question(.unanswered)
        try await model.openFromGrid("welcome")
        XCTAssertEqual(model.linkedQuestion, question)
        server.reset() // The Mission switched to a manual wake while its detail was open.
        try await model.open("welcome")
        XCTAssertNil(model.linkedQuestion)
        server.question(.unanswered)
        try await model.open("welcome")
        XCTAssertEqual(model.linkedQuestion, question)
        server.failReads(403)
        await model.refreshWhileReading()
        XCTAssertNil(model.linkedQuestion)
        server.failReads(nil)
        try await model.open("welcome")
        XCTAssertEqual(model.linkedQuestion, question)
        XCTAssertEqual(server.answerCount(), 0)
        model.answer = "Lantern"
        @MainActor final class Access { var allowed = true }
        let access = Access()
        model.submitAnswer { access.allowed }
        access.allowed = false
        try await finish(model)
        XCTAssertEqual(server.answerCount(), 0)
        XCTAssertEqual(model.answer, "Lantern")
        server.question(.expired) // The answer succeeds, then the host stops responding.
        model.submitAnswer { true }
        try await finish(model)
        XCTAssertEqual(server.answerCount(), 1)
        XCTAssertTrue(model.answer.isEmpty)
        XCTAssertEqual(model.linkedQuestion?.answer, "Lantern")
        XCTAssertNil(model.alert)
        server.failReads(403)
        await model.refreshWhileReading()
        XCTAssertNil(model.linkedQuestion)
        XCTAssertEqual(server.answerCount(), 1)
        XCTAssertEqual(server.passReadCount(), 0)
        server.failReads(nil)
        server.question(.unanswered)
        let ordinary = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        try await ordinary.open("welcome")
        XCTAssertEqual(server.passReadCount(), 1)
    }

    func testAnsweredForumWakeOnOlderHostRecoversWithoutChangingTheMissionRevision() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let server = MissionTestProtocol.host
        server.reset()
        server.question(.unanswered)
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example/api/relay")!, token: "preview"), session: session)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        try await model.list()
        let row = try XCTUnwrap(model.rows.first)
        XCTAssertEqual(MissionWorkspaceModel.state(row), "Linked Forum question")
        XCTAssertEqual(server.questionReadCount(), 0)

        try await model.open("welcome")
        let mission = try XCTUnwrap(model.current)
        XCTAssertEqual(MissionWorkspaceModel.state(mission, question: model.linkedQuestion), "Waiting for a Forum answer")
        // The owner answers in Forum, without changing the 0.7.3 Mission revision.
        for invalid in [MissionTestProtocol.Host.QuestionRead.expired, .otherHost, .otherProject, .otherQuestion] {
            server.question(invalid)
            model.work { try await model.refreshLive("welcome") }
            try await finish(model)
            XCTAssertNotNil(model.alert)
            XCTAssertNil(model.linkedQuestion)
            XCTAssertEqual(model.current, mission)
            XCTAssertEqual(MissionWorkspaceModel.state(mission, question: model.linkedQuestion), "Linked Forum question")
        }
        server.question(.answered)
        model.work { try await model.refreshLive("welcome") }
        try await finish(model)
        XCTAssertNil(model.alert)
        let question = try XCTUnwrap(model.linkedQuestion)
        XCTAssertEqual(question.answer, "Lantern")
        XCTAssertEqual(question.keptDecisionId, "decision-1")
        XCTAssertEqual(MissionWorkspaceModel.state(mission, question: question), "Forum answer received")
        XCTAssertEqual(model.current?.revision, row.revision)
        let count = server.questionReadCount()
        try await model.refreshLive("welcome")
        XCTAssertEqual(server.questionReadCount(), count)

        func changed(_ values: [String: Any]) throws -> VaporMission {
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: MissionWire.encode(mission)) as? [String: Any])
            return try MissionWire.decode(VaporMission.self, from: JSONSerialization.data(withJSONObject: payload.merging(values) { _, new in new }))
        }
        for (fields, expected): ([String: Any], String) in [
            // A later checkpoint can name the same question after its answer already woke a pass.
            (["pending_wake":false, "balance_microfuel":199_840_000], "Forum answer received"),
            (["pending_wake":true], "Waiting for fuel"),
            (["pending_wake":true, "balance_microfuel":200_000_000], "Ready for a pass"),
            (["pending_wake":true, "active_run_id":"next"], "Pass admitted"),
            (["status":"paused", "pending_wake":true], "Paused"),
            (["status":"ended", "pending_wake":true], "Ended")
        ] {
            XCTAssertEqual(MissionWorkspaceModel.state(try changed(fields), question: question), expected)
        }
    }

    func testSavedOversizeRelayChangeCanBeReplacedWithoutAHostWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        MissionTestProtocol.host.reset()
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example")!, token: "preview"), session: session)
        let journal = MissionCommandJournal(root: root)
        let model = MissionWorkspaceModel(client: client, host: "studio", journal: journal)
        let original = try await client.mission(host: "studio", id: "welcome")
        var huge = original.brief
        huge.instructions = String(repeating: "\"", count: 33_000)
        let rejected = MissionCommand(missionId: original.id, host: "studio", expectedRevision: 2, action: .init(.edit, brief: huge))
        try await journal.reserve(rejected, mode: client.mode)
        try await model.list()
        XCTAssertEqual(model.pending, rejected)
        model.retry()
        try await finish(model)
        XCTAssertNil(model.pending)
        XCTAssertTrue(model.alert?.contains("64 KiB") == true)
        XCTAssertEqual(MissionTestProtocol.host.evidence().0.count, 0)
        let next = MissionCommand(missionId: original.id, host: "studio", expectedRevision: 2, action: .init(.grant, microfuel: 10))
        try await journal.reserve(next, mode: client.mode)
        let recovered = try await journal.pending(client.mode, host: "studio")
        XCTAssertEqual(recovered, next)
    }

    func testSharedFuelReadAndInterviewStayOnSelectedHost() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let fixture = MissionTestProtocol.host
        fixture.reset()
        let client = VaporClient(mode: .cloudRelay(baseURL: .init(string: "https://relay.example")!, token: "preview"), session: session)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        try await model.open("welcome")
        try await model.readFuelShares()
        XCTAssertEqual(model.fuelPool?.dailyMicrofuel, 90_000_000)
        XCTAssertEqual(model.fuelPool?.weights, ["welcome": 2, "config_dir": 1, "transcript_path": 3])
        fixture.requirePoolUpdate(true)
        await model.refreshWhileReading()
        XCTAssertNil(model.fuelPool)
        XCTAssertEqual(model.alert, MissionTestProtocol.Host.poolUpdateMessage)
        model.work { try await model.readFuelShares() }
        try await finish(model)
        XCTAssertEqual(model.alert, MissionTestProtocol.Host.poolUpdateMessage)
        XCTAssertNil(model.fuelPool)
        XCTAssertEqual(model.current?.id, "welcome")
        fixture.requirePoolUpdate(false)
        model.work { try await model.readFuelShares() }
        try await finish(model)
        XCTAssertNil(model.alert)
        XCTAssertEqual(model.fuelPool?.weights.count, 3)
        model.interview(.sharedFuel, notes: "Preserve the guides", project: "app", cwd: "/work/app")
        try await finish(model)
        XCTAssertEqual(model.interview?.hostId, "studio")
        XCTAssertTrue(model.interview?.prompt.contains("welcome") == true)
        XCTAssertTrue(model.interview?.prompt.contains("vapor mission share") == true)
        fixture.report(host: "other")
        do { try await model.readFuelShares(); XCTFail("Displayed another host’s pool") }
        catch VaporClientError.invalidResponse {}
        XCTAssertNil(model.fuelPool)
        model.interview(.sharedFuel, notes: "", project: "app", cwd: "/work/app")
        try await finish(model)
        XCTAssertNil(model.interview)
        XCTAssertNotNil(model.alert)
        fixture.report(host: "studio")
        try await model.readFuelShares()
        XCTAssertEqual(model.fuelPool?.revision, 3)
        XCTAssertTrue(fixture.evidence().0.isEmpty)
    }

    func testEditingPreservesSpareCapacityScopeAndSourceSession() throws {
        let json = #"""
        {"id":"welcome","host":"studio","revision":2,"status":"active","balance_microfuel":400,"goals":[],"pending_wake":false,
        "funding_pool":"design","brief":{"title":"Welcome","instructions":"Review the first session.","project":"app","cwd":"/work/app",
        "work_class":"taste","source_task_id":"task-14","daily_microfuel":40,"capacity_microfuel":80,"estimate_microfuel":15,
        "spare_capacity":{"interactive_reserve_microfuel":120,"within_secs":3600},"wake":{"kind":"event","key":"design-review"}}}
        """#
        let record = try MissionWire.decode(VaporMission.self, from: Data(json.utf8))
        var edit = MissionDraft(record: record)
        XCTAssertEqual(try edit.brief(), record.brief)
        edit.title = "Watch the first five minutes"
        let saved = try edit.brief()
        XCTAssertEqual(saved.sourceTaskId, "task-14")
        XCTAssertEqual(saved.spareCapacity, record.brief.spareCapacity)
        XCTAssertEqual(saved.wake.key, "design-review")
        XCTAssertEqual(saved.dailyMicrofuel, record.brief.dailyMicrofuel)
        let session = TaskRecord(id: "task-22", prompt: "Check the checkout.", title: "Check checkout", provider: .codex,
                                 cwd: "/work/shop", project: "shop", rexSession: "shop", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        let derived = MissionDraft(seed: session)
        XCTAssertEqual(derived.sourceTaskId, session.id)
        XCTAssertEqual(derived.cwd, session.cwd)
        XCTAssertEqual(derived.instructions, session.prompt)
    }

    private func finish(_ model: MissionWorkspaceModel) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.busy)
    }
}
