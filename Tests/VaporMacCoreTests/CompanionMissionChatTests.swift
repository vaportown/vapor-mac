// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VaporMacCore

final class CompanionMissionChatTests: XCTestCase, @unchecked Sendable {
    private func task(id: String = "chat", host: String = "studio", account: String? = "one",
                      wrapper: String? = "original", pid: UInt32? = 10, created: UInt64 = 30,
                      title: String = "Review", prompt: String = "Tuesday? target #1", project: String = "app",
                      cwd: String = "/app", state: TaskState = .working, managed: Bool = false,
                      origin: TaskOrigin? = .dispatch, window: String? = "view", block: String? = "left") -> TaskRecord {
        TaskRecord(id: id, prompt: prompt, title: title, provider: .codex, cwd: cwd, project: project,
                   rexSession: "chat", rexWindow: window, rexBlock: block, accountId: account, sessionId: wrapper,
                   pid: pid, state: state, headline: "Working", createdAtSecs: created, updatedAtSecs: 35,
                   hostId: host, origin: origin, facets: managed ? ["vapor.mission": .object([:])] : [:])
    }

    func testAReplacementCannotInheritAConfirmedMissionSelection() {
        var selection = CompanionSessionSelection()
        let original = task()
        selection.openMissionChat(original)
        XCTAssertEqual(selection.inspected(in: [task(title: "Reply")])?.title, "Reply")
        XCTAssertNil(selection.inspected(in: [task(wrapper: "reused")]))
        XCTAssertNil(selection.inspected(in: [task(account: "other")]))
        XCTAssertNil(selection.inspected(in: [task(pid: 11)]))
        XCTAssertNil(selection.inspected(in: [task(created: 31)]))
        XCTAssertNil(selection.inspected(in: [task(project: "changed")]))
        XCTAssertNil(selection.inspected(in: [task(cwd: "/changed")]))
        XCTAssertNil(selection.inspected(in: [task(prompt: "Tuesday? target #2")]))
        XCTAssertNil(selection.inspected(in: [task(state: .exited)]))
        XCTAssertNil(selection.inspected(in: [task(managed: true)]))
        XCTAssertNil(selection.inspected(in: [original, task(wrapper: "reused")]))
        selection.open(task(wrapper: "reused"))
        XCTAssertEqual(selection.inspected(in: [task(wrapper: "reused")])?.sessionId, "reused")
    }

    func testConfirmedFocusRequestBindsEveryFieldAndSendsNoPromptOrPath() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://example.test/api/relay")!, token: "fixture"))
        let request = try client.confirmedFocusRequest(task())
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/api/relay/v1/tasks/chat/focus-confirmed?host_id=studio")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, VaporClient.focusTimeout)
        let data = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let expected: NSDictionary = [
            "task_id": "chat", "host_id": "studio", "created_at_secs": 30, "provider": "codex",
            "session_id": "original", "account_id": "one", "pid": 10, "rex_session": "chat",
            "rex_window": "view", "rex_block": "left",
            "prompt_sha256": "ac9bcf8e90e0a21862790d14e61969168f6a9318080775a64e792d4850b24c28",
            "project_sha256": "a172cedcae47474b615c54d510a5d84a8dea3032e958587430b413538be3f333",
            "cwd_sha256": "f53b52ad6d21cceb72dfa78fb67614fe14f110c58e68412b01508d6a485501c3"
        ]
        XCTAssertEqual(object, expected)
        XCTAssertEqual(try client.confirmedFocusRequest(task(origin: nil)).httpBody, data)

        let sparse = task(account: nil, wrapper: nil, pid: nil, prompt: "e\u{301}?", window: nil)
        let sparseBody = try XCTUnwrap(client.confirmedFocusRequest(sparse).httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: sparseBody) as? [String: Any])
        XCTAssertEqual(fields.count, expected.count)
        for key in ["session_id", "account_id", "pid", "rex_window"] {
            XCTAssertTrue(fields[key] is NSNull)
        }
        XCTAssertEqual(fields["prompt_sha256"] as? String, "3b65408773ba79465a5e76d09719f3917022acdfc264982dbdee9b2573ab783f")
        for refused in [task(state: .exited), task(managed: true), task(origin: .unknown("future")), task(origin: .terminal),
                        task(block: nil), task(block: " "), task(block: String(repeating: "x", count: 8192))] {
            XCTAssertThrowsError(try client.confirmedFocusRequest(refused))
        }
    }

    @MainActor
    func testARealDispatchMayAttachItsWrapperOnceToTheSameLaunch() async throws {
        let sparse = task(wrapper: nil, pid: nil, origin: nil)
        let row = task()
        var reads = 0
        let opened = try await CompanionMissionChat.open(sparse, alsoOnMac: true, authorized: { true }, read: {
            reads += 1
            return [row]
        }, focus: { target in
            XCTAssertEqual(target, row)
            return self.focusReply
        })
        XCTAssertEqual(opened, row)
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(CompanionMissionChat.sameReceipt(task(origin: nil), as: row))

        for replacement in [task(project: "elsewhere"), task(created: 40), task(prompt: "another launch"),
                            task(block: "other"), task(account: "other"), task(origin: .terminal)] {
            do {
                _ = try await CompanionMissionChat.open(sparse, alsoOnMac: false, authorized: { true }, read: {
                    [replacement]
                }, focus: { _ in XCTFail("Unexpected focus"); return self.focusReply })
                XCTFail("A sparse receipt still binds the dispatch.")
            } catch CompanionMissionChat.Failure.changed {}
        }
        reads = 0
        do {
            _ = try await CompanionMissionChat.open(sparse, alsoOnMac: true, authorized: { true }, read: {
                reads += 1
                return reads == 1 ? [row] : [self.task(wrapper: "other")]
            }, focus: { _ in self.focusReply })
            XCTFail("Once confirmed, the wrapper must stay fixed.")
        } catch CompanionMissionChat.Failure.changed {}
    }

    @MainActor
    func testReadingHereNeverFocusesAndRefusedFocusNeverFallsBack() async throws {
        for row in [task(), task(origin: nil, block: nil)] {
            var reads = 0
            let result = try await CompanionMissionChat.open(row, alsoOnMac: false, authorized: { true }, read: {
                reads += 1
                return [row]
            }, focus: { _ in
                XCTFail("Reading the chat on iPhone cannot change focus on the Mac.")
                return self.focusReply
            })
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(result, row)
        }
        for status in [403, 404, 412] {
            var calls = 0
            do {
                _ = try await CompanionMissionChat.open(task(), alsoOnMac: true, authorized: { true }, read: {
                    [self.task()]
                }, focus: { _ in
                    calls += 1
                    throw VaporClientError.httpError(statusCode: status, message: "Refused")
                })
                XCTFail("An old or changed host cannot confirm focus.")
            } catch CompanionMissionChat.Failure.unsupported {
                XCTAssertTrue([403, 404].contains(status))
            } catch CompanionMissionChat.Failure.changed {
                XCTAssertEqual(status, 412)
            }
            XCTAssertEqual(calls, 1)
        }
    }

    private var focusReply: FocusTaskResponse {
        FocusTaskResponse(focusedBlock: true, needsAppActivate: false,
                          rexSession: "chat", rexWindow: "view", rexBlock: "left")
    }

    @MainActor
    func testReopeningChecksOneExactReceiptBeforeAndAfterOneFocus() async throws {
        let original = task()
        let active = task(title: "Reply", state: .idle)
        let elsewhere = task(host: "other")
        for superseded in [false, true] {
            var order: [String] = []
            let opened = try await CompanionMissionChat.open(original, alsoOnMac: true, authorized: { true }, read: {
                order.append("read")
                return [elsewhere, order.count == 1 ? original : active]
            }, focus: { target in
                order.append("focus")
                XCTAssertEqual(target, original)
                if superseded { throw VaporClientError.httpError(statusCode: 409, message: "Superseded") }
                return self.focusReply
            })
            XCTAssertEqual(order, ["read", "focus", "read"])
            XCTAssertEqual(opened, active)
        }
    }

    @MainActor
    func testMissingAmbiguousOrReplacedChatFailsClosedBeforeOrDuringFocus() async throws {
        let original = task()
        let changed: [[TaskRecord]] = [
            [], [original, original], [original, task(wrapper: "reused")], [task(host: "other")],
            [task(account: "reused")], [task(wrapper: "reused")], [task(created: 53)], [task(pid: 11)],
            [task(project: "elsewhere")], [task(cwd: "/elsewhere")], [task(prompt: "Tuesday? target #2")],
            [task(state: .exited)], [task(managed: true)], [task(origin: .unknown("future"))], [task(block: "replaced")]
        ]
        for rows in changed {
            for stop in [1, 2] {
                var reads = 0, calls = 0
                do {
                    _ = try await CompanionMissionChat.open(original, alsoOnMac: true, authorized: { true }, read: {
                        reads += 1
                        return reads == stop ? rows : [original]
                    }, focus: { _ in
                        calls += 1
                        return self.focusReply
                    })
                    XCTFail("A changed record cannot open the Mission chat.")
                } catch CompanionMissionChat.Failure.changed {}
                XCTAssertEqual(reads, stop)
                XCTAssertEqual(calls, stop - 1)
            }
        }
    }

    @MainActor
    func testAuthorityIsCheckedAtEveryBoundaryAndWrongFocusIsRejected() async throws {
        let original = task()
        for stop in 0...3 {
            var count = 0
            do {
                _ = try await CompanionMissionChat.open(original, alsoOnMac: true, authorized: { count < stop }, read: {
                    count += 1
                    return [original]
                }, focus: { _ in
                    count += 1
                    return self.focusReply
                })
                XCTFail("Leaving the Mission must end navigation.")
            } catch is CancellationError {}
            XCTAssertEqual(count, stop)
        }
        var reads = 0, calls = 0
        do {
            _ = try await CompanionMissionChat.open(original, alsoOnMac: true, authorized: { true }, read: {
                reads += 1
                return [original]
            }, focus: { _ in
                calls += 1
                return FocusTaskResponse(focusedBlock: true, needsAppActivate: false,
                                         rexSession: "chat", rexWindow: "view", rexBlock: "another")
            })
            XCTFail("An unrelated Rex block cannot confirm the selected chat.")
        } catch CompanionMissionChat.Failure.changed {}
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(calls, 1)
    }
}
