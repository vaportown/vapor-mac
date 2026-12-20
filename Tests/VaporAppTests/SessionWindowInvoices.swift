// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

// The terminal and Mac both use vapor-spec 20404009, fixtures/session-grid/windows.json.
// The installed app has no fixture loader. Only prior events reach the grid.
private struct InvoiceExample: Decodable {
    struct Event: Decodable {
        let minute: Int
        let id: String
        let action: String
        let text: String

        init(from decoder: Decoder) throws {
            var parts = try decoder.unkeyedContainer()
            minute = try parts.decode(Int.self)
            id = try parts.decode(String.self)
            action = try parts.decode(String.self)
            text = parts.isAtEnd ? "" : try parts.decode(String.self)
            guard parts.isAtEnd else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    struct Snapshot: Decodable {
        let minute: Int
        let active: [String]
        let recent: [String]
        let archive: [String]
        let questions: [String: String]?
        let open: [String]
    }

    let events: [Event]
    let snapshots: [Snapshot]

    private struct Row {
        let start: Event
        var updated: Int
        var state: TaskState = .working
        var result = ""
        var question: TaskAttention?

        func task() -> TaskRecord {
            TaskRecord(id: start.id, prompt: start.text, title: start.text, provider: .codex,
                       cwd: "/work/example", project: start.id == "sound" ? "Studio" : "Invoices",
                       rexSession: "demo", rexBlock: "pane-" + start.id,
                       accountId: "codex:team", sessionId: "wrapper-" + start.id, pid: 41,
                       state: state, headline: result, createdAtSecs: clock(start.minute),
                       updatedAtSecs: clock(updated), hostId: "demo", model: "gpt-5.2-codex", attention: question)
        }
    }

    static func clock(_ minute: Int) -> UInt64 { UInt64(1_799_222_400 + minute * 60) }

    static func tasks(_ events: ArraySlice<Event>) throws -> [TaskRecord] {
        var rows: [String: Row] = [:]
        var order: [String] = []
        for e in events {
            if e.action == "opened" {
                rows[e.id] = Row(start: e, updated: e.minute)
                order.append(e.id)
                continue
            }
            guard var row = rows[e.id] else { throw CocoaError(.fileReadCorruptFile) }
            switch e.action {
            case "working":
                row.state = .working
                row.question = nil
            case "request":
                row.question = TaskAttention(kind: .question, message: e.text, sinceSecs: clock(e.minute))
            case "finished":
                row.state = .idle
                row.result = e.text
            case "ended": row.state = .exited
            case "closed-in-rex":
                rows.removeValue(forKey: e.id)
                continue
            // A pending close is not a removal. Apply personal marks separately.
            case "close-unconfirmed", "archived", "unarchived": continue
            default: throw CocoaError(.fileReadCorruptFile)
            }
            row.updated = e.minute
            rows[e.id] = row
        }
        return order.compactMap { rows[$0]?.task() }
    }
}

extension SessionWindowReplayTests {
    // spec[verify ui.terminal.parity] spec[verify session.grid.compare]
    // spec[verify session.grid.pin] spec[verify session.archive.reversible+2]
    func testFindTheInvoiceAgainWithTheSameDraftAndAnUnconfirmedClose() throws {
        let env = ProcessInfo.processInfo.environment
        guard let fixtures = env["VAPOR_WINDOW_FIXTURES"], let path = env["VLINT_WALK_DIR"],
              FileManager.default.fileExists(atPath: fixtures + "/updated.json") else {
            throw XCTSkip("Run the synthetic session-work-windows journey.")
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/fixtures/session-windows.json")
        let example = try JSONDecoder().decode(InvoiceExample.self, from: Data(contentsOf: url))
        XCTAssertEqual(example.snapshots.map(\.minute), [0, 15, 45, 60, 75])
        _ = NSApplication.shared
        VaporFonts.register()
        let inputs = SessionInputs { arguments, data, _ in
            guard arguments == ["sessions", "input", "read", "--stdin"] else {
                XCTFail("The draft must stay unsent.")
                throw CocoaError(.fileReadNoPermission)
            }
            let target: [String: Any] = [
                "subject": try JSONSerialization.jsonObject(with: data),
                "instance": String(repeating: "a", count: 32),
                "generation": String(repeating: "b", count: 32)
            ]
            return try JSONSerialization.data(withJSONObject: ["target": target, "idle": true, "prompt_revision": 7])
        }
        let store = SnapshotRenderer.makeStore(nowSecs: InvoiceExample.clock(0), tasks: [], sessionInputs: inputs)
        XCTAssertFalse(store.allowConnections)
        let draft = "Use full precision"
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let features = DaemonFeatures(version: nil, features: [SessionApprovalMount.feature], host: "demo")
        var model: MainWindowModel!
        let view = SnapshotRenderer.makeMainWindow(store: store) { current, _ in
            model = current
            current.chooseOrder(.latest)
        }
        .environment(\.accessibilityEnabled, true)
        .transaction { $0.disablesAnimations = true }
        let wide = CGSize(width: 1_180, height: 780)
        let compact = CGSize(width: 460, height: 780)
        var archivedResult: String?
        @MainActor func editor(_ task: TaskRecord) throws -> SessionInput {
            let mount = try XCTUnwrap(SessionApprovalMount.selected(task: task, features: features, managed: true,
                                                                    currentTasks: store.state.tasks))
            return store.sessionInputs.editor(mount)
        }
        @MainActor func capture(_ minute: Int, size: CGSize, showing id: String) throws {
            let file = output.appendingPathComponent("invoice-\(minute).png")
            try SnapshotRenderer.renderPNG(view: view, to: file, size: size) { host in
                XCTAssertFalse(host.window?.isVisible ?? true)
                XCTAssertEqual(model.panelTask(store)?.id, id)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.panel")
            }
        }

        // The disconnected grid cannot grant input. Show the same editor and
        // detail document in the shipping conversation with a local read fixture.
        @MainActor func captureReply(_ task: TaskRecord, name: String, width: CGFloat, checkDetails: Bool = false) throws {
            let currentEditor = try editor(task)
            XCTAssertTrue(task.acceptsSessionInput)
            let detail = SessionDetailView(task: task, store: store, model: model)
            let reading = VaporReadingPosition()
            let conversation = SessionConversation {
                detail.document(reading)
            } footer: {
                VaporHairline(subtle: true)
                SessionInputControl(editor: currentEditor, boundedFeedback: true, accepting: task.acceptsSessionInput,
                                    visible: true, state: task.state,
                                    current: { model.panelTask(store)?.hostIdentity == task.hostIdentity })
                    .padding(12)
            }
            .background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .environment(\.accessibilityEnabled, true)
            let file = output.appendingPathComponent(name)
            try SnapshotRenderer.renderPNG(view: conversation, to: file, size: CGSize(width: width, height: 480)) { host in
                XCTAssertFalse(host.window?.isVisible ?? true)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.session.input.send", text: "Reply", enabled: true)
                // Status, chapter and turn describe the same result here.
                // Keep the turn, its generator mark and the editor.
                let prompt = try SnapshotRenderer.element(in: host, id: "vapor.main.detail.copyPrompt", enabled: true)
                let message = try SnapshotRenderer.element(in: host, text: task.prompt)
                let answer = try SnapshotRenderer.element(in: host, text: "Latest turn 3")
                let details = try SnapshotRenderer.element(in: host, id: "vapor.session.details", enabled: true)
                let promptFrame = try XCTUnwrap(prompt.accessibilityFrame?())
                let messageFrame = try XCTUnwrap(message.accessibilityFrame?())
                XCTAssertGreaterThanOrEqual(promptFrame.minX, messageFrame.maxX)
                XCTAssertLessThan(promptFrame.minY, messageFrame.maxY)
                XCTAssertGreaterThan(promptFrame.maxY, messageFrame.minY)
                let answerFrame = try XCTUnwrap(answer.accessibilityFrame?())
                let detailsFrame = try XCTUnwrap(details.accessibilityFrame?())
                XCTAssertGreaterThanOrEqual(promptFrame.minY, answerFrame.maxY)
                XCTAssertGreaterThanOrEqual(answerFrame.minY, detailsFrame.maxY)
                let words = SnapshotRenderer.chapterText(in: host)
                let copies = words.filter { $0.contains("The totals match in yen too.") }
                XCTAssertEqual(copies.count, 1, "\(copies)")
                for title in ["Original", "Show original prompt", "Continue on iPhone", "Open browser", "Manage iPhone access…", "Keep as Mission…"] {
                    XCTAssertFalse(words.contains(title))
                }
                let field = try XCTUnwrap(SnapshotRenderer.visibleReply(in: host, placeholder: "Reply to this session"))
                XCTAssertEqual(field.string, draft)
                let frame = field.convert(field.bounds, to: host)
                XCTAssertTrue(host.bounds.contains(frame))
                XCTAssertTrue(host.isFlipped ? frame.midY > host.bounds.midY : frame.midY < host.bounds.midY)
                if checkDetails {
                    XCTAssertEqual(details.accessibilityPerformPress?(), true)
                    _ = try SnapshotRenderer.element(in: host, text: "Invoices")
                    let again = try XCTUnwrap(SnapshotRenderer.visibleReply(in: host, placeholder: "Reply to this session"))
                    XCTAssertTrue(field === again)
                    XCTAssertEqual(again.string, draft)
                    XCTAssertEqual(again.convert(again.bounds, to: host), frame)
                }
            }
        }

        for expected in example.snapshots {
            let minute = expected.minute
            let events = example.events.prefix { $0.minute <= minute }
            let tasks = try InvoiceExample.tasks(events)
            store.nowSecs = InvoiceExample.clock(minute)
            if minute == 75 {
                // A restore must use the existing result without a new feed or
                // another summary. Only the personal mark changed at minute 72.
                XCTAssertEqual(tasks.map(\.id), store.state.tasks.map(\.id))
                XCTAssertEqual(tasks.map(\.updatedAtSecs), store.state.tasks.map(\.updatedAtSecs))
            } else {
                store.state.tasks = tasks
                store.sessionInputs.retainActive(in: store.state)
                var summaries: [String: (title: String, chapter: String, latest: String)] = [:]
                for task in tasks where !task.headline.isEmpty {
                    summaries[task.id] = (task.title, task.headline, task.headline)
                }
                SnapshotRenderer.installChapterExamples(in: store, examples: summaries)
            }
            store.sessionInputs.retainActive(in: store.state)
            let spreadsheet = try XCTUnwrap(store.state.tasks.first { $0.id == "csv" })
            switch minute {
            case 0:
                model.filter = "spreadsheet"
                XCTAssertEqual(model.layout(store).sessions.map(\.id), ["csv"])
                model.filter = ""
                model.togglePin(spreadsheet, store: store)
                model.select(spreadsheet.hostIdentity, store: store)
                try editor(spreadsheet).draft = draft
            case 15:
                model.filter = "printing"
                let matches = model.layout(store).sessions
                XCTAssertEqual(matches.map(\.id), ["pdf"])
                let printJob = try XCTUnwrap(matches.first)
                model.select(printJob.hostIdentity, store: store)
                model.filter = ""
                XCTAssertEqual(try editor(printJob).draft, "")
                XCTAssertEqual(model.layout(store).sessions.first?.id, "pdf")
            case 45:
                XCTAssertTrue(model.layout(store).sessions.contains { $0.id == "pdf" })
                model.select(spreadsheet.hostIdentity, store: store, pushCompactDetail: true)
            case 60:
                let ended = try XCTUnwrap(model.layout(store).recent.first { $0.id == "sound" })
                XCTAssertEqual(ended.state, .exited)
                archivedResult = try XCTUnwrap(store.display(ended).latestTurn)
                // Replay the received mark. SessionGridAppTests exercises host confirmation.
                store.marks.archive(ended)
                model.select(spreadsheet.hostIdentity, store: store)
            case 75:
                let restored = try XCTUnwrap(store.state.tasks.first { $0.id == "sound" })
                model.unarchive(restored, store: store)
                XCTAssertEqual(store.display(restored).latestTurn, try XCTUnwrap(archivedResult))
                model.select(restored.hostIdentity, store: store)
                XCTAssertEqual(model.panelTask(store)?.state, .exited)
            default: XCTFail("Unexpected minute \(minute)")
            }

            let layout = model.layout(store)
            XCTAssertEqual(layout.pinned.map(\.id), ["csv"])
            XCTAssertEqual((layout.pinned + layout.sessions).map(\.id).sorted(), expected.active.sorted())
            XCTAssertEqual(layout.recent.map(\.id).sorted(), expected.recent.sorted())
            XCTAssertEqual(store.state.tasks.filter { store.marks.isArchived($0) }.map(\.id).sorted(), expected.archive.sorted())
            let questions = store.state.tasks.reduce(into: [String: String]()) { result, task in
                if let attention = task.attention { result[task.id] = attention.message }
            }
            XCTAssertEqual(questions, expected.questions ?? [:])
            let selected = try XCTUnwrap(model.panelTask(store))
            XCTAssertEqual([selected.id, try XCTUnwrap(store.display(selected).latestTurn)], expected.open)
            XCTAssertEqual(try editor(spreadsheet).draft, draft)
            if minute == 60 {
                model.request(.archive, store: store)
                let archived = try XCTUnwrap(model.layout(store).archived.first)
                XCTAssertEqual(archived.id, "sound")
                XCTAssertEqual(store.display(archived).latestTurn, try XCTUnwrap(archivedResult))
                model.select(archived.hostIdentity, store: store)
                try capture(minute, size: wide, showing: archived.id)
                model.request(.archive, store: store)
            } else {
                try capture(minute, size: minute == 45 ? compact : wide, showing: selected.id)
                if minute == 45 {
                    try captureReply(selected, name: "invoice-reply.png", width: 360)
                    try captureReply(selected, name: "invoice-narrow.png", width: 320)
                    try captureReply(selected, name: "invoice-details.png", width: 560, checkDetails: true)
                }
            }
        }
    }
}
#endif
