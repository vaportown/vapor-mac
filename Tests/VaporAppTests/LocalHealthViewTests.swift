// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

private final class HealthNoNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTFail("Health opened a network request while moving a draft")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

@MainActor
final class LocalHealthViewTests: XCTestCase {
    private func composer() -> LocalHealthComposer {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HealthNoNetwork.self]
        let store = PoolStore(session: URLSession(configuration: configuration),
                              environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                                            "VAPOR_MAC_LOG_PATH": "/dev/null", "VAPOR_MAC_STATE_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: .local(.defaultLocal))
        store.daemonFeatures = DaemonFeatures(version: "fixture", features: [], host: "demo")
        let here = HostSummary(hostId: "demo", name: "This Mac", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 1)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [here])
        return LocalHealthComposer(store: store, model: MainWindowModel(defaults: nil))
    }

    // spec[verify health.development.local] spec[verify writing.send.draft-only]
    func testOpeningAnEditedDraftLeavesTheMissionAndWaitsForSend() throws {
        let composer = composer()
        let store = composer.store
        composer.model.showsMissions = true
        store.selectedProvider = .codex
        let scope = try XCTUnwrap(LocalHealthContext.mission("internal", host: "demo", mode: store.connectionMode,
                                                             state: store.state, daemonHost: "demo"))
        let action = composer.handoff(scope, target: .mission("internal"))
        XCTAssertNil(action.blocked())
        XCTAssertFalse(action.open(" \n"))
        XCTAssertFalse(composer.handoff(scope, target: .mission("different")).open("Wrong scope"))
        XCTAssertTrue(composer.model.showsMissions)
        let edited = "Look into these waits.\nKeep my edits.  "
        let document = store.currentDraft.editorState.documentID
        XCTAssertTrue(action.open(edited))
        XCTAssertNotEqual(store.currentDraft.editorState.documentID, document)
        XCTAssertFalse(action.open("Second click"))
        XCTAssertEqual(composer.model.pane, .newSession)
        XCTAssertFalse(composer.model.showsMissions)
        XCTAssertEqual(store.dispatchPrompt, edited)
        XCTAssertEqual(store.selectedProvider, .codex)
        XCTAssertEqual(store.promptFocusRequest, 1)
        XCTAssertTrue(store.composerAttachments.isEmpty)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    // spec[verify writing.send.draft-only]
    func testAnOptimizationCannotReplaceMissionInputOrBypassALeaveDecision() throws {
        for workspace in [false, true] {
            let entry = composer()
            let store = entry.store
            let model = entry.model
            let key = try XCTUnwrap(missionPage("demo", id: "edit").missions.first).gridKey
            if workspace { model.showsMissions = true } else { model.selectMission(key) }
            let pane = model.pane
            let scope = try XCTUnwrap(LocalHealthContext.mission("edit", host: "demo", mode: store.connectionMode,
                                                                state: store.state, daemonHost: "demo"))
            let action = entry.handoff(scope, target: .mission("edit"))
            XCTAssertNil(action.blocked())
            func remains() {
                XCTAssertNotNil(action.blocked())
                XCTAssertFalse(action.open("Review performance"))
                XCTAssertEqual(model.pane, pane)
                XCTAssertEqual(model.showsMissions, workspace)
                XCTAssertTrue(store.currentDraft.body.isEmpty)
                XCTAssertEqual(store.promptFocusRequest, 0)
            }
            model.hasMissionInput = true
            remains()
            XCTAssertTrue(model.hasMissionInput)
            model.request(.pane(.pool), store: store)
            let pending = try XCTUnwrap(model.pendingNavigation)
            model.hasMissionInput = false
            remains()
            XCTAssertEqual(model.pendingNavigation?.id, pending.id)
            model.pendingNavigation = nil
            XCTAssertTrue(action.open("Review performance"))
            XCTAssertEqual(model.pane, .newSession)
        }
    }

    // spec[verify health.development.local]
    func testAReplacementHostOrMissionCannotInheritAnotherReport() throws {
        let store = composer().store
        let a = "caf\u{e9}", b = "cafe\u{301}"
        func host(_ id: String, online: Bool = true) -> HostSummary {
            .init(hostId: id, name: "This Mac", online: online, lastSeenSecs: 1, projectCount: 1, activeTasks: 1)
        }
        func mission(_ id: String, _ daemon: String) -> LocalHealthContext? {
            LocalHealthContext.mission(id, host: daemon, mode: store.connectionMode, state: store.state, daemonHost: daemon)
        }
        store.state.hosts = [host(a)]
        store.state.selectedHostId = a
        let visit = try XCTUnwrap(mission(a, a))
        XCTAssertNotEqual(visit, mission(b, a))
        XCTAssertFalse(visit.canOpen(.mission(b), mode: store.connectionMode, state: store.state, daemonHost: a))
        for rows in [[host(a), host(a)], [host(a), host(a, online: false)], [host(a, online: false), host(b)], [host(b)]] {
            store.state.hosts = rows
            XCTAssertNil(mission(a, a))
            XCTAssertNil(LocalHealthContext.installation(mode: store.connectionMode, state: store.state, daemonHost: a))
            XCTAssertFalse(visit.canOpen(.mission(a), mode: store.connectionMode, state: store.state, daemonHost: a))
        }
        store.state.hosts = [host(b)]
        store.state.selectedHostId = b
        XCTAssertNotEqual(visit, mission(a, b))
        store.state.selectedHostId = nil
        XCTAssertNil(mission(a, a))
        store.state.hosts = []
        XCTAssertNotNil(mission(a, a))
    }

    // spec[verify health.development.local] spec[verify writing.send.draft-only]
    func testOpenChecksOwnershipAgainAndNeverReplacesWritingOrFiles() throws {
        let composer = composer()
        let store = composer.store
        store.state.tasks = [TaskRecord(id: "row", prompt: "Private", title: "", provider: .codex, cwd: "/example",
                                        project: "Example", rexSession: "main", accountId: "codex:a", sessionId: "session",
                                        state: .working, headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2)]
        let scope = try XCTUnwrap(store.sessionHealth(store.state.tasks[0]))
        let action = composer.handoff(scope, target: .harness("codex:a"))
        XCTAssertNil(action.blocked())
        func blocked() {
            let old = store.currentDraft.body
            XCTAssertNotNil(action.blocked())
            XCTAssertFalse(action.open("Health"))
            XCTAssertEqual(old, store.currentDraft.body)
        }
        store.dispatchPrompt = "Keep writing"
        blocked()
        store.dispatchPrompt = ""
        store.composerAttachments = [.init(kind: .file, path: "/example/Sample.swift")]
        blocked()
        store.composerAttachments = []
        let editor = UUID()
        store.currentDraft.compositionChanged(editor, active: true)
        blocked()
        store.currentDraft.compositionChanged(editor, active: false)
        store.state.selectedHostId = "remote"
        blocked()
        store.state.selectedHostId = nil
        store.state.connection = .connected(hasInitialSnapshot: false)
        blocked()
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.connectionModeOverride = .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "synthetic")
        blocked()
        store.connectionModeOverride = .local(.defaultLocal)
        XCTAssertNil(action.blocked())
        store.state.hosts.append(.init(hostId: "other", name: "Other Mac", online: true,
                                       lastSeenSecs: 1, projectCount: 1, activeTasks: 1))
        blocked()
        store.state.selectedHostId = "demo"
        XCTAssertNil(action.blocked())
        store.state.tasks[0].facets["vapor.native_session"] = .object([
            "provider": .string("codex"), "id": .string("11111111-1111-1111-1111-111111111111")
        ])
        blocked()
        store.state.tasks = []
        blocked()
        XCTAssertEqual(store.promptFocusRequest, 0)
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    private func element(_ item: NSObject, _ id: String, depth: Int = 0) -> AnyObject? {
        guard depth < 24 else { return nil }
        if (item as AnyObject).accessibilityIdentifier?() == id { return item }
        let selector = NSSelectorFromString("accessibilityChildren")
        guard item.responds(to: selector),
              let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { return nil }
        for case let child as NSObject in children {
            if let found = element(child, id, depth: depth + 1) { return found }
        }
        return nil
    }

    #if DEBUG
    private func compactHealth(_ report: LocalHealthReport, check: (NSView) throws -> Void) throws {
        _ = NSApplication.shared
        let size = NSSize(width: 288, height: 1_600)
        let content = LocalHealthContent(report: report, target: .mac) { XCTFail("Unexpected refresh") }
            .environment(\.accessibilityEnabled, true)
            .environment(\.locale, Locale(identifier: "de_DE"))
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        let frame = NSRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try check(host)
    }

    // spec[verify health.sample.evidence] spec[verify health.session.work]
    func testCompactHealthOpensCodexTurnTimeOnlyForMatchedCalls() throws {
        try compactHealth(LocalHealthExample.codexReport()) { host in
            let turns = try SnapshotRenderer.element(in: host, text: "Codex turn time", enabled: true)
            XCTAssertEqual(turns.accessibilityPerformPress?(), true)
            for label in ["Codex turns with timed calls, 1 of 1 with measured output", "Matched turn time, 2350 ms",
                          "Calls pending only, 650 ms · 27.7%", "Message output only, 250 ms · 10.6%",
                          "Calls and output together, 550 ms · 23.4%", "Other turn time, 900 ms · 38.3%",
                          "Pending calls can include approval waits. Model time remains unknown."] {
                _ = try SnapshotRenderer.element(in: host, text: label)
            }
        }
    }

    // spec[verify health.sample.evidence] spec[verify health.delivery.outcomes]
    func testConfirmedOutcomesFitCompactHealthDetails() throws {
        try compactHealth(LocalHealthReport.read(LocalHealthExample.data)) { host in
            let toggle = try SnapshotRenderer.element(in: host, text: "Timing and outcomes", enabled: true)
            XCTAssertNil(element(host, "vapor.health.codexTurns"))
            XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
            for label in ["Failed dispatches, 0 of 1 confirmed outcome", "Failed switches, 0 of 1 confirmed outcome",
                          "Sign-in changes, 0 of 1 failed or used the wrong sign-in"] {
                _ = try SnapshotRenderer.element(in: host, text: label)
            }
        }
    }
    #endif

    // spec[verify health.development.local] spec[verify health.review.outcomes]
    func testApprovalCoverageBeforeOptInAndWithoutApprovalObservations() async throws {
        _ = NSApplication.shared
        let data = try DisabledHealthHistory.empty.report()
        let off = try LocalHealthReport.read(data)
        typealias Object = [String: Any]
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        var development = try XCTUnwrap(root["development"] as? Object)
        development["enabled"] = true
        root["development"] = development
        let empty = try LocalHealthReport.read(JSONSerialization.data(withJSONObject: root))
        var current = try XCTUnwrap(development["current"] as? Object)
        var switches = try XCTUnwrap(current["switches"] as? Object)
        switches["continued"] = 1
        current["switches"] = switches
        current["observations"] = 1
        development["current"] = current
        root["development"] = development
        let switched = try LocalHealthReport.read(JSONSerialization.data(withJSONObject: root))
        let measured = try LocalHealthReport.read(LocalHealthExample.data)

        func check(_ report: LocalHealthReport, _ target: LocalHealthContext.Target,
                   settings: Bool = false, visible: Bool) async throws {
            let change: ((Bool) -> Void)? = settings ? { _ in XCTFail("Reading the note changed capture") } : nil
            let content = LocalHealthContent(report: report, target: target, changeCapture: change) {
                XCTFail("Reading the note requested a refresh")
            }
            let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
            let frame = NSRect(x: 0, y: 0, width: 340, height: 900)
            let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.frame = frame
            host.layoutSubtreeIfNeeded()
            let deadline = ContinuousClock.now + .seconds(2)
            while element(host, "vapor.health.refresh") == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertNotNil(element(host, "vapor.health.refresh"))
            XCTAssertEqual(element(host, "vapor.health.approvalCoverage") != nil, visible, target.label)
            XCTAssertEqual(element(host, "vapor.health.enable") != nil, settings && !report.development.enabled)
            XCTAssertFalse(window.isVisible)
        }
        try await check(off, .mac, settings: true, visible: true)
        try await check(off, .session("selected"), visible: false)
        for target in [LocalHealthContext.Target.session("selected"), .mac] {
            try await check(empty, target, visible: true)
            try await check(switched, target, visible: true)
            try await check(measured, target, visible: false)
        }
        try await check(empty, .harness("a"), visible: false)
        try await check(switched, .mission("m"), visible: false)
    }

    // spec[verify health.development.local]
    func testGeneralSettingsReadsOnDemandAndAsksBeforeErasing() async throws {
        _ = NSApplication.shared
        let context = try XCTUnwrap(LocalHealthContext.installation(
            mode: .local(.defaultLocal), state: PoolState(), daemonHost: "demo"))
        let on = LocalHealthExample.data
        let off = try DisabledHealthHistory.empty.report()
        let status = ["health", "--json"]
        let start = ["health", "development", "on"]
        let stop = ["health", "development", "off"]
        var enabled = false
        var calls = [[String]]()
        let section = LocalHealthSection(context: context, visible: true, managesInstallation: true) { args in
            calls.append(args)
            if args == status { return enabled ? on : off }
            XCTAssertEqual(args, enabled ? stop : start)
            enabled.toggle()
            return Data()
        }
        let host = NSHostingView(rootView: section.environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 360, height: 790)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        func waitFor(_ id: String) async throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(3)
            while element(host, id) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
            }
            return try XCTUnwrap(element(host, id), id)
        }
        func press(_ action: String) async throws {
            let button = try await waitFor("vapor.health." + action)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, action)
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(calls.isEmpty)
        try await press("disclosure")
        _ = try await waitFor("vapor.health.enable")
        XCTAssertEqual(calls, [status])
        XCTAssertNotNil(element(host, "vapor.settings.systemReadings"))
        try await press("enable")
        try await press("stop")
        try await press("keep")
        XCTAssertEqual(calls, [status, start, status])
        try await press("stop")
        try await press("erase")
        _ = try await waitFor("vapor.health.enable")
        XCTAssertEqual(calls, [status, start, status, stop, status])
        XCTAssertFalse(enabled)
    }

    // spec[verify health.development.local] spec[verify health.measurement.content]
    func testReadOnlyDisclosureRetryScopeAndDraft() async throws {
        _ = NSApplication.shared
        let task = TaskRecord(id: "row", prompt: "Private", title: "", provider: .codex, cwd: "/example",
                              project: "Example", rexSession: "main", accountId: "codex:a", sessionId: "session",
                              state: .working, headline: "Reading files", createdAtSecs: 1, updatedAtSecs: 2)
        let state = PoolState(connection: .connected(hasInitialSnapshot: true))
        let context = try XCTUnwrap(LocalHealthContext.session(task, mode: .local(.defaultLocal), state: state, daemonHost: "demo"))
        var calls = [[String]]()
        let section = LocalHealthSection(context: context, visible: true) { args in
            calls.append(args)
            if calls.count == 1 { throw CocoaError(.fileReadUnknown) }
            return LocalHealthExample.data
        }
        let destination = composer()
        destination.store.state.tasks = [task]
        let host = NSHostingView(rootView: section.environment(\.localHealthComposer, destination)
            .environment(\.accessibilityEnabled, true))
        let frame = NSRect(x: 0, y: 0, width: 380, height: 740)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.frame = frame
        host.layoutSubtreeIfNeeded()

        func press(_ action: String) async throws {
            let id = "vapor.health." + action
            let deadline = ContinuousClock.now + .seconds(2)
            while element(host, id) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let button = try XCTUnwrap(element(host, id), id)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
            await Task.yield()
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(calls.isEmpty)
        try await press("disclosure")
        try await press("retry")
        try await press("optimize")
        try await press("cancel")
        XCTAssertTrue(destination.store.currentDraft.body.isEmpty)
        XCTAssertEqual(calls, [context.targets[0].arguments, context.targets[0].arguments])
        try await press("scope.harness")
        try await press("refresh")
        try await press("scope.mac")
        try await press("optimize")
        XCTAssertNil(element(host, "vapor.health.stop"))
        func editor(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap { editor($0) }.first
        }
        let writing = try XCTUnwrap(editor(host))
        let edited = "Keep this investigation local."
        writing.insertText(edited, replacementRange: NSRange(location: 0, length: writing.string.utf16.count))
        await Task.yield()
        let toggle = try XCTUnwrap(element(host, "vapor.health.disclosure"))
        _ = toggle.accessibilityPerformPress?()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor(host)?.string, edited)
        XCTAssertNotNil(element(host, "vapor.health.open"))
        try await press("cancel")
        try await press("disclosure")
        XCTAssertEqual(calls, [context.targets[0], context.targets[0], context.targets[1], context.targets[1], context.targets[2]].map(\.arguments))
        XCTAssertNil(editor(host))
        XCTAssertNil(element(host, "vapor.health.open"))
        try await press("disclosure")
        try await press("scope.harness")
        try await press("optimize")
        try await press("open")
        let report = try LocalHealthReport.read(LocalHealthExample.data)
        XCTAssertEqual(destination.store.dispatchPrompt, report.draft(for: .harness("codex:a")))
        XCTAssertEqual(destination.model.pane, .newSession)
        XCTAssertTrue(destination.store.pendingDispatches.isEmpty)
    }
}
