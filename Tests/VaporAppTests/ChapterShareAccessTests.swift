// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class ChapterShareAccessTests: XCTestCase {
    // spec[verify session.live.revocation]
    func testReplacingAnAccountOrSelectingAnotherRowWithdrawsBeforeTheNextFrame() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PoolStore(session: URLSession(configuration: .ephemeral),
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
                          "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path],
            loadCloudToken: { nil }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil })
        let row = TaskRecord(id: "t", prompt: "", title: "", provider: .codex, cwd: "", project: "",
                             rexSession: "", sessionId: "w", state: .working, headline: "",
                             createdAtSecs: 18, updatedAtSecs: 19, hostId: "studio")
        let scope = try XCTUnwrap(SharedChapterScope(row))
        var count = 0
        store.cloudToken = "fixture-first"
        let first = SharedChapterAccess(scope: scope) { count += 1 }
        store.chapterAccess = first
        store.cloudToken = "fixture-replacement"
        XCTAssertEqual(count, 1)
        store.cloudToken = "fixture-first"
        XCTAssertEqual(count, 1)
        let model = MainWindowModel(defaults: nil)
        model.selection = row.hostIdentity
        let second = SharedChapterAccess(scope: scope) { count += 1 }
        model.chapterAccess = second
        model.selection = "studio:other"
        XCTAssertEqual(count, 2)
        model.selection = row.hostIdentity
        XCTAssertEqual(count, 2)
        withExtendedLifetime((first, second)) {}
    }
}
