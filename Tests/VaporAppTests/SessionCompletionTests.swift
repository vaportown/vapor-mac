// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

@MainActor
private final class CompletionDelivery: SessionNotificationDelivering {
    var posted: [NotificationIntent] = []
    var onPost: (() -> Void)?
    func post(_ intent: NotificationIntent) { posted.append(intent); onPost?() }
    func withdraw(_ identifiers: [String]) {}
    func readIdentifiers(_ receive: @escaping @MainActor (Set<String>) -> Void) { receive([]) }
}

@MainActor
final class SessionCompletionTests: XCTestCase {
    private let scope = CompletionScope(host: "host", task: "row", wrapper: "pane")
    private let trail = "codex:" + String(repeating: "a", count: 24)
    private let turn = "e_" + String(repeating: "b", count: 24)
    private let delivery = CompletionDelivery()

    private func ready(_ time: UInt64, id: String? = nil) -> CompletionSnapshot {
        .init(trail: trail, latest: .init(id: id ?? turn, time: time))
    }

    func testReceiptRejectsTextWrongIdentitiesAndMissingSuccessState() throws {
        let data: [String: Any] = ["state":"ready","host_id":"host","task_id":"row","session_id":"pane",
                                   "trail_session_id":trail,"latest_completed":NSNull()]
        let parse = { (row: [String: Any]) in try self.scope.receipt(from: JSONSerialization.data(withJSONObject: row)) }
        XCTAssertEqual(try parse(data), .init(trail: trail, latest: nil))
        XCTAssertNil(try parse(["state":"unavailable","reason":"withheld"]))
        XCTAssertThrowsError(try parse(data.filter { $0.key != "latest_completed" }))
        for update: [String: Any] in [["session_id":"another"],["task_id":"other"],["host_id":"remote"],["trail_session_id":"readable text"],
                                       ["summary":"sensitive"],["latest_completed":["exchange_id":turn,"ended_at_ms":false]],
                                       ["latest_completed":["exchange_id":turn,"ended_at_ms":0]],
                                       ["latest_completed":["exchange_id":turn,"ended_at_ms":2,"title":"private"]]] {
            XCTAssertThrowsError(try parse(data.merging(update, uniquingKeysWith: { _, new in new })))
        }
        XCTAssertEqual(try parse(data.merging(["latest_completed":["exchange_id":turn,"ended_at_ms":15]], uniquingKeysWith: { _, n in n })), ready(15))
    }

    func testConsentSurvivesRestartAndAdvancesBeforeDelivery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("consent")
        let opt = SessionCompletionAlerts(file: file)
        XCTAssertFalse(opt.tracking)
        let token = opt.start(scope)
        opt.arm(scope, token: token, baseline: ready(9), now: 10)
        XCTAssertNil(opt.observe(ready(11), for: scope, generation: token, now: 11, after: 10, muted: false))
        let second = ready(12, id: "e_" + String(repeating: "1", count: 24))
        let alert = try XCTUnwrap(opt.observe(second, for: scope, generation: token, now: 12, after: 10, muted: false))
        XCTAssertFalse(alert.body.contains(turn))
        let reopened = SessionCompletionAlerts(file: file)
        XCTAssertTrue(reopened.enabled(scope))
        XCTAssertNil(reopened.observe(second, for: scope, generation: token, now: 13, after: 10, muted: false))
        XCTAssertNil(reopened.observe(ready(14), for: scope, generation: token, now: 13, after: 10, muted: false))
        XCTAssertNil(reopened.observe(ready(14), for: scope, generation: token, now: 14, after: 10, muted: true))
        XCTAssertNil(reopened.observe(ready(14), for: scope, generation: token, now: 14, after: 10, muted: false))
        let otherSource = CompletionSnapshot(trail: "claude:" + String(repeating: "d", count: 24), latest: .init(id: turn, time: 20))
        XCTAssertNil(reopened.observe(otherSource, for: scope, generation: token, now: 20, after: 10, muted: false))
        XCTAssertFalse(reopened.enabled(scope))
        XCTAssertFalse(SessionCompletionAlerts(file: file).tracking)
    }

    private func row(_ state: TaskState = .working, wrapper: String = "pane", updated: UInt64 = 1) -> TaskRecord {
        .init(id: "row", prompt: "private fixture", title: "private title", provider: .codex, cwd: "/fixture",
              project: "", rexSession: "private name", sessionId: wrapper, state: state, headline: "private content",
              createdAtSecs: 1, updatedAtSecs: updated)
    }

    private func store() -> PoolStore {
        let suite = "vapor.tests.turn-alerts." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString], allowConnections: false,
                              notificationDefaults: defaults, notificationDelivery: delivery)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.tasks = [row()]
        store.sessionsLoaded = true
        store.daemonFeatures = DaemonFeatures(version: nil, features: ["history-turn-completion-v1"], host: "host")
        return store
    }

    func testRealStoreEntryRechecksTheVerifiedTurnWhilePaneRemainsOpen() async throws {
        let store = store()
        var now: UInt64 = 100
        var report = CompletionSnapshot(trail: trail, latest: nil)
        var observed = 0
        store.completionMonitor.now = { now }
        store.completionMonitor.readOverride = { _ in observed += 1; return report }
        let selection = try XCTUnwrap(store.completionScope(for: row()))
        XCTAssertEqual(selection, scope)
        XCTAssertEqual(observed, 0)
        await store.toggleCompletion(selection)
        XCTAssertTrue(store.completionAlerts.enabled(scope))
        // A session becoming idle is only a hint. An explicit later receipt can
        // arrive without any further session-state change.
        store.state.tasks = [row(.idle, updated: 2)]
        for _ in 0..<12 { await Task.yield() }
        XCTAssertTrue(delivery.posted.isEmpty)
        now = 102
        report = ready(101)
        // Move the delayed retry forward as if the quiet-session clock fired.
        let success = expectation(description: "one native completion banner")
        delivery.onPost = { success.fulfill() }
        store.completionMonitor.queue.removeAll()
        store.checkQuietCompletions()
        for _ in 0..<12 { await Task.yield() }
        await fulfillment(of: [success], timeout: 3)
        XCTAssertEqual(delivery.posted.count, 1)
        XCTAssertEqual(delivery.posted.first?.category, "turn_completed")
        store.state.tasks = [row(.exited, updated: 3)]
        XCTAssertNil(store.completionMonitor.fallback)
        XCTAssertNotNil(store.completionMonitor.queue[selection])
        await store.toggleCompletion(selection)
        XCTAssertFalse(store.completionAlerts.tracking)
        XCTAssertNil(store.completionMonitor.fallback)
        XCTAssertNil(store.completionScope(for: row(wrapper: "other")))
        store.daemonFeatures = DaemonFeatures(version: nil, features: [], host: "host")
        XCTAssertNil(store.completionScope(for: row()))
    }

    func testOfflinePreviewCannotArmEvenWithSyntheticHostCapabilities() async {
        let preview = store()
        XCTAssertNil(preview.completionScope(for: row()))
        await preview.toggleCompletion(scope)
        XCTAssertFalse(preview.completionAlerts.tracking)
        XCTAssertNil(preview.completionMonitor.fallback)
    }

    func testLedgerLimitsPreserveSavedSettingsAndTheirReadableVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("settings")
        let ledger = SessionCompletionAlerts(file: file, maximumWatches: 1)
        ledger.arm(scope, token: ledger.start(scope), baseline: ready(5), now: 6)
        let before = try Data(contentsOf: file)
        let other = CompletionScope(host: "host", task: "second", wrapper: "other")
        ledger.arm(other, token: ledger.start(other), baseline: ready(5), now: 6)
        XCTAssertFalse(ledger.enabled(other))
        XCTAssertTrue(ledger.writeFailed)
        let limited = SessionCompletionAlerts(file: file, maximumBytes: before.count)
        limited.arm(other, token: limited.start(other), baseline: ready(5), now: 6)
        XCTAssertFalse(limited.enabled(other))
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertTrue(SessionCompletionAlerts(file: file).enabled(scope))
        let future = Data(#"{"version":99,"watches":[]}"#.utf8)
        try future.write(to: file)
        let unknown = SessionCompletionAlerts(file: file)
        unknown.arm(scope, token: unknown.start(scope), baseline: ready(5), now: 6)
        XCTAssertFalse(unknown.enabled(scope))
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

    func testBellInSessionHeaderArmsAndDisarmsThroughAccessibility() throws {
        let store = store()
        store.completionMonitor.readOverride = { _ in .init(trail: self.trail, latest: nil) }
        let frame = NSRect(x: 0, y: 0, width: 600, height: 80)
        let header = SessionHeaderView(task: row(), store: store, model: MainWindowModel(defaults: nil), overlayCoordinator: VaporOverlayCoordinator())
        let hosting = NSHostingView(rootView: header.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        hosting.frame = frame
        window.contentView = hosting
        func settle() {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            hosting.layoutSubtreeIfNeeded()
        }
        func bell(in element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == "vapor.panel.completion-bell" { return element }
            for child in element.accessibilityChildrenInNavigationOrder?() ?? element.accessibilityChildren?() ?? [] {
                if let result = bell(in: child as AnyObject) { return result }
            }
            return nil
        }
        settle()
        let button = try XCTUnwrap(bell(in: hosting))
        XCTAssertEqual(button.accessibilityLabel?(), "Session turn alerts")
        XCTAssertEqual((button as? NSObject)?.value(forKey: "accessibilityValue") as? String, "Off")
        XCTAssertEqual(button.accessibilityPerformPress?(), true)
        settle()
        XCTAssertTrue(store.completionAlerts.enabled(scope))
        XCTAssertEqual((bell(in: hosting) as? NSObject)?.value(forKey: "accessibilityValue") as? String, "On")
        XCTAssertEqual(bell(in: hosting)?.accessibilityPerformPress?(), true)
        settle()
        XCTAssertFalse(store.completionAlerts.enabled(scope))
        store.daemonFeatures = DaemonFeatures(version: nil, features: [], host: "host")
        settle()
        XCTAssertEqual((bell(in: hosting) as? NSObject)?.value(forKey: "accessibilityValue") as? String, "Unavailable")
    }

    func testLateBaselineCannotArmAfterDisconnectOrWrapperReplacement() async throws {
        let store = store()
        var finish: CheckedContinuation<CompletionSnapshot?, Never>?
        store.completionMonitor.readOverride = { _ in await withCheckedContinuation { finish = $0 } }
        let begin = Task { await store.toggleCompletion(scope) }
        while finish == nil { await Task.yield() }
        store.sessionsLoaded = false
        store.sessionsLoaded = true
        finish?.resume(returning: ready(10))
        await begin.value
        XCTAssertFalse(store.completionAlerts.enabled(scope))
        XCTAssertTrue(delivery.posted.isEmpty)
    }
}
