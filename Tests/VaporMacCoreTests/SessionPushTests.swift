// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class SessionPushTests: XCTestCase {
    private func row(_ host: String?, _ id: String = "same") -> TaskRecord {
        TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "", project: "", rexSession: "",
                   state: .waiting, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
    }

    private func route(_ host: String?, _ id: String? = "same", type: String = "task_updated") throws -> PushRoute {
        var metadata = ["eventType": type]
        metadata["hostId"] = host
        metadata["taskId"] = id
        let data = try JSONEncoder().encode(["vapor": metadata])
        return try JSONDecoder().decode(PushRoute.self, from: data)
    }

    func testMissingHostDoesNotOpenAnotherMacAfterTheFilterResets() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        // A refresh removes the missing Mac and leaves the full list visible.
        XCTAssertNil(selection.requested(in: [row("laptop")]))
        XCTAssertNil(selection.requested(in: [row(nil)]))
        let result = try XCTUnwrap(selection.requested(in: [row("laptop"), row("studio")]))
        XCTAssertEqual(result.hostId, "studio")
        selection.open(result)
        XCTAssertNil(selection.pending)
        XCTAssertNil(selection.inspected(in: [row("laptop")]))
        XCTAssertEqual(selection.inspected(in: [row("studio")])?.id, "same")
    }

    func testSecondNotificationWithTheSameSessionIDSwitchesHosts() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        let first = selection.pending
        selection.receive(try route("laptop"))
        XCTAssertNotEqual(first, selection.pending)
        XCTAssertNil(selection.requested(in: [row("studio")]))
        XCTAssertEqual(selection.requested(in: [row("laptop")])?.hostId, "laptop")
        XCTAssertNil(selection.requested(in: [row("laptop"), row("laptop")]))
    }

    func testHostSelectionAndManualOpenCancelPendingNavigation() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        selection.cancelPending()
        XCTAssertNil(selection.requested(in: [row("studio")]))
        selection.receive(try route("studio"))
        selection.open(row("laptop"))
        XCTAssertNil(selection.requested(in: [row("studio")]))
        XCTAssertEqual(selection.inspected(in: [row("laptop")])?.hostId, "laptop")
    }

    func testPairingChangeDiscardsBothPendingAndPresentedSessions() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        selection.reset()
        XCTAssertNil(selection.requested(in: [row("studio")]))
        selection.open(row("studio"))
        selection.reset()
        XCTAssertNil(selection.inspected(in: [row("studio")]))
    }

    func testRouteRequiresBothIDsAndAnExplicitSessionEvent() throws {
        var selection = CompanionSessionSelection()
        for bad in [try route(nil), try route(""), try route("studio", nil), try route("studio", ""),
                    try route("studio", type: "reset_eligible"), try route("studio", type: "other")] {
            selection.receive(try route("studio"))
            selection.receive(bad)
            XCTAssertNil(selection.pending)
        }
    }

    func testTargetsCompareSeparateHostAndSessionBytesEvenAfterOpening() throws {
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        var selection = CompanionSessionSelection()
        for (host, id, otherHost, otherID) in [
            (composed, "s", decomposed, "s"), ("mac", composed, "mac", decomposed),
            ("left:part", "end", "left", "part:end"),
        ] {
            selection.receive(try route(host, id))
            let before = selection.pending
            XCTAssertNil(selection.requested(in: [row(otherHost, otherID)]))
            selection.open(row(host, id))
            XCTAssertNil(selection.inspected(in: [row(otherHost, otherID)]))
            selection.receive(try route(otherHost, otherID))
            XCTAssertNotEqual(selection.pending, before)
        }
    }

    func testAByteOnlyListRefreshCanResolveAPendingRoute() throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        for (before, after) in [(row(composed), row(decomposed)), (row("studio", composed), row("studio", decomposed))] {
            var selection = CompanionSessionSelection()
            selection.receive(try route(after.hostId, after.id))
            XCTAssertNil(selection.requested(in: [before]))
            XCTAssertNotEqual([before].map(\.hostIdentity), [after].map(\.hostIdentity),
                              "Visible row observation must wake pending push navigation")
            XCTAssertEqual(selection.requested(in: [after])?.hostIdentity, after.hostIdentity)
        }
    }
}
