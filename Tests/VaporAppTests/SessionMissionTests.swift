// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionMissionFixture {
    let actor = "m_" + String(repeating: "v", count: 26)
    var host = "studio"
    var project = "sample-K"
    var wrapper: String? = "wrapper"
    var ready = true
    var revision = 2
    var kept = false
    var keepIDs = [String]()
    var sends = [Data]()
    var commands = [[String]]()
    var failKeep = false
    var failSend = false
    var malformedReply = false
    var result: String?
    var interrupt: ((String) -> Void)?

    func session(project: String = "sample-K", wrapper: String = "wrapper", pid: UInt32 = 51,
                 account: String = "account", state: TaskState = .working) -> TaskRecord {
        TaskRecord(id: "task", prompt: "Original prompt", title: "Writer", provider: .codex, cwd: "/fixture",
                   project: project, rexSession: "", accountId: account, sessionId: wrapper, pid: pid, state: state,
                   headline: "", createdAtSecs: 42, updatedAtSecs: 49, hostId: "studio")
    }

    func target() throws -> SessionMissionTarget {
        try XCTUnwrap(SessionMissionTarget.selected(session(), host: "studio", current: [session()]))
    }

    func make() throws -> SessionMissionModel {
        SessionMissionModel(target: try target(), run: run)
    }

    func row() -> [String: Any] {
        let subject: [String: Any]? = wrapper.map {
            ["host_id": host, "task_id": "task", "created_at_secs": 42, "session_id": $0]
        }
        return ["id": actor, "title": "Release checklist", "project": project, "revision": revision,
                "can_prompt": ready, "status": ready ? "active" : "paused", "subject": subject as Any]
    }

    func run(_ selected: String, _ args: [String], _ data: Data) async throws -> Data {
        XCTAssertEqual(selected, "studio")
        XCTAssertEqual(args.first, "mission")
        commands.append(args)
        let operation = args[1]
        interrupt?(operation)
        func json(_ value: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
        switch operation {
        case "kept":
            XCTAssertEqual(args, ["mission", "kept"])
            XCTAssertTrue(data.isEmpty)
            return try json(["host_id": host, "missions": kept ? [row()] : [], "next": NSNull()])
        case "keep":
            XCTAssertEqual(args, ["mission", "keep", "--json-stdin"])
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["request_id", "subject"])
            let id = try XCTUnwrap(object["request_id"] as? String)
            keepIDs.append(id)
            XCTAssertEqual(try JSONDecoder().decode(SessionApprovalSubject.self, from: json(
                XCTUnwrap(object["subject"] as? [String: Any]))), try target().subject)
            if failKeep { throw URLError(.networkConnectionLost) }
            kept = true
            return try json(["mission": actor, "request_id": id, "subject": object["subject"] as Any, "kept": true])
        case "prompt":
            XCTAssertEqual(args, ["mission", "prompt", actor, "--json-stdin"])
            sends.append(data)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["request_id", "host_id", "expected_revision", "prompt"])
            XCTAssertEqual(object["host_id"] as? String, selected)
            XCTAssertEqual(object["expected_revision"] as? Int, revision)
            let id = try XCTUnwrap(object["request_id"] as? String)
            if failSend { throw URLError(.networkConnectionLost) }
            return try json(["mission": actor, "request_id": id, "entry": malformedReply ? "req/other" : "req/" + id,
                             "state": "queued"])
        case "request":
            XCTAssertEqual(args, ["mission", "request", actor, try submittedID()])
            XCTAssertTrue(data.isEmpty)
            guard let result else { throw URLError(.cannotConnectToHost) }
            let effect = ["key": "fx=1:3.0", "state": result, "reason": result == "planned" ? "waiting_slot" : ""]
            return try json(["entry": "done", "step": 3, "effect": effect])
        default:
            XCTFail("Unexpected Mission operation")
            throw URLError(.unsupportedURL)
        }
    }

    func submittedID() throws -> String {
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(sends.last)) as? [String: Any]
        return try XCTUnwrap(body?["request_id"] as? String)
    }
}

@MainActor
final class SessionMissionTests: XCTestCase {
    // spec[verify mission.keep.no-copy]
    func testExactLiveWrapperProjectAndAccountOnly() throws {
        let host = SessionMissionFixture()
        let task = host.session()
        let target = try host.target()
        let idle = host.session(state: .idle)
        XCTAssertEqual(SessionMissionTarget.selected(task, host: "studio", current: [idle]), target)
        XCTAssertNil(SessionMissionTarget.selected(task, host: nil, current: [task]))
        XCTAssertNil(SessionMissionTarget.selected(task, host: "other", current: [task]))
        var linked = task
        linked.facets["vapor.mission"] = .string("ordinary-brief")
        for rows in [[], [task, task], [linked], [host.session(project: "sample-\u{212A}")],
                     [host.session(account: "other")], [host.session(wrapper: "new")],
                     [host.session(pid: 52)], [host.session(state: .launching)]] {
            XCTAssertNil(SessionMissionTarget.selected(task, host: "studio", current: rows))
        }
        let alternate = host.session(project: "sample-\u{212A}")
        XCTAssertNotEqual(SessionMissionTarget.selected(alternate, host: "studio", current: [alternate]), target)
    }

    func testLocalCommandPinsTheReceiptHostAndPreservesThePersonBoundary() {
        let inherited = ["VAPOR_HOST_ID": "other", "VAPOR_DAEMON_URL": "https://other.invalid"]
        for marker in ["VAPOR_SESSION_ID", "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL"] {
            var wrapped = inherited
            wrapped[marker] = ""
            let env = CloudHostLinker.commandEnvironment(wrapped, endpoint: .defaultLocal, host: "fixture-desk")
            XCTAssertEqual(env["VAPOR_HOST_ID"], "fixture-desk")
            XCTAssertEqual(env["VAPOR_DAEMON_URL"], DaemonEndpoint.defaultLocal.rawString)
            XCTAssertEqual(env[marker], "")
            XCTAssertThrowsError(try CloudHostLinker.requirePerson { env[$0] != nil }, marker)
        }
        let ordinary = CloudHostLinker.commandEnvironment(inherited, endpoint: .defaultLocal, host: nil)
        XCTAssertEqual(ordinary["VAPOR_HOST_ID"], "other")
        XCTAssertNoThrow(try CloudHostLinker.requirePerson { ordinary[$0] != nil })
    }

    // spec[verify mission.keep.no-copy]
    func testKeepingIsExplicitAndNeverPromptsTheCurrentSession() async throws {
        let host = SessionMissionFixture()
        let editor = try host.make()
        await editor.read { true }
        XCTAssertTrue(editor.canKeep)
        XCTAssertTrue(host.keepIDs.isEmpty)
        host.failKeep = true
        await editor.keep { true }
        let id = try XCTUnwrap(editor.keepID)
        XCTAssertEqual(editor.problem, .keep)
        host.failKeep = false
        await editor.read { true }
        await editor.keep { true }
        XCTAssertEqual(host.keepIDs, [id, id])
        XCTAssertEqual(editor.mission, host.actor)
        XCTAssertTrue(editor.acceptsPrompt)
        XCTAssertTrue(host.sends.isEmpty)
        let reopened = try host.make()
        await reopened.read { true }
        await reopened.keep { true }
        XCTAssertEqual(reopened.offer?.id, host.actor)
        XCTAssertEqual(host.keepIDs.count, 2)
    }

    // spec[verify mission.domain.prompt-into]
    func testStaleVisibleRevisionRechecksBeforeAdmissionAndPreservesThePrompt() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        let editor = try host.make()
        await editor.read { true }
        let original = try XCTUnwrap(editor.offer)
        let text = "@other Compare the release notes."
        editor.change(text)
        let edit = editor.edit
        editor.change("Different")
        editor.change(text)
        await editor.submit(original, edit: edit) { true }
        XCTAssertEqual(host.commands.count, 1)
        host.revision += 1
        await editor.submit(original, edit: editor.edit) { true }
        XCTAssertEqual(editor.problem, .changed)
        XCTAssertEqual(editor.offer?.revision, 3)
        XCTAssertEqual(editor.draft, text)
        XCTAssertTrue(host.sends.isEmpty)
        await editor.submit(try XCTUnwrap(editor.offer), edit: editor.edit) { true }
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(host.sends.first)) as? [String: Any]
        XCTAssertEqual(body?["prompt"] as? String, text)
        XCTAssertEqual(editor.receipt?.progress, .queued)
        XCTAssertEqual(editor.draft, text)
        host.result = "failed"
        await editor.check { true }
        XCTAssertEqual(editor.receipt?.progress, .stopped)
        XCTAssertNil(editor.pending)
        XCTAssertEqual(editor.draft, text)
        XCTAssertEqual(host.sends.count, 1)
    }

    func testWithdrawalRejectsStaleTapsAndRecoversTheExactRequestAfterLostDelivery() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        let editor = try host.make()
        await editor.read { true }
        editor.change("Check the build")
        let row = try XCTUnwrap(editor.offer)
        host.interrupt = { [weak editor] in if $0 == "kept" { editor?.leave() } }
        await editor.submit(row, edit: editor.edit) { true }
        XCTAssertTrue(host.sends.isEmpty)
        host.interrupt = { [weak editor] in if $0 == "prompt" { editor?.leave() } }
        await editor.read { true }
        await editor.submit(row, edit: editor.edit) { true }
        let id = try host.submittedID()
        XCTAssertNil(editor.receipt)
        XCTAssertTrue(editor.unconfirmed)
        XCTAssertNil(editor.offer)
        XCTAssertEqual(editor.draft, "Check the build")
        host.interrupt = nil
        host.wrapper = nil
        await editor.read { true }
        XCTAssertFalse(editor.acceptsPrompt)
        host.result = "planned"
        await editor.check { true }
        XCTAssertEqual(editor.receipt?.progress, .waiting)
        XCTAssertEqual(editor.receipt?.id, id)
        host.result = "unknown"
        await editor.check { true }
        XCTAssertEqual(editor.problem, .check)
        XCTAssertEqual(editor.receipt?.progress, .waiting)
        XCTAssertEqual(editor.draft, "Check the build")
        host.result = "ok"
        await editor.check { true }
        XCTAssertEqual(editor.receipt?.progress, .started)
        XCTAssertEqual(editor.receipt?.id, id)
        XCTAssertEqual(editor.draft, "")
        XCTAssertEqual(host.sends.count, 1)
    }

    func testRetryUsesOnlyTheOriginalIDAndTheSelectedActor() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        let editor = try host.make()
        await editor.read { true }
        let shown = try XCTUnwrap(editor.offer)
        host.malformedReply = true
        editor.change("Check the build")
        await editor.submit(shown, edit: editor.edit) { true }
        XCTAssertTrue(editor.unconfirmed)
        let id = try host.submittedID()
        editor.change("New request")
        XCTAssertEqual(editor.draft, "Check the build")
        await editor.check { true }
        XCTAssertEqual(editor.problem, .check)
        host.malformedReply = false
        host.host = "other"
        await editor.submit(shown, edit: editor.edit) { true }
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(editor.pending?.id, id)
        host.host = "studio"
        host.project = "sample-\u{212A}"
        await editor.read { true }
        XCTAssertNil(editor.offer)
        host.project = "sample-K"
        host.ready = false
        await editor.read { true }
        XCTAssertFalse(editor.acceptsPrompt)
        host.ready = true
        await editor.read { true }
        await editor.check { true }
        await editor.submit(shown, edit: editor.edit) { true }
        XCTAssertEqual(try host.submittedID(), id)
        XCTAssertEqual(host.sends.count, 2)
        XCTAssertEqual(editor.receipt?.progress, .queued)
        await editor.submit(shown, edit: editor.edit) { true }
        XCTAssertEqual(host.sends.count, 2)
    }

    func testLostReplyAndNewRevisionRequireExplicitReviewUnderTheOriginalRequestID() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        host.failSend = true
        let editor = try host.make()
        await editor.read { true }
        editor.change("Check the build")
        let row = try XCTUnwrap(editor.offer)
        await editor.submit(row, edit: editor.edit) { true }
        let original = try host.submittedID()
        host.failSend = false
        await editor.submit(row, edit: editor.edit) { true }
        XCTAssertEqual(host.sends.count, 1, "Check the original request before any retry")
        host.revision += 1
        await editor.check { true }
        await editor.submit(row, edit: editor.edit) { true }
        XCTAssertEqual(editor.problem, .changed)
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(editor.draft, "Check the build")
        let fresh = try XCTUnwrap(editor.offer)
        await editor.check { true }
        await editor.submit(fresh, edit: editor.edit) { true }
        XCTAssertEqual(host.sends.count, 2)
        XCTAssertEqual(try host.submittedID(), original)
        XCTAssertEqual(editor.receipt?.id, original)
    }

    func testRecoveryInTheOriginalSessionRequiresANewReadAndNeverExposesTheDraftToAnotherAccount() async throws {
        let host = SessionMissionFixture()
        let panels = SessionMissions(run: host.run)
        let target = try host.target()
        panels.open(.init(target: target, window: 4, support: 1))
        let editor = try XCTUnwrap(panels.panel?.editor)
        await editor.read { true }
        await editor.keep { true }
        let keep = try XCTUnwrap(editor.keepID)
        let offer = try XCTUnwrap(editor.offer)
        editor.change("Compare the release notes.")
        let oldEdit = editor.edit
        let replacement = host.session(account: "other")
        let other = try XCTUnwrap(SessionMissionTarget.selected(replacement, host: "studio", current: [replacement]))
        panels.open(.init(target: other, window: 4, support: 1))
        XCTAssertEqual(panels.panel?.editor.draft, "")
        XCTAssertNil(panels.panel?.editor.mission)
        panels.open(.init(target: target, window: 5, support: 3))
        XCTAssertTrue(panels.panel?.editor === editor)
        XCTAssertEqual(editor.draft, "Compare the release notes.")
        XCTAssertEqual(editor.keepID, keep)
        XCTAssertFalse(editor.acceptsPrompt)
        await editor.read { true }
        await editor.submit(offer, edit: oldEdit) { true }
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertTrue(editor.acceptsPrompt)
        XCTAssertEqual(host.keepIDs, [keep])
    }

    func testExactCursorFindsOnlyTheSelectedActor() async throws {
        let host = SessionMissionFixture()
        var rows: [[String: Any]] = []
        for index in 0..<32 {
            var other = host.row()
            other["subject"] = NSNull()
            other["id"] = "m_" + String(format: "%026d", index)
            rows.append(other)
        }
        let cursor = try XCTUnwrap(rows.last?["id"] as? String)
        var reads = 0
        let editor = SessionMissionModel(target: try host.target()) { name, args, data in
            XCTAssertEqual(name, "studio")
            XCTAssertTrue(data.isEmpty)
            reads += 1
            if reads == 1 {
                XCTAssertEqual(args, ["mission", "kept"])
                return try JSONSerialization.data(withJSONObject: ["host_id": name, "missions": rows, "next": cursor])
            }
            XCTAssertEqual(args, ["mission", "kept", "--after", cursor])
            return try JSONSerialization.data(withJSONObject: ["host_id": name, "missions": [host.row()]])
        }
        await editor.read { true }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(editor.offer?.id, host.actor)
    }

    func testASecondActorOnTheNextPageRevokesTheDisplayedPrompt() async throws {
        let host = SessionMissionFixture()
        var first = [[String: Any]]()
        for index in 0..<31 {
            var other = host.row()
            other["id"] = "m_" + String(format: "%026d", index)
            other["subject"] = NSNull()
            first.append(other)
        }
        first.append(host.row())
        var second = host.row()
        second["id"] = "m_" + String(repeating: "z", count: 26)
        var reads = 0
        let editor = SessionMissionModel(target: try host.target()) { name, args, data in
            if args[1] == "prompt" { return try await host.run(name, args, data) }
            reads += 1
            let page: [String: Any]
            switch reads {
            case 1: page = ["host_id": name, "missions": [host.row()]]
            case 2: page = ["host_id": name, "missions": first, "next": host.actor]
            default:
                XCTAssertEqual(args, ["mission", "kept", "--after", host.actor])
                page = ["host_id": name, "missions": [second]]
            }
            return try JSONSerialization.data(withJSONObject: page)
        }
        await editor.read { true }
        editor.change("Check the build")
        await editor.submit(try XCTUnwrap(editor.offer), edit: editor.edit) { true }
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(editor.problem, .changed)
        XCTAssertNil(editor.offer)
        XCTAssertEqual(editor.draft, "Check the build")
    }

    func testSizeAfterEscapingAndAmbiguousRows() async throws {
        XCTAssertTrue(SessionMission.valid(String(repeating: "é", count: 4096)))
        for text in [" ", "a\0b", String(repeating: "é", count: 4097), String(repeating: "\"", count: 8192)] {
            XCTAssertFalse(SessionMission.valid(text))
        }
        let host = SessionMissionFixture()
        var other = host.row()
        other["id"] = "m_" + String(repeating: "z", count: 26)
        let editor = SessionMissionModel(target: try host.target()) { _, _, _ in
            try JSONSerialization.data(withJSONObject: ["host_id": "studio", "missions": [host.row(), other]])
        }
        await editor.read { true }
        XCTAssertNil(editor.offer)
        XCTAssertFalse(editor.canKeep)
        XCTAssertEqual(editor.problem, .changed)
    }
}
