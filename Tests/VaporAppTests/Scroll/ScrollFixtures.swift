// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

/// Both the hidden tests and the display run use the full menu, including
/// the logins and the Closed section between the prompt and footer.
@MainActor
enum MenuScrollFixture {
    static let rect = NSRect(x: 0, y: 0, width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)

    static func store(linked: Bool = false, closed: Int = 20) -> PoolStore {
        let now: UInt64 = 1_799_222_400
        let tasks = (0..<(10 + closed)).map { i in
            let text = linked ? "Read https://example.invalid/releases/\(i) for details." : "Reading files"
            let question = linked && i < 10 ? TaskAttention(kind: .question, message: text, sinceSecs: now) : nil
            return TaskRecord(id: "fixture-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                              cwd: "/work/app", project: "app", rexSession: "fixture",
                              state: i < 10 ? (linked ? .waiting : .working) : .exited,
                              headline: text, createdAtSecs: now, updatedAtSecs: now - UInt64(i), attention: question)
        }
        return SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
    }

    static func linkCount(in view: NSView) -> Int {
        if let text = view as? MarkdownLinkView { return text.chips.count }
        return view.subviews.reduce(0) { $0 + linkCount(in: $1) }
    }

    /// Observe the presented surfaces without forcing a frame during the display test.
    static func paintedRows(in view: NSView) -> [VaporSceneView] {
        if let surface = view as? VaporSceneView {
            guard !surface.isHiddenOrHasHiddenAncestor, let title = surface.slots["menu.title"],
                  title.layout != nil, surface.slots["menu.mark"]?.artwork != nil,
                  !title.clip.frame.intersection(surface.visibleRect).intersection(surface.bounds).isEmpty else { return [] }
            return [surface]
        }
        return view.subviews.flatMap { paintedRows(in: $0) }
    }

    static func host(linked: Bool = false, closed: Int = 20) -> NSView {
        let host = NSHostingView(rootView: SnapshotRenderer.makeRoot(store: store(linked: linked, closed: closed)))
        host.sizingOptions = []
        host.frame = rect
        return host
    }
}

/// Both reader probes use the same 100 sessions, bound replies and eight linked paragraphs.
@MainActor
struct ReaderScrollFixture {
    let tasks: [TaskRecord]
    let replies: [SessionSummary]
    let store: PoolStore

    init(linkedReply: Bool = false, firstCaption: String? = nil) throws {
        tasks = (0..<100).map { Self.row($0, "Reading files") }
        replies = try Self.readerReplies(tasks[0], linked: linkedReply, firstCaption: firstCaption)
        store = SnapshotRenderer.makeStore(nowSecs: Self.now, tasks: tasks)
    }

    private static let now: UInt64 = 1_799_222_400
    static func row(_ index: Int, _ headline: String) -> TaskRecord {
        let prompt = "Compare the release with the previous build. Check the notes on the test phone and the desktop."
        return TaskRecord(id: "work-\(index)", prompt: prompt,
                          title: "Check package \(index)", provider: .codex, cwd: "/fixture", project: "studio",
                          rexSession: "test-\(index)", sessionId: "pane-\(index)", state: .working, headline: headline,
                          createdAtSecs: now - 600 - UInt64(index), updatedAtSecs: now - UInt64(index), hostId: "studio",
                          facets: index == 0 ? ["vapor.native_session": .object([
                              "provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")
                          ])] : [:])
    }

    private static func readerReplies(_ task: TaskRecord, linked: Bool, firstCaption: String?) throws -> [SessionSummary] {
        let features = DaemonFeatures(version: "fixture",
            features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let trail = try XCTUnwrap(request.tasks.first?.trailID)
        let session = try XCTUnwrap(task.sessionId)
        // Each linked check ends with its own result paragraph. Both readers
        // need 360 points of travel even when the chapter uses smaller type.
        let chapter = (1...8).map { step in
            let address = "https://example.invalid/build/\(step)"
            let link = step == 1 ? firstCaption.map { "[\($0)](\(address))" } ?? address : address
            return """
            Checked build \(step) against the previous release on the test phone.
            Opened \(link) and verified both controls.
            Recorded each difference and checked the saved record after the device came back online.

            Saved a screenshot.
            """
        }.joined(separator: "\n\n")
        return try (100...131).map { turn in
            let text = linked ? "Passed step \(turn). https://example.invalid/status" : "The package passed step \(turn)."
            let row: [String: Any] = [
                "task_id": task.id, "session_id": session, "trail_session_id": trail, "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 99, "summary": chapter],
                "latest_turn": ["turn": 99, "exchange_id": "e99", "summary": "Completed."], "pending_from": 100,
                "reply_excerpt": ["turn": turn, "exchange_id": "e\(turn)", "summary": text]
            ]
            let data = try JSONSerialization.data(withJSONObject: ["host_id": request.hostID, "sessions": [row]])
            return try XCTUnwrap(request.read(data).first)
        }
    }
}
