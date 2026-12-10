// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// The file that keeps prompts with no session, on disk. The codec is tested without a
/// disk in `VaporMacCoreTests`.
final class PendingDispatchStoreTests: XCTestCase {
    private var folder: URL!
    private var url: URL { folder.appendingPathComponent("nested").appendingPathComponent(PendingDispatchFile.fileName) }

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vapor-pending-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func row(_ id: String, phase: PendingDispatch.Phase = .queued) -> PendingDispatch {
        PendingDispatch(id: id, prompt: "fix the flaky test", composerText: "fix the flaky test", project: "vapor",
                        provider: .codex, hostId: "studio", connection: "local:http://127.0.0.1:7845",
                        knownSessions: ["task-1"], createdAtSecs: 1_765_000_000, phase: phase)
    }

    func testSaveWritesPrivatelyAndRemovesTheFileOnceNothingIsKept() throws {
        XCTAssertEqual(PendingDispatchFile.load(from: url).1, .missing)
        let rows = [row("dispatch-1"), row("dispatch-2", phase: .failed("no answer", .timedOut))]
        try PendingDispatchFile.save(rows, to: url)
        let (loaded, outcome) = PendingDispatchFile.load(from: url)
        XCTAssertEqual(outcome, .loaded)
        XCTAssertEqual(loaded, rows)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600, "a prompt is the person's text: only they can read it")

        try PendingDispatchFile.save([], to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "no prompt stays on disk once it has a session")
        try PendingDispatchFile.save([], to: url)
    }

    func testAnUnreadableFileIsMovedAsideAndPromptsAreKeptAgain() throws {
        let aside = PendingDispatchFile.asideURL(for: url)
        XCTAssertEqual(aside.lastPathComponent, "pending-dispatches.json.unreadable")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        try Data("not json".utf8).write(to: url)
        let first = PendingDispatchStore(url: url)
        XCTAssertTrue(first.restored.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: aside), Data("not json".utf8), "the bad file is kept to look at")

        // Keeping prompts goes on: the next write lands and the next launch reads it.
        first.save([row("dispatch-1")])
        first.flush()
        XCTAssertEqual(PendingDispatchStore(url: url).restored.map(\.id), ["dispatch-1"])

        // A second bad file replaces the copy set aside, so there is only ever one.
        try Data(#"{"version": 99, "rows": []}"#.utf8).write(to: url)
        XCTAssertEqual(PendingDispatchFile.load(from: url).1, .setAside)
        XCTAssertEqual(try Data(contentsOf: aside), Data(#"{"version": 99, "rows": []}"#.utf8))
        let kept = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertEqual(kept, ["pending-dispatches.json.unreadable"])
    }

    func testARowThatCannotBeReadIsCopiedAsideBeforeTheNextSaveErasesIt() throws {
        let aside = PendingDispatchFile.asideURL(for: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The second row has no send time, so it cannot be read.
        let document = #"""
        {"version": 1, "rows": [
          {"id": "dispatch-1", "prompt": "fix the flaky test", "provider": "claude", "sent_at_secs": 1765000000},
          {"id": "dispatch-2", "prompt": "a prompt worth keeping", "provider": "claude", "sent_at_secs": "soon"}
        ]}
        """#
        try Data(document.utf8).write(to: url)

        let recorder = FlightRecorder()
        let store = PendingDispatchStore(url: url, recorder: recorder)
        XCTAssertEqual(store.restored.map(\.id), ["dispatch-1"])
        XCTAssertEqual(try Data(contentsOf: aside), Data(document.utf8), "the whole file is kept to look at")
        let event = try XCTUnwrap(recorder.recent().first { $0.event == "pending_dispatches_rows_skipped" })
        XCTAssertEqual(event.detail, "skipped=1 copy=unreadable")

        // The next save writes only the row that was read. The copy still holds the other.
        store.save(store.restored)
        store.flush()
        XCTAssertEqual(PendingDispatchFile.load(from: url).1, .loaded)
        XCTAssertTrue(String(decoding: try Data(contentsOf: aside), as: UTF8.self).contains("a prompt worth keeping"))

        // The copy can hold prompts sent through the relay: it goes at sign-out.
        store.removeAside()
        store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
