// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

// Linux XCTest discovery passes this stateless fixture to its MainActor test.
final class SharedChapterHistoryTests: XCTestCase, @unchecked Sendable {
    private func row(_ host: String = "fixture-host", wrapper: String? = "fixture-wrapper",
                     created: UInt64 = 1, native: Bool = true) -> TaskRecord {
        var record = TaskRecord(id: "fixture-task", prompt: "Private request.", title: "", provider: .claude,
            cwd: "", project: "", rexSession: "", sessionId: wrapper, state: .working,
            headline: "", createdAtSecs: created, updatedAtSecs: 3, hostId: host)
        if native {
            record.facets["vapor.native_session"] = .object([
                "provider": .string("claude"), "id": .string("11111111-1111-1111-1111-111111111111")
            ])
        }
        return record
    }

    func testLiveRoutingRowAndAccountMustAgreeEvenWhenPhoneHasNoNativeFacet() throws {
        let local = try XCTUnwrap(SharedChapterScope(row()))
        let paired = try XCTUnwrap(SharedChapterScope(row(native: false)))
        let binding = try local.binding(owner: "account")
        XCTAssertEqual(try paired.binding(owner: "account"), binding)
        XCTAssertNotEqual(local, paired)
        for other in [row("other"), row(created: 2), row(wrapper: "other")] {
            XCTAssertNotEqual(try XCTUnwrap(SharedChapterScope(other)).binding(owner: "account"), binding)
        }
        XCTAssertNotEqual(try paired.binding(owner: "account2"), binding)
        XCTAssertThrowsError(try paired.binding(owner: nil))
        XCTAssertThrowsError(try paired.binding(owner: ""))
        XCTAssertNil(SharedChapterScope(row(wrapper: nil)))
        XCTAssertNil(SharedChapterScope(row("bad host")))
    }

    // spec[verify session.live.revocation]
    @MainActor func testOneLiveRowOnOneMacIsRequiredThroughTheWholeVisit() async throws {
        let scope = try XCTUnwrap(SharedChapterScope(row()))
        let host = HostSummary(hostId: "fixture-host", name: "Studio", online: true, lastSeenSecs: 12,
                               projectCount: 1, activeTasks: 1)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [row()], hosts: [host])
        XCTAssertNotNil(scope.resolve(in: state))
        var withdrawals = 0
        let access = SharedChapterAccess(scope: scope) { withdrawals += 1 }
        access.observe(state)
        XCTAssertEqual(withdrawals, 0)
        state.tasks.append(row(wrapper: "other"))
        XCTAssertNil(scope.resolve(in: state))
        access.observe(state)
        state.tasks = [row()]
        access.observe(state)
        access.revoke()
        XCTAssertEqual(withdrawals, 1)
        state.hosts.append(host)
        XCTAssertNil(scope.resolve(in: state))
        state.hosts = [host]
        state.tasks = [row(native: false)]
        XCTAssertNil(scope.resolve(in: state))
    }

    private func page(_ name: String = "supplied_digests", latest: String? = nil) throws -> SessionChapters {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/SessionChapters"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        if let latest {
            json["latest_turn"] = ["turn": 3, "exchange_id": "private-id", "summary": latest]
            json["pending_turn"] = ["turn": 4, "exchange_id": "private-id", "request": "private-request", "response": "private-response"]
        }
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "fixture-host")
        var request = try XCTUnwrap(SessionChapterRequest(task: row(), features: features, local: true))
        request.expand = 1
        return try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: json)))
    }

    // spec[verify session.summary.relay-form] spec[verify session.timeline.chapter-reader]
    func testOnlyGeneratedFieldsAndRequestedExpansionLeaveTheMac() throws {
        let shared = try SharedChapterHistory(page(latest: "Finished."), prompt: row().prompt)
        let body = try shared.encode()
        let text = String(decoding: body, as: UTF8.self)
        for field in ["private", "fixture", "exchange", "request", "response", "session", "trail"] {
            XCTAssertFalse(text.contains(field), field)
        }
        let read = try SharedChapterHistory.read(body, expand: 1)
        XCTAssertEqual(read, shared)
        XCTAssertTrue(read.pending)
        XCTAssertEqual(read.latest, "Finished.")
        XCTAssertEqual(read.chapters.first?.turns, ["Checked the baseline.", "Compared the second sample."])
        XCTAssertTrue(read.permits(1))
        XCTAssertFalse(read.permits(3))
        XCTAssertFalse(read.permits(999))
        XCTAssertThrowsError(try SharedChapterHistory.read(body, expand: nil))
        XCTAssertThrowsError(try SharedChapterHistory.read(body, expand: 3))
        XCTAssertThrowsError(try SharedChapterHistory(page("indexed_activity"), prompt: ""))
        for value in ["Excerpt · private.", "  Excerpt · private.", "Summary unavailable. Turn failed.",
                      "Private request.", "The first turn has no generated summary.", "Read /private/home.",
                      "Read C:\\Users\\private.", "file:%2fprivate", "See ../secret.", "See ~/private."] {
            XCTAssertNil(try SharedChapterHistory(page(latest: value), prompt: row().prompt).latest, value)
        }
    }

    func testRejectsUntrustedRangesTextPathsAndOverflow() throws {
        let shared = try SharedChapterHistory(page(), prompt: "")
        let body = try shared.encode()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let chapter = try XCTUnwrap((fields["chapters"] as? [[String: Any]])?.first)
        for invalid in [
            ["first": 2, "last": 1],
            ["first": 1, "last": Int.max],
            ["first": 1, "last": 2, "summary": "Excerpt · raw"],
            ["first": 1, "last": 2, "summary": "Open c:\\private"],
            ["first": 1, "last": 2, "summary": String(repeating: "a", count: 2049)],
        ] as [[String: Any]] {
            fields["chapters"] = [invalid]
            XCTAssertThrowsError(try SharedChapterHistory.read(JSONSerialization.data(withJSONObject: fields), expand: nil))
        }
        fields["chapters"] = [chapter, chapter]
        XCTAssertThrowsError(try SharedChapterHistory.read(JSONSerialization.data(withJSONObject: fields), expand: 1))
        XCTAssertThrowsError(try SharedChapterHistory.read(Data(repeating: 0, count: 400_000), expand: nil))
    }
}
