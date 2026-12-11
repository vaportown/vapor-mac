// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT
import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionTableSelectionTests: XCTestCase {
    private let now: UInt64 = 1_765_600_000
    private let taskID = "0242fd0c-c5ff-4daf-bbb1-0b1c774c967d:local/path"

    private func task(id: String? = nil, wrapper: String? = "wrapper:terminal/17", name: String = "A🪶読B",
                      project: String = "Hidden project") -> TaskRecord {
        .init(id: id ?? taskID, prompt: "private prompt marker", title: name, provider: .codex,
              cwd: "/private/path", project: project, rexSession: "private pane", sessionId: wrapper,
              state: .working, headline: "private summary marker", createdAtSecs: now - 100, updatedAtSecs: now)
    }

    private func host(_ id: String) -> HostSummary {
        .init(hostId: id, name: id, online: true, lastSeenSecs: now, projectCount: 1, activeTasks: 1)
    }

    private func fixture(_ folder: URL) -> PoolStore {
        let store = PoolStore(session: URLSession(configuration: .ephemeral),
            environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                          "VAPOR_MAC_LOG_PATH": folder.appendingPathComponent("log").path,
                          "VAPOR_MAC_STATE_PATH": folder.appendingPathComponent("state").path],
            connectionModeOverride: .local(.defaultLocal), locateRex: { nil },
            marksURL: folder.appendingPathComponent("marks"), pendingDispatchesURL: folder.appendingPathComponent("dispatch"),
            relaunchDraftURL: folder.appendingPathComponent("relaunch"), currentDraftURL: folder.appendingPathComponent("draft"))
        store.nowSecs = now
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.sessionsLoaded = true
        store.state.hosts = [host("north")]
        store.daemonFeatures = .init(version: "test", features: [], host: "north")
        store.state.tasks = [task()]
        return store
    }

    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testReopenRequiresCurrentHostExactWrapperVisibleRowsAndBoundedTable() throws {
        let store = fixture(try temporary()), model = MainWindowModel(defaults: nil)
        model.saveSessionTableLayout(.init(showsProject: false))
        func input() throws -> SessionTableSelectionInput { try XCTUnwrap(SessionTableSelectionInput(store: store, model: model)) }
        func reopened(_ data: Data) throws -> String? {
            let input = try input()
            return SessionTableSelectionSource(input)?.resolve(.saved(data), in: input)?.text
        }
        let original = try input(), row = try XCTUnwrap(original.rows.first)
        XCTAssertEqual(row.project, "")
        let source = try XCTUnwrap(SessionTableSelectionSource(original))
        let witness = try XCTUnwrap(row.selectionIdentity)
        let cell = try XCTUnwrap(source.resolve(.cell(row.id, witness, "session-name", row.name), in: original))
        let wire = try XCTUnwrap(source.projection.capture(ref: cell.ref, columnID: cell.columnID, scalarRange: 1..<3)?.receipt)
        let serialized = String(decoding: wire, as: UTF8.self)
        for excluded in [taskID, "north", "wrapper:terminal", "Hidden project", "private prompt", "private summary", "/private/path"] {
            XCTAssertFalse(serialized.contains(excluded))
        }
        XCTAssertNil(source.resolve(.cell(row.id, witness, "session-project", "Hidden project"), in: original))
        XCTAssertEqual(try reopened(wire), "🪶読")
        store.state.tasks = [task(wrapper: "different")]
        XCTAssertNil(try reopened(wire))
        store.state.tasks = [task()]
        model.filter = "no such title or project"
        XCTAssertNil(try reopened(wire))
        model.filter = ""
        store.state.hosts = [host("south")]
        XCTAssertNil(SessionTableSelectionInput(store: store, model: model))
        store.daemonFeatures = .init(version: "test", features: [], host: "south")
        XCTAssertNil(try reopened(wire))
        store.state.hosts = [host("north")]
        store.daemonFeatures = .init(version: "test", features: [], host: "north")
        store.sessionsLoaded = false
        XCTAssertNil(SessionTableSelectionInput(store: store, model: model))
        store.sessionsLoaded = true
        XCTAssertNil(try reopened(wire))
        store.state.tasks = [task(id: "café"), task(id: "cafe\u{301}")]
        XCTAssertNil(SessionTableSelectionInput(store: store, model: model))
        store.state.tasks = (0..<257).map { task(id: "row-\($0)") }
        XCTAssertGreaterThan(try XCTUnwrap(SessionTableRow.visible(in: store, model: model)).count, 256)
        XCTAssertNil(SessionTableSelectionInput(store: store, model: model))
        store.state.tasks = [task(wrapper: nil)]
        let unknown = try input(), missing = try XCTUnwrap(unknown.rows.first)
        XCTAssertNil(SessionTableSelectionSource(unknown)?.resolve(.cell(missing.id, try XCTUnwrap(missing.selectionIdentity),
                                                                         "session-name", missing.name), in: unknown))
        let preview = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: [task()])
        preview.state.hosts = [host("north")]
        preview.daemonFeatures = .init(version: "test", features: [], host: "north")
        XCTAssertNil(SessionTableSelectionInput(store: preview, model: model))
        model.savedTableSelection = wire
        let instance = model.sessionTableInstance
        model.forgetWindowTableSelections()
        XCTAssertNil(model.savedTableSelection)
        XCTAssertNotEqual(instance, model.sessionTableInstance)
    }

    func testRemovedAndReinsertedIdenticalTaskStartsANewSourceObservation() throws {
        let store = fixture(try temporary()), model = MainWindowModel(defaults: nil)
        let input = try XCTUnwrap(SessionTableSelectionInput(store: store, model: model))
        let source = try XCTUnwrap(SessionTableSelectionSource(input)), row = try XCTUnwrap(input.rows.first)
        let old = try XCTUnwrap(source.resolve(.cell(row.id, try XCTUnwrap(row.selectionIdentity), "session-name", row.name), in: input))
        let original = task()
        for (index, event) in [PoolEvent.taskRemoved(taskId: original.id), .taskUpdated(original)].enumerated() {
            let frame: [String: Any] = ["kind": "event", "sequence": index + 1,
                "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))]
            store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: JSONSerialization.data(withJSONObject: frame)))
        }
        let next = try XCTUnwrap(SessionTableSelectionInput(store: store, model: model))
        XCTAssertNotEqual(next.observation, input.observation)
        XCTAssertNil(SessionTableSelectionSource(next)?.resolve(.saved(old.receipt), in: next))
    }

    func testRapidInspectionReplacementsRunOnePreparationAndSkipCancelledRequests() async throws {
        final class Work: @unchecked Sendable {
            let lock = NSLock()
            let release = DispatchSemaphore(value: 0)
            var calls = 0, active = 0, peak = 0
            func enter() -> Int { lock.withLock { calls += 1; active += 1; peak = max(active, peak); return calls } }
            func leave() { lock.withLock { active -= 1 } }
            func counts() -> (Int, Int) { lock.withLock { (calls, peak) } }
        }
        let store = fixture(try temporary()), model = MainWindowModel(defaults: nil)
        let input = try XCTUnwrap(SessionTableSelectionInput(store: store, model: model))
        let work = Work()
        let preparer = SessionTableSelectionPreparer { value in
            let position = work.enter()
            defer { work.leave() }
            if position == 1 { _ = work.release.wait(timeout: .now() + 4) }
            return SessionTableSelectionSource(value)
        }
        let first = Task { await preparer.prepare(input) }
        for _ in 0..<200 {
            if work.counts().0 > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(work.counts().0, 1)
        first.cancel()
        let replaced = (0..<32).map { _ in Task { await preparer.prepare(input) } }
        for task in replaced { task.cancel() }
        let last = Task { await preparer.prepare(input) }
        work.release.signal()
        let firstResult = await first.value
        XCTAssertNil(firstResult)
        for removed in replaced { let result = await removed.value; XCTAssertNil(result) }
        let lastResult = await last.value
        XCTAssertNotNil(lastResult)
        XCTAssertEqual(work.counts().0, 2)
        XCTAssertEqual(work.counts().1, 1)
    }

    func testNativeCellSelectPassageSaveCloseAndReopenAtTheCurrentSource() async throws {
        let store = fixture(try temporary()), model = MainWindowModel(defaults: nil)
        let table = SessionTableView(store: store, model: model, close: {})
        let host = NSHostingView(rootView: table.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: 720, height: 550),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = .init(origin: .zero, size: window.contentLayoutRect.size)

        func accessibilityNode(_ id: String) -> NSObject? {
            var seen = Set<ObjectIdentifier>()
            func visit(_ item: NSObject) -> NSObject? {
                guard seen.count < 512, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
                if (item as AnyObject).accessibilityIdentifier?() == id { return item }
                for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                    let selector = NSSelectorFromString(name)
                    guard item.responds(to: selector), let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                    for case let child as NSObject in children { if let result = visit(child) { return result } }
                }
                return nil
            }
            return visit(host)
        }
        func press(_ id: String) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let node = accessibilityNode("vapor.sessionTable." + id) {
                    XCTAssertEqual((node as AnyObject).accessibilityPerformPress?(), true)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("Missing action " + id)
        }
        func textView(_ root: NSView) -> NSTextView? {
            if let view = root as? NSTextView, view.accessibilityLabel() == "Selected session text" { return view }
            return root.subviews.lazy.compactMap { textView($0) }.first
        }
        func reader() async throws -> NSTextView {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let text = textView(host) { return text }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try XCTUnwrap(textView(host))
        }
        store.state.tasks = [task(name: "Review\nthis\ttitle")]
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if accessibilityNode("vapor.sessionTable.cell.session-status") != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(accessibilityNode("vapor.sessionTable.cell.session-name"))
        XCTAssertNotNil(accessibilityNode("vapor.sessionTable.cell.session-status"))
        store.state.tasks = [task()]
        try await press("cell.session-name")
        let full = try await reader()
        XCTAssertEqual(full.string, "A🪶読B")
        full.setSelectedRange(NSRange(location: 1, length: 3))
        try await Task.sleep(for: .milliseconds(20))
        try await press("saveSelection")
        let saved = try XCTUnwrap(model.savedTableSelection)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let quote = try XCTUnwrap(object["quote"] as? [String: Any])
        XCTAssertEqual(quote["exact"] as? String, "🪶読")
        XCTAssertEqual(quote["start"] as? Int, 1)
        XCTAssertEqual(quote["end"] as? Int, 3)
        try await press("reopen")
        let reopened = try await reader()
        XCTAssertEqual(reopened.string, "🪶読")
        store.state.tasks = []
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if textView(host) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(textView(host))
        XCTAssertNil(accessibilityNode("vapor.sessionTable.saveSelection"))
        store.state.tasks = [task()]
        // An open, withdrawn inspector cannot revive itself when the visible values return.
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(textView(host))
        try await press("forgetSelection")
        XCTAssertNil(model.savedTableSelection)
        XCTAssertNil(SessionTableInspector.scalars(NSRange(location: 2, length: 1), in: "A🪶読B"))
    }
}
