// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore
import XCTest
@testable import VaporUI

@MainActor
final class SessionForumQuestionTests: XCTestCase {
    private func task(_ mission: String = "book", project: String = "Café", created: UInt64 = 8,
                      state: TaskState = .exited, attention: TaskAttention? = nil,
                      headline: String = "", updated: UInt64 = 12) -> TaskRecord {
        TaskRecord(id: "pass", prompt: "", title: "", provider: .codex, cwd: "/work", project: project,
                   rexSession: "", sessionId: "wrapper", state: state, headline: headline, createdAtSecs: created,
                   updatedAtSecs: updated, hostId: "studio", attention: attention,
                   facets: ["vapor.mission": ["mission_id": .string(mission), "run_id": "pass", "question_id": "wrong-id"]])
    }

    private func client(_ account: String = "one") -> VaporClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionQuestionProtocol.self]
        return VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: account),
                           session: URLSession(configuration: configuration))
    }

    // spec[verify field.forum.discussions]
    func testOnlyTheSelectedMissionPassCanOpenAQuestion() async throws {
        let client = client()
        let source = try XCTUnwrap(SessionQuestionPass(task(), mode: client.mode))
        let first = try await source.read(using: client)
        XCTAssertEqual(first, .older("newer"))
        let opened = try await source.read(after: "newer", using: client)
        guard case .opened(let question) = opened else { return XCTFail("Missing answer") }
        XCTAssertEqual(question.id, "q-pass")
        XCTAssertEqual(question.answer, "**Ship**")
        let recent = try XCTUnwrap(SessionQuestionPass(task("recent"), mode: client.mode))
        let automatic = try await recent.read(using: client)
        XCTAssertEqual(automatic, opened)
    }

    func testDoNotGuessFromAProjectOrADifferentPass() async throws {
        let client = client()
        for mission in ["no-project", "other-project", "other-wake", "no-launch", "bad-id", "missing"] {
            let source = try XCTUnwrap(SessionQuestionPass(task(mission), mode: client.mode))
            let result = try await source.read(using: client)
            XCTAssertEqual(result, .absent, mission)
        }
        for mission in ["other-host", "question-host", "question-project", "wrong-id"] {
            let source = try XCTUnwrap(SessionQuestionPass(task(mission), mode: client.mode))
            do {
                _ = try await source.read(using: client)
                XCTFail("A mismatched reply escaped its original scope")
            } catch VaporClientError.invalidResponse {}
        }
    }

    func testReadOnAttentionOrCompletionWithoutFollowingEveryActivityUpdate() throws {
        let mode = client().mode
        let active = try XCTUnwrap(SessionQuestionPass(task(state: .working), mode: mode))
        XCTAssertEqual(active, SessionQuestionPass(task(state: .working, headline: "Reading", updated: 13), mode: mode))
        let attention = TaskAttention(kind: .question, message: "Ship?", sinceSecs: 20)
        let waiting = try XCTUnwrap(SessionQuestionPass(task(state: .working, attention: attention), mode: mode))
        XCTAssertNotEqual(waiting, active)
        XCTAssertEqual(waiting, SessionQuestionPass(task(state: .waiting, attention: attention, updated: 21), mode: mode))
        let idle = try XCTUnwrap(SessionQuestionPass(task(state: .idle), mode: mode))
        XCTAssertNotEqual(active, idle)
        XCTAssertNotEqual(idle, SessionQuestionPass(task(state: .exited), mode: mode))
    }

    func testReplacingTheSessionOrAccountDiscardsTheReader() async throws {
        let first = client()
        let next = client("two")
        let source = try XCTUnwrap(SessionQuestionPass(task(), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(project: "Cafe\u{301}"), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(created: 9), mode: first.mode))
        XCTAssertNotEqual(source, SessionQuestionPass(task(), mode: next.mode))
        var row = task()
        row.hostId = nil
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        row.hostId = "elsewhere"
        XCTAssertNotEqual(source, SessionQuestionPass(row, mode: first.mode))
        row.hostId = "studio"
        row.facets["vapor.mission"] = ["mission_id": "book", "run_id": "wrapper"]
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        row.facets = ["plugin": ["question_id": "q-pass", "mission_id": "book", "run_id": "pass"]]
        XCTAssertNil(SessionQuestionPass(row, mode: first.mode))
        XCTAssertNil(SessionQuestionPass(task(project: "*"), mode: first.mode))
        do {
            _ = try await source.read(using: next)
            XCTFail("A previous account's question reached a new account")
        } catch VaporClientError.invalidResponse {}
    }
}

private final class SessionQuestionProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.pathComponents.count == 5, url.host == "example.invalid", request.httpMethod == "GET",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.contains(.init(name: "host_id", value: "studio")) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let key = url.pathComponents[2] == "missions" ? url.pathComponents[3] : url.lastPathComponent
        let host = key == "other-host" ? "elsewhere" : "studio"
        let project = key == "other-project" ? "Cafe\u{301}" : "Café"
        var reply: [String: Any] = ["host": host]
        if url.path == "/v1/missions/\(key)/passes" {
            let newer = key == "book" && !items.contains(.init(name: "after", value: "newer"))
            let question: String = switch key {
            case "bad-id": ".."
            case "question-host": "other-host"
            case "question-project": "other-project"
            case "wrong-id": "wrong-id"
            default: "q-pass"
            }
            let wake = ["kind": key == "other-wake" ? "manual" : "question", "question_id": question]
            var pass: [String: Any] = ["id": newer || key == "missing" ? "newer" : "pass",
                "mission_id": key, "started_at_secs": 6, "reserved_microfuel": 2, "estimated_settlement": false,
                "launch_claimed": key != "no-launch", "routes": [], "checkpoint": ["result": "Done", "next_wake": wake]]
            if key != "no-project" { pass["project"] = project }
            reply["passes"] = [pass]
            if newer { reply["next_cursor"] = "newer" }
        } else if url.path == "/v1/forum/questions/\(key)", items.contains(.init(name: "project", value: "Café")) {
            reply["question"] = ["id": key == "wrong-id" ? "q-other" : key, "project": project, "audience": "owner",
                                 "author": "manager", "question": "Ship?", "answer": "**Ship**", "created_at_secs": 9, "updated_at_secs": 11]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client?.urlProtocolDidFinishLoading(self)
    }
}
