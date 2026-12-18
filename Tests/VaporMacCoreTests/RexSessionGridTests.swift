// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class RexSessionGridTests: XCTestCase {
    private let local = DaemonFeatures(version: nil, features: ["rex-session-grid-v1"], host: "studio")

    private func session(_ id: String, host: String = "studio", block: String? = nil,
                         pid: UInt32 = 123, state: TaskState = .working, title: String = "private") -> TaskRecord {
        TaskRecord(id: id, prompt: "private prompt", title: title, provider: .codex, cwd: "/private",
                   project: "private", rexSession: "", rexBlock: block ?? "block:\(id)",
                   sessionId: id, pid: pid, state: state, headline: "private", createdAtSecs: 1, updatedAtSecs: 2,
                   hostId: host, origin: .terminal)
    }

    // spec[verify session.grid.private] spec[verify session.grid.pin]
    func testOnlyActiveLocalIdentitiesInDrawnOrderReachTheHost() throws {
        let rows = [session("z", state: .idle), session("a", host: "remote"), session("ended", state: .exited),
                    session("mission-pass"), session("a", pid: 456), session("unbound", pid: 0), session("bad id")]
        let grid = try XCTUnwrap(RexSessionGrid(features: local, ordered: rows))
        let data = try JSONEncoder().encode(grid)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
        let expected: NSDictionary = [
            "host_id": "studio",
            "rows": [
                ["task_id": "z", "session_id": "z", "block_id": "block:z", "pid": 123],
                ["task_id": "a", "session_id": "a", "block_id": "block:a", "pid": 456],
            ],
        ]
        XCTAssertEqual(object, expected)
        XCTAssertEqual(grid, RexSessionGrid(features: local, ordered: [session("z", title: "Updated"), session("a", pid: 456)]))
        XCTAssertNotEqual(grid, RexSessionGrid(features: local, ordered: rows.reversed()))
    }

    func testOldHostsAmbiguousPanesAndAnUnboundTargetCannotReorderRex() {
        let a = session("a")
        XCTAssertNil(RexSessionGrid(features: .init(version: nil, features: [], host: "studio"), ordered: [a]))
        XCTAssertNil(RexSessionGrid(features: local, ordered: [a, session("b", block: "block:a")]))
        XCTAssertNil(RexSessionGrid(features: local, ordered: [a, session("a", block: "block:b")]))
        XCTAssertNil(RexSessionGrid(features: local, ordered: [session("a", host: "remote")]))
        XCTAssertNil(RexSessionGrid(features: local, ordered: [session("a", block: "")]))
    }
}
