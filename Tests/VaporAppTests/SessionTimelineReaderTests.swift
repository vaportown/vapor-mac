// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor final class SessionTimelineReaderTests: XCTestCase {
    @Observable fileprivate final class Clock {
        var revision: UInt64 = 1
    }

    private struct Reader: View {
        let clock: Clock
        let panel: SessionChapterPanel

        var body: some View {
            var live = panel
            live.check = .init(revision: clock.revision, eligible: true)
            return live
        }
    }

    // spec[verify session.timeline.one-across-harnesses] spec[verify session.live.revocation]
    func testReadAcrossHarnessesAndWithdrawEarlierChapters() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("VaporMacCoreTests/Fixtures/SessionChapters/session-timeline-v1.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var task = TaskRecord(id: "task", prompt: "Check the sample", title: "", provider: .codex,
                              cwd: "", project: "", rexSession: "", sessionId: "wrapper", state: .working,
                              headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: "desk")
        task.facets["vapor.native_session"] = .object([
            "provider": .string("codex"), "id": .string("22222222-2222-2222-2222-222222222222")
        ])
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-session-timeline-v1"], host: "desk")
        let request = try XCTUnwrap(SessionChapterRequest(task: task, features: features, local: true))
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        for width in [320, 560] {
            let size = CGSize(width: width, height: 500)
            var count = 0
            let clock = Clock()
            let view = SessionChapterPanel(request: request, updatedAt: 1, summary: nil) { query in
                count += 1
                let expected = try XCTUnwrap(fixture[(2...4).contains(count) ? "expand_query" : "query"] as? NSDictionary)
                XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(query)) as? NSDictionary, expected)
                if count == 2 {
                    return try query.read(Data(#"{"state":"unavailable","reason":"reader_busy"}"#.utf8))
                }
                let key = count == 3 ? "expanded" : count == 4 ? "withdrawn" : "reply"
                var page = try XCTUnwrap(fixture[key] as? [String: Any])
                if count == 5 { page["earlier"] = [] }
                return try query.read(JSONSerialization.data(withJSONObject: page))
            }
            let panel = Reader(clock: clock, panel: view)
            .padding(12)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
            func url(_ label: String) -> URL {
                folder?.appendingPathComponent("timeline-\(label)-\(width).png") ?? scratch
            }
            try SnapshotRenderer.renderPNG(view: panel, to: url("resume"), size: size) { host in
                XCTAssertEqual(host.window?.isVisible, false)
                let id = "vapor.chapter.earlier.claude:82ad9c90e8efc1122ff0194a.1"
                @MainActor func visible(_ label: String) throws {
                    _ = try SnapshotRenderer.element(in: host, text: label, timeout: .seconds(4))
                }
                try visible("Restored both lines.")
                let history = try SnapshotRenderer.element(in: host, id: "vapor.chapter.previous", enabled: true)
                try SnapshotRenderer.rejectChapterText(["Two lines were missing.", "Checked the sample."], in: host)
                XCTAssertEqual(history.accessibilityPerformPress?(), true)
                try visible("Claude")
                try visible("Two lines were missing.")
                try SnapshotRenderer.rejectChapterText(["Checked the sample."], in: host)
                try SnapshotRenderer.writePNG(host, to: url("overview"), size: size)
                let previous = try SnapshotRenderer.element(in: host, id: id, enabled: true)
                XCTAssertEqual(previous.accessibilityPerformPress?(), true)
                try visible("Earlier chapters are catching up.")
                try SnapshotRenderer.rejectChapterText(["Two lines were missing.", "Checked the sample."], in: host)
                let wait = try SnapshotRenderer.element(in: host, text: "Retry chapter history", enabled: true)
                try SnapshotRenderer.writePNG(host, to: url("busy"), size: size)
                XCTAssertEqual(count, 2)
                XCTAssertEqual(wait.accessibilityPerformPress?(), true)
                try visible("Checked the sample.")
                try visible("Found two missing lines.")
                try visible("Restored both lines.")
                try SnapshotRenderer.writePNG(host, to: url("earlier"), size: size)
                clock.revision += 1
                let retry = try SnapshotRenderer.element(in: host, text: "Retry chapter history", enabled: true)
                try SnapshotRenderer.rejectChapterText(["Restored both lines.", "Two lines were missing.", "Found two missing lines."], in: host)
                XCTAssertEqual(count, 4)
                try SnapshotRenderer.writePNG(host, to: url("withdrawn"), size: size)
                if width == 320 {
                    XCTAssertEqual(retry.accessibilityPerformPress?(), true)
                } else {
                    clock.revision += 1
                }
                try visible("Restored both lines.")
                try SnapshotRenderer.rejectChapterText(["Claude", "Two lines were missing.", "Found two missing lines."], in: host)
                XCTAssertEqual(count, 5)
            }
        }
    }
}
#endif
