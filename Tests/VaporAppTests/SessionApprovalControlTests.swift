// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporTabLink
import VaporUI
@testable import VaporApp

private final class NoMenuNetwork: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

@MainActor
final class SessionApprovalControlTests: XCTestCase {
    @MainActor
    private final class DelayedRead {
        var next: Data?
        var pending: CheckedContinuation<Data, Never>?
    }

    private let subject = SessionApprovalSubject(hostID: "desk", taskID: "task-3", createdAtSecs: 17, sessionID: "wrapper-1")
    private var mount: SessionApprovalMount { .init(subject: subject, pid: 1024) }

    private func session(host: String = "desk", id: String = "task-3", wrapper: String = "wrapper-1",
                         state: TaskState = .idle, headline: String = "", attention: TaskAttention? = nil,
                         rex: String = "", origin: TaskOrigin? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "/fixture",
                   project: "fixture", rexSession: rex, sessionId: wrapper, pid: 1024,
                   state: state, headline: headline, createdAtSecs: 17, updatedAtSecs: 18, hostId: host, attention: attention, origin: origin)
    }

    private func response(revision: Int, enabled: Bool, applied: Bool, session: String = "wrapper-1",
                          instance: String = String(repeating: "b", count: 32), permissions: String = "off") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "subject": ["host_id": "desk", "task_id": "task-3", "created_at_secs": 17, "session_id": session],
            "instance": instance, "revision": revision, "enabled": enabled, "applied": applied,
            "limits": ["permissions": permissions, "launch_questions": true, "transient_retries": false]
        ])
    }

    // spec[verify naming.compat.features]
    func testControlRequiresTheCurrentHostWrapperAndManagedPersonConnection() {
        let features = DaemonFeatures(version: "fixture", features: ["local-session-vapor-approve-v1"], host: "desk")
        let task = session()
        XCTAssertEqual(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: [task]), mount)
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: false, currentTasks: [task]))
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: []))
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: .init(version: "older", features: [], host: "desk"), managed: true, currentTasks: [task]))
        let unknown = DaemonFeatures(version: "99.0.0", features: ["other-route"], host: "desk")
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: unknown, managed: true, currentTasks: [task]))
        var other = task
        other.hostId = "other"
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: [other]))
    }

    // spec[verify approval-request.policy.scoped]
    func testOnlyTheSameHostTaskAndWrapperBytesCanMountOrConfirmTheSetting() throws {
        // Swift compares the Kelvin sign and K as equal. The host uses their original UTF-8 bytes.
        let features = DaemonFeatures(version: "fixture", features: ["local-session-vapor-approve-v1"], host: "desk-K")
        let row = session(host: "desk-K", id: "task-K", wrapper: "wrapper-K")
        func selected(_ task: TaskRecord, _ current: TaskRecord) -> SessionApprovalMount? {
            SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: [current])
        }
        let expected = try XCTUnwrap(selected(row, row)).subject
        let otherHost = session(host: "desk-\u{212A}", id: row.id, wrapper: expected.sessionID)
        XCTAssertNil(selected(otherHost, otherHost))
        let original = try response(revision: 1, enabled: true, applied: true)
        var status = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let otherTask = session(host: expected.hostID, id: "task-\u{212A}", wrapper: expected.sessionID)
        let otherWrapper = session(host: expected.hostID, id: row.id, wrapper: "wrapper-\u{212A}")
        for (current, matches) in [(row, true), (otherHost, false), (otherTask, false), (otherWrapper, false)] {
            let candidate = SessionApprovalSubject(hostID: try XCTUnwrap(current.hostId), taskID: current.id,
                createdAtSecs: current.createdAtSecs, sessionID: try XCTUnwrap(current.sessionId))
            status["subject"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(candidate))
            let reply = SessionApprovalStatus.read(try JSONSerialization.data(withJSONObject: status), for: expected)
            XCTAssertEqual(selected(row, current)?.subject, matches ? expected : nil)
            XCTAssertEqual(reply?.subject, matches ? expected : nil)
        }
    }

    private func host(_ id: String = "desk", online: Bool = true) -> HostSummary {
        .init(hostId: id, name: id, online: online, lastSeenSecs: 18, projectCount: 1, activeTasks: 1)
    }

    private func approvalDetail(menuInputs: SessionInputs? = nil) throws -> SessionDetailView {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        if menuInputs != nil { config.protocolClasses = [NoMenuNetwork.self] }
        let network = URLSession(configuration: config)
        addTeardownBlock { network.invalidateAndCancel() }
        let store = PoolStore(session: network,
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
                          "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path],
            findBrowserExecutable: { nil }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil }, sessionInputs: menuInputs)
        // Rows accept presses only during a menu visit. Open before installing
        // the synthetic connection so the visibility refresh cannot replace it.
        if menuInputs != nil { store.isPopoverOpen = true }
        let row = session()
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.daemonFeatures = .init(version: "fixture", features: ["local-session-vapor-approve-v1"], host: "desk")
        let model = MainWindowModel(defaults: nil)
        model.select(row.hostIdentity)
        return SessionDetailView(task: row, store: store, model: model)
    }

    // spec[verify mission.keep.no-copy]
    func testKeepingASessionRequiresItsOwnFeatureAndFreshLocalHost() throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.tasks = [detail.task]
        store.sessionsLoaded = true
        PoolReducer.setHosts(state: &store.state, hosts: [host()])
        XCTAssertNil(store.sessionMissionHost)
        let approval = try XCTUnwrap(detail.approvalMount)
        let capable = DaemonFeatures(version: "fixture", features: [SessionApprovalMount.feature, SessionMissionTarget.feature], host: "desk")
        store.daemonFeatures = capable
        XCTAssertEqual(store.sessionMissionHost, "desk")
        let first = store.sessionMissionRevision
        store.daemonFeatures = .init(version: "99", features: [SessionApprovalMount.feature], host: "desk")
        XCTAssertNil(store.sessionMissionHost)
        store.daemonFeatures = capable
        XCTAssertNotEqual(first, store.sessionMissionRevision)
        XCTAssertEqual(approval, detail.approvalMount)
        store.daemonFeatures = .init(version: "fixture", features: [SessionMissionTarget.feature], host: "desk")
        XCTAssertNil(detail.approvalMount)
        XCTAssertEqual(store.sessionMissionHost, "desk")
        for hosts in [[], [host(online: false)], [host(), host("other")], [host("other")]] {
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
            XCTAssertNil(store.sessionMissionHost)
        }
        PoolReducer.setHosts(state: &store.state, hosts: [host()])
        XCTAssertEqual(store.sessionMissionHost, "desk")
        store.sessionsLoaded = false
        XCTAssertNil(store.sessionMissionHost)
    }

    // spec[verify approval-request.policy.scoped]
    func testOnlyOneOnlineLocalHostCanConfirmTheControl() throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.tasks = [detail.task]
        store.sessionsLoaded = true
        XCTAssertNil(detail.approvalMount, "Waiting for the first host list")
        PoolReducer.setHosts(state: &store.state, hosts: [host()])
        let confirmed = try XCTUnwrap(detail.approvalMount)
        XCTAssertEqual(confirmed.subject, subject)
        store.state.tasks = [detail.task, session(id: "unrelated")]
        XCTAssertEqual(detail.approvalMount, confirmed)
        store.state.tasks = [session(id: "unrelated")]
        XCTAssertNil(detail.approvalMount)
        store.state.tasks = [detail.task]
        for hosts in [[], [host(online: false)], [host(), host("other")]] {
            PoolReducer.setHosts(state: &store.state, hosts: hosts)
            XCTAssertNil(detail.approvalMount, "An empty, offline, or ambiguous host list cannot confirm this Mac")
            PoolReducer.setHosts(state: &store.state, hosts: [host()])
            XCTAssertEqual(detail.approvalMount?.subject, subject)
        }
        store.state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertNil(detail.approvalMount)
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertEqual(detail.approvalMount?.subject, subject)
    }

    // spec[verify approval-request.policy.scoped]
    func testReturningToTheSameEndpointRetiresAPendingRead() async throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.hosts = [host()]
        store.state.tasks = [detail.task]
        store.sessionsLoaded = true
        let shown = try XCTUnwrap(detail.approvalMount)
        let other = try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:29992"))
        let reply = try response(revision: 1, enabled: true, applied: true)
        let started = expectation(description: "reading the setting")
        let delayed = DelayedRead()
        let model = SessionApprovalModel { args, _, _ in
            XCTAssertEqual(args[2], "read")
            if let next = delayed.next { return next }
            return await withCheckedContinuation { value in delayed.pending = value; started.fulfill() }
        }
        model.attach(shown)
        let pending = Task { await model.read(while: { detail.approvalMount == shown }) }
        await fulfillment(of: [started], timeout: 2)
        // Both changes can happen before SwiftUI delivers onDisappear.
        store.connectionModeOverride = .local(other)
        XCTAssertNil(detail.approvalMount)
        store.connectionModeOverride = .local(.defaultLocal)
        let current = detail.approvalMount
        delayed.pending?.resume(returning: reply)
        await pending.value
        XCTAssertNil(model.status, "The reply belongs to an earlier connection")
        XCTAssertNotEqual(current, shown)
        model.attach(try XCTUnwrap(current))
        delayed.next = reply
        await model.read(while: { detail.approvalMount == current })
        XCTAssertEqual(model.status?.subject, subject)
    }

    // spec[verify approval-request.policy.scoped]
    func testQueuedToggleRequiresAnUninterruptedHost() async throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.hosts = [host()]
        store.state.tasks = [detail.task]
        store.sessionsLoaded = true
        let enabled = try response(revision: 1, enabled: true, applied: true)
        let disabled = try response(revision: 2, enabled: false, applied: true)
        var sends = 0
        let model = SessionApprovalModel { args, _, _ in
            if args[2] == "set" { sends += 1; return disabled }
            return enabled
        }
        for change in 0...2 {
            let shown = try XCTUnwrap(detail.approvalMount)
            model.attach(shown)
            await model.read(while: { detail.approvalMount == shown })
            let status = try XCTUnwrap(model.status)
            switch change {
            case 0:
                store.selectHost("other")
                store.selectHost("desk")
            case 1:
                PoolReducer.setHosts(state: &store.state, hosts: [])
                PoolReducer.setHosts(state: &store.state, hosts: [host()])
            default:
                store.sessionsLoaded = false
                store.sessionsLoaded = true
            }
            XCTAssertEqual(detail.approvalMount?.subject, subject)
            await model.change(false, from: status, while: { detail.approvalMount == shown })
            XCTAssertEqual(sends, 0, "The tap predates a change of host or session list")
        }
        let current = try XCTUnwrap(detail.approvalMount)
        model.attach(current)
        await model.read(while: { detail.approvalMount == current })
        await model.change(false, from: try XCTUnwrap(model.status), while: { detail.approvalMount == current })
        XCTAssertEqual(sends, 1)
    }

    // spec[verify approval-request.policy.scoped]
    func testControlWaitsForTheSessionListAfterAnEventGap() throws {
        let detail = try approvalDetail(), store = detail.store, row = detail.task
        store.state.hosts = [host()]
        func receive(_ frame: [String: Any]) throws {
            store.receive(try JSONDecoder().decode(SurfaceFrame.self, from: JSONSerialization.data(withJSONObject: frame)))
        }
        func list(started: Int, finished: Int) throws {
            try receive(["kind": "http", "resource": "tasks", "status": 200, "sequence": finished,
                         "started_sequence": started, "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode([row]))])
        }
        try list(started: 0, finished: 1)
        XCTAssertEqual(detail.approvalMount?.subject, subject)
        // More events than the feed can replay arrive during the next list request.
        for sequence in 2...130 {
            try receive(["kind": "event", "sequence": sequence, "body": ["type": "task_removed", "task_id": "another"]])
        }
        try list(started: 1, finished: 131)
        XCTAssertTrue(store.sessionsCurrent && store.selectionNeedsSessionList)
        XCTAssertNil(detail.approvalMount)
        try list(started: 131, finished: 132)
        XCTAssertEqual(detail.approvalMount?.subject, subject)

        // A tap can outlive the grid's host selection or a change in the local host list.
        store.state.selectedHostId = "other"
        XCTAssertNil(detail.approvalMount, "The selected Mac changed")
        store.state.selectedHostId = "desk"
        XCTAssertEqual(detail.approvalMount?.subject, subject)
        PoolReducer.setHosts(state: &store.state, hosts: [host("other")])
        XCTAssertNil(store.state.selectedHostId)
        XCTAssertNil(detail.approvalMount, "The original Mac left the list")
        store.state.hosts = [host("desk")]
        XCTAssertEqual(detail.approvalMount?.subject, subject)
    }

    // spec[verify approval-request.policy.scoped]
    func testReconnectNeedsTheCurrentHostBeforeAReadOrTapCanReachTheWrapper() async throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.hosts = [host()]
        store.state.tasks = [detail.task]
        store.sessionsLoaded = true
        let shown = try XCTUnwrap(detail.approvalMount)
        func frame(_ values: [String: Any]) throws -> SurfaceFrame {
            try JSONDecoder().decode(SurfaceFrame.self, from: JSONSerialization.data(withJSONObject: values))
        }
        func result<T: Encodable>(_ resource: String, _ value: T, started: Int, finished: Int) throws -> SurfaceFrame {
            try frame(["kind": "http", "resource": resource, "status": 200, "sequence": finished,
                       "started_sequence": started, "body": try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))])
        }
        let connecting = try frame(["kind": "connecting", "sequence": 5])
        let connected = try frame(["kind": "connected", "sequence": 6])
        let snapshot = try result("snapshot", PoolSnapshot(generatedAtSecs: 4, accounts: []), started: 6, finished: 7)
        let tasks = try result("tasks", [detail.task], started: 6, finished: 8)
        let stale = try result("hosts", [host()], started: 4, finished: 9)
        let fresh = try result("hosts", [host()], started: 6, finished: 10)
        let repeatList = try result("hosts", [host()], started: 10, finished: 11)

        let enabled = try response(revision: 1, enabled: true, applied: true)
        let disabled = try response(revision: 2, enabled: false, applied: true)
        let delayed = DelayedRead(), started = expectation(description: "reading the original setting")
        var reads = 0, writes = 0
        let model = SessionApprovalModel { args, _, _ in
            if args[2] == "set" { writes += 1; return disabled }
            reads += 1
            if reads == 2 {
                return await withCheckedContinuation { value in delayed.pending = value; started.fulfill() }
            }
            return enabled
        }
        model.attach(shown)
        await model.read(while: { detail.approvalMount == shown })
        let original = try XCTUnwrap(model.status)
        let pending = Task { await model.read(while: { detail.approvalMount == shown }) }
        await fulfillment(of: [started], timeout: 2)
        store.receive(connecting)
        store.receive(connected)
        let retired = store.sessionApprovalRevision
        XCTAssertNil(detail.approvalMount)
        store.receive(snapshot)
        store.receive(tasks)
        XCTAssertTrue(store.sessionsCurrent && !store.selectionNeedsSessionList)
        XCTAssertFalse(store.state.hasCurrentHosts)
        XCTAssertNil(detail.approvalMount, "A session list cannot renew the previous host")
        XCTAssertEqual(store.sessionApprovalRevision, retired)
        store.receive(stale)
        XCTAssertFalse(store.state.hasCurrentHosts)
        XCTAssertNil(detail.approvalMount, "A host list begun before reconnect cannot restore the control")
        XCTAssertEqual(store.sessionApprovalRevision, retired)

        store.receive(fresh)
        let current = detail.approvalMount
        store.receive(repeatList)
        delayed.pending?.resume(returning: disabled)
        await pending.value
        XCTAssertEqual(model.status, original, "The old read cannot replace the displayed setting")
        XCTAssertEqual(current?.subject, subject)
        XCTAssertNotEqual(current, shown)
        XCTAssertEqual(current?.hostRevision, retired + 1)
        XCTAssertEqual(detail.approvalMount, current, "Repeating the same host list does not remount the control")
        await model.change(false, from: original, while: { detail.approvalMount == shown })
        XCTAssertEqual(writes, 0, "A queued tap must not follow the host across reconnect")
        model.attach(try XCTUnwrap(current))
        await model.read(while: { detail.approvalMount == current })
        await model.change(false, from: try XCTUnwrap(model.status), while: { detail.approvalMount == current })
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(model.status?.enabled, false)
    }

    // spec[verify ui.action.primary]
    func testOffExplainsWhichPermissionSettingsAndRetriesVaporPauses() throws {
        let off = try XCTUnwrap(SessionApprovalStatus.read(try response(revision: 2, enabled: false, applied: true), for: subject))
        let model = SessionApprovalModel { _, _, _ in XCTFail("Reading a label must not send a request"); return Data() }
        let control = SessionApprovalControl(mount: mount, decisions: [], current: { true }, model: model)
        let note = control.explanation(off)
        for term in ["Vapor", "client", "permission", "retries"] {
            XCTAssertTrue(note.localizedCaseInsensitiveContains(term), term)
        }
        let limited = try XCTUnwrap(SessionApprovalStatus.read(try response(revision: 3, enabled: true, applied: true), for: subject))
        XCTAssertEqual(limited.limits.permissions, .off)
        XCTAssertTrue(control.explanation(limited).localizedCaseInsensitiveContains("client"))
    }

    func testPendingChangeNeedsTheSameWrappersAcknowledgmentAndPreservesLaunchLimits() async throws {
        let initial = try response(revision: 1, enabled: true, applied: true)
        let pending = try response(revision: 2, enabled: false, applied: false)
        let applied = try response(revision: 2, enabled: false, applied: true)
        var responses = [initial, pending, applied, initial]
        var operations: [String] = []
        let model = SessionApprovalModel { args, input, endpoint in
            XCTAssertEqual(endpoint, .defaultLocal)
            operations.append(args[2])
            if args[2] == "set" {
                let change = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
                XCTAssertEqual(change["seen_revision"] as? Int, 1)
                XCTAssertEqual(change["enabled"] as? Bool, false)
            }
            return responses.removeFirst()
        }
        model.attach(mount)
        await model.read(while: { true })
        XCTAssertEqual(model.status?.limits.permissions, .off)
        await model.change(false, from: try XCTUnwrap(model.status), while: { true })
        XCTAssertEqual(model.status?.applied, false)
        await model.change(true, from: try XCTUnwrap(model.status), while: { true })
        await model.read(while: { true })
        XCTAssertEqual(model.status?.applied, true)
        XCTAssertEqual(model.status?.enabled, false)
        await model.read(while: { true })
        XCTAssertNil(model.status)
        XCTAssertEqual(operations, ["read", "set", "read", "read"])
    }

    func testOldReadIsWithdrawnAndAnUncertainChangeIsNeverSentAgainByReading() async throws {
        let initial = try response(revision: 1, enabled: true, applied: true)
        let other = try response(revision: 2, enabled: false, applied: true, session: "other")
        let delayed = DelayedRead()
        var sends = 0
        let readStarted = expectation(description: "read started")
        let model = SessionApprovalModel { args, _, _ in
            if args[2] == "set" { sends += 1; return other }
            if let next = delayed.next { return next }
            return await withCheckedContinuation { value in delayed.pending = value; readStarted.fulfill() }
        }
        model.attach(mount)
        let prior = Task { await model.read(while: { true }) }
        await fulfillment(of: [readStarted], timeout: 2)
        model.attach(nil)
        delayed.pending?.resume(returning: initial)
        await prior.value
        XCTAssertNil(model.status)
        model.attach(mount)
        delayed.next = initial
        await model.read(while: { true })
        await model.change(false, from: try XCTUnwrap(model.status), while: { false })
        XCTAssertEqual(sends, 0)
        await model.change(false, from: try XCTUnwrap(model.status), while: { true })
        XCTAssertTrue(model.uncertain)
        XCTAssertNil(model.status)
        await model.read(while: { true })
        XCTAssertFalse(model.uncertain)
        XCTAssertEqual(sends, 1)
    }

    func testDelayedToggleRequiresTheStatusSeenAtTheTap() async throws {
        let original = String(repeating: "b", count: 32)
        let replacement = String(repeating: "c", count: 32)
        let updates = [(3, original, "off"), (1, replacement, "off"), (1, original, "auto"), (1, replacement, "auto")]
        for (revision, instance, permissions) in updates {
            let initial = try response(revision: 1, enabled: false, applied: true)
            let newer = try response(revision: revision, enabled: false, applied: true,
                                     instance: instance, permissions: permissions)
            let applied = try response(revision: revision + 1, enabled: true, applied: true,
                                       instance: instance, permissions: permissions)
            var reads = [initial, newer]
            var writes: [Data] = []
            let model = SessionApprovalModel { args, input, _ in
                if args[2] == "read" { return reads.removeFirst() }
                writes.append(input)
                return applied
            }
            model.attach(mount)
            await model.read(while: { true })
            let displayed = try XCTUnwrap(model.status)

            // A status read completes between pressing the control and running its task.
            await model.read(while: { true })
            let fresh = try XCTUnwrap(model.status)
            XCTAssertEqual(displayed.enabled, fresh.enabled)
            XCTAssertNotEqual(displayed, fresh)
            await model.change(!displayed.enabled, from: displayed, while: { true })
            XCTAssertTrue(writes.isEmpty, "A delayed tap must not use a replacement status")
            XCTAssertEqual(model.status, fresh)

            await model.change(!fresh.enabled, from: fresh, while: { true })
            XCTAssertEqual(writes.count, 1)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(writes.first)) as? [String: Any])
            XCTAssertEqual(request["instance"] as? String, instance)
            XCTAssertEqual(request["seen_revision"] as? Int, revision)
            XCTAssertEqual(request["enabled"] as? Bool, true)
            XCTAssertEqual(model.status?.enabled, true)
        }
    }

    func testMountedSessionSwitchUsesTheWitnessedStateAndSubmitsOnePersonChange() async throws {
        let on = try response(revision: 1, enabled: true, applied: true)
        let pending = try response(revision: 2, enabled: false, applied: false)
        let off = try response(revision: 2, enabled: false, applied: true)
        var sends = 0
        let model = SessionApprovalModel { args, _, _ in
            if args[2] == "set" { sends += 1; return pending }
            return sends == 0 ? on : off
        }
        let (window, host) = mounted(model)
        defer { window.contentView = nil }
        let toggle = try await element("vapor.session.approve", in: host)
        let clock = ContinuousClock()
        XCTAssertNotNil(model.status, "The hosted view must read its selected fixture when mounted")
        XCTAssertEqual(toggle.accessibilityRole?(), .checkBox)
        XCTAssertEqual(toggle.accessibilityLabel?(), "Vapor Approve")
        XCTAssertEqual((attribute("accessibilityValue", of: toggle) as? NSNumber)?.boolValue, true)
        XCTAssertEqual(model.status?.enabled, true)
        XCTAssertEqual(toggle.accessibilityPerformPress?(), true)
        let settled = clock.now + .seconds(3)
        while (model.status?.enabled != false || model.status?.applied != true) && clock.now < settled {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.status?.enabled, false)
        XCTAssertEqual(model.status?.applied, true)
        XCTAssertEqual(sends, 1)
        let changed = try await element("vapor.session.approve", in: host)
        XCTAssertEqual((attribute("accessibilityValue", of: changed) as? NSNumber)?.boolValue, false)
    }

    func testPendingOnCanBeSupersededByOffAndAnOlderOnAcknowledgmentCannotWin() async throws {
        let initial = try response(revision: 2, enabled: false, applied: true)
        let pendingOn = try response(revision: 3, enabled: true, applied: false)
        let pendingOff = try response(revision: 4, enabled: false, applied: false)
        let retired = try response(revision: 3, enabled: true, applied: true)
        let applied = try response(revision: 4, enabled: false, applied: true)
        var reads = [initial, retired, applied]
        var submissions: [UInt32] = []
        let model = SessionApprovalModel { args, input, _ in
            if args[2] == "read" { return reads.removeFirst() }
            let change = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
            submissions.append(try XCTUnwrap(change["seen_revision"] as? UInt32))
            return change["enabled"] as? Bool == true ? pendingOn : pendingOff
        }
        model.attach(mount)
        await model.read(while: { true })
        await model.change(true, from: try XCTUnwrap(model.status), while: { true })
        XCTAssertEqual(model.status?.applied, false)
        await model.change(false, from: try XCTUnwrap(model.status), while: { true })
        XCTAssertEqual(submissions, [2, 3])
        XCTAssertEqual(model.status?.revision, 4)
        await model.read(while: { true })
        XCTAssertNil(model.status)
        await model.read(while: { true })
        XCTAssertEqual(model.status?.enabled, false)
        XCTAssertEqual(model.status?.applied, true)
    }

    func testMountedSessionCanCheckAgainAfterTheWrapperEnrollsLate() async throws {
        let on = try response(revision: 1, enabled: true, applied: true)
        let exhausted = expectation(description: "initial three reads")
        var reads = 0
        let model = SessionApprovalModel { args, _, _ in
            XCTAssertEqual(args[2], "read")
            reads += 1
            if reads == 3 { exhausted.fulfill() }
            return reads <= 3 ? Data() : on
        }
        let (window, host) = mounted(model)
        defer { window.contentView = nil }
        await fulfillment(of: [exhausted], timeout: 5)
        let check = try await element("vapor.session.approve.check", in: host)
        XCTAssertNil(model.status)
        XCTAssertEqual(check.accessibilityPerformPress?(), true)
        let enrolled = try await element("vapor.session.approve", in: host)
        XCTAssertEqual(enrolled.accessibilityLabel?(), "Vapor Approve")
        XCTAssertEqual(model.status?.enabled, true)
        XCTAssertEqual(reads, 4)
    }

    func testRecentDecisionsExpandInsideTheSessionWithoutChangingItsSetting() async throws {
        let current = try response(revision: 1, enabled: true, applied: true)
        let model = SessionApprovalModel { args, _, _ in
            XCTAssertEqual(args[2], "read")
            return current
        }
        let decision = ApprovalRecord(approvalId: "sample", sessionId: subject.sessionID, provider: .codex,
                                      accountId: "fixture", kind: .edit, summary: "Update notes",
                                      cwd: "/fixture", state: .answered, requestedAtSecs: 18)
        let (window, host) = mounted(model, decisions: [decision])
        defer { window.contentView = nil }
        let expand = try await element("vapor.session.approve.decisions", in: host)
        XCTAssertEqual(expand.accessibilityPerformPress?(), true)
        _ = try await element("vapor.session.approve.decision.sample", in: host)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(model.status?.revision, 1)
    }

    func testRecentDecisionsExplainAnUnconfirmedAnswerAtBothWidths() async throws {
        let current = try response(revision: 1, enabled: true, applied: true)
        let closed = ApprovalRecord(approvalId: "closed", sessionId: subject.sessionID, provider: .codex,
                                    accountId: "fixture", kind: .edit, summary: "Update notes",
                                    clientReason: "Client request", cwd: "/fixture", state: .withdrawn,
                                    rationale: "Choose an answer in the terminal.",
                                    withdrawnOn: .otherDialog,
                                    requestedAtSecs: 18, decidedAtSecs: 26)
        for width: CGFloat in [248, 600] {
            let model = SessionApprovalModel { args, _, _ in
                XCTAssertEqual(args[2], "read")
                return current
            }
            let (window, host) = mounted(model, decisions: [closed], size: NSSize(width: width, height: 420))
            defer { window.contentView = nil }
            let expand = try await element("vapor.session.approve.decisions", in: host)
            XCTAssertEqual(expand.accessibilityPerformPress?(), true)
            let row = try await element("vapor.session.approve.decision.closed", in: host)
            let label = try XCTUnwrap(row.accessibilityLabel?())
            XCTAssertTrue(label.contains("No answer confirmed"))
            XCTAssertTrue(label.contains("Update notes"))
            XCTAssertTrue(label.contains("Another dialog replaced the request"))
            XCTAssertTrue(label.contains("Vapor last reported “Choose an answer in the terminal.”"))
            XCTAssertFalse(label.contains("Client request"))
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(model.status?.revision, 1)
        }
    }

    func testMissingReceiptShowsOneWayToCheckDeliveryAndKeepsANewDraft() async throws {
        var calls = [String]()
        let editor = SessionInput(subject: subject) { args, data, _ in
            calls.append(args[2])
            guard args[2] == "read" else { throw CocoaError(.fileReadUnknown) }
            let token = String(repeating: "a", count: 32)
            return try JSONSerialization.data(withJSONObject: [
                "idle": true, "prompt_revision": 7,
                "target": ["subject": try JSONSerialization.jsonObject(with: data),
                           "instance": token, "generation": token]
            ])
        }
        let control = SessionInputControl(editor: editor, accepting: true, visible: true,
                                          state: .idle, current: { true })
        let host = NSHostingView(rootView: control.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 290, height: 175)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = frame
        _ = try await element("vapor.session.input.send", in: host)
        editor.draft = "Read the build log"
        await editor.send(try XCTUnwrap(editor.intent)) { true }

        _ = try await element("vapor.session.input.status", in: host, text: "Confirming submission")
        XCTAssertNil(findElement("vapor.session.input.check", in: host))
        XCTAssertNil(findElement("vapor.session.input.retry", in: host))
        let turn = try XCTUnwrap(editor.followUp(in: .idle))
        await editor.follow(turn, while: { true }) { _ in }
        _ = try await element("vapor.session.input.check", in: host)
        _ = try await element("vapor.session.input.status", in: host, text: "Unconfirmed")
        XCTAssertNil(findElement("vapor.session.input.retry", in: host))
        XCTAssertEqual(calls, ["read", "send"] + Array(repeating: "status", count: ReplyChecks.seconds.count))

        editor.draft = "Keep this edit"
        _ = try await element("vapor.session.input.retry", in: host)
        XCTAssertEqual(editor.draft, "Keep this edit")
        XCTAssertEqual(calls.filter { $0 == "send" }.count, 1)
    }

    func testOpeningAWorkingSessionRecoversQueueWithoutPressingCheckSession() async throws {
        try await checkOpeningEditor(width: 430, idle: false, failures: 1)
    }

    func testUnavailableReplyDoesNotOfferAnEmptyEditorAndRechecksInPlace() async throws {
        try await checkOpeningEditor(width: 290, idle: true, failures: 2)
    }

    private func checkOpeningEditor(width: CGFloat, idle: Bool, failures: Int) async throws {
        var calls = [String]()
        let editor = SessionInput(subject: subject) { args, data, _ in
            calls.append(args[2])
            guard calls.count > failures else { throw CocoaError(.fileReadUnknown) }
            let token = String(repeating: "a", count: 32)
            return try JSONSerialization.data(withJSONObject: [
                "idle": idle, "prompt_revision": 7,
                "target": ["subject": try JSONSerialization.jsonObject(with: data),
                           "instance": token, "generation": token]
            ])
        }
        var opens = 0
        final class Visit { var current = true }
        let visit = Visit()
        let control = SessionInputControl(editor: editor, accepting: true, visible: true,
                                          state: idle ? .idle : .working, current: { visit.current }, openInRex: { opens += 1 })
        let host = NSHostingView(rootView: control.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: width, height: 140)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = frame
        if failures == 2 {
            let retry = try await element("vapor.session.input.retry", in: host)
            XCTAssertNil(SnapshotRenderer.visibleReply(in: host, placeholder: "Reply to this session"))
            let open = try await element("vapor.session.input.openRex", in: host)
            XCTAssertTrue(open.accessibilityPerformPress?() == true)
            XCTAssertEqual(opens, 1)
            visit.current = false
            XCTAssertTrue(open.accessibilityPerformPress?() == true)
            XCTAssertEqual(opens, 1)
            visit.current = true
            XCTAssertNil(editor.intent)
            XCTAssertTrue(retry.accessibilityPerformPress?() == true)
        }
        _ = try await element("vapor.session.input.send", in: host)
        let prompt = idle ? "Reply to this session" : "Queue for the next turn"
        XCTAssertNotNil(SnapshotRenderer.visibleReply(in: host, placeholder: prompt))
        XCTAssertEqual(editor.timing, idle ? .reply : .queue)
        XCTAssertEqual(calls, Array(repeating: "read", count: failures + 1))
        XCTAssertFalse(window.isVisible)
    }

    private struct SentInput: Decodable {
        let target: SessionInput.Target
        let prompt_revision: UInt64
        let request_id, timing, text: String
        let steer_turn: String?
    }

    func testReplyIncludesTheLastInsertionBeforeTheNextDisplayUpdate() async throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(previous) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen editor") }
        var sends: [SentInput] = []
        let editor = SessionInput(subject: subject) { args, data, _ in
            if args[2] == "send" {
                let sent = try JSONDecoder().decode(SentInput.self, from: data)
                sends.append(sent)
                return try JSONSerialization.data(withJSONObject: ["request_id": sent.request_id, "phase": "submitted"])
            }
            let token = String(repeating: "a", count: 32)
            return try JSONSerialization.data(withJSONObject: [
                "idle": true, "prompt_revision": 8,
                "target": ["subject": try JSONSerialization.jsonObject(with: data), "instance": token, "generation": token]
            ])
        }
        let control = SessionInputControl(editor: editor, accepting: true, visible: true, state: .idle, current: { true })
        let host = NSHostingView(rootView: control.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 320, height: 165)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = frame
        _ = try await element("vapor.session.input.send", in: host)
        let field = try XCTUnwrap(SnapshotRenderer.visibleReply(in: host, placeholder: "Reply to this session"))
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(window.isVisible)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        // No run-loop turn between text input and Return.
        field.insertText("Check", replacementRange: field.selectedRange())
        field.insertText(" both builds", replacementRange: field.selectedRange())
        XCTAssertEqual(editor.draft, "Check both builds")
        field.keyDown(with: enter)
        let deadline = ContinuousClock.now + .seconds(3)
        while sends.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sends.map(\.text), ["Check both builds"])
        XCTAssertEqual(sends.first?.timing, "reply")
        XCTAssertEqual(sends.first?.prompt_revision, 8)
        XCTAssertEqual(editor.items.first?.phase, .submitted)
    }

    // spec[verify session.live.reply]
    func testMenuCanReachTheSelectedConversationWithoutOpeningTheWindow() async throws {
        var calls: [String] = []
        let token = String(repeating: "a", count: 32)
        let expected = SessionInput.Target(subject: subject, instance: token, generation: token)
        let inputs = SessionInputs { args, body, endpoint in
            XCTAssertEqual(endpoint, .defaultLocal)
            if args == ["sessions", "input", "read", "--stdin"] {
                calls.append("read")
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                return try JSONSerialization.data(withJSONObject: [
                    "idle": !calls.contains("send"), "prompt_revision": calls.contains("send") ? 8 : 7,
                    "target": ["subject": data, "generation": token, "instance": token]
                ])
            }
            XCTAssertEqual(args, ["sessions", "input", "send", "--stdin"])
            calls.append("send")
            let sent = try JSONDecoder().decode(SentInput.self, from: body)
            XCTAssertEqual(sent.text, "Check this session")
            XCTAssertEqual(sent.timing, "reply")
            XCTAssertNil(sent.steer_turn)
            XCTAssertEqual(sent.prompt_revision, 7)
            XCTAssertEqual(sent.target, expected)
            return try JSONSerialization.data(withJSONObject: ["request_id": sent.request_id, "phase": "submitted"])
        }
        let detail = try approvalDetail(menuInputs: inputs), store = detail.store
        defer { if store.isPopoverOpen { store.isPopoverOpen = false } }
        store.state.tasks = [detail.task]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [
            "local-session-vapor-approve-v1", "local-session-input-v1"
        ], host: "desk")
        let mount = try XCTUnwrap(detail.inputMount)
        let row = TaskRowView(task: detail.task, store: store, showHostBadge: false, overlayCoordinator: VaporOverlayCoordinator())
        let view = NSHostingView(rootView: row.environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true))
        view.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: 300, height: 150)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.frame = frame
        _ = try await element("vapor.task.task-3", in: view)
        let expand = try await element("vapor.session.input.expand", in: view)
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(expand.accessibilityPerformPress?() == true)
        _ = try await element("vapor.session.input.send", in: view)
        XCTAssertEqual(inputs.expanded, mount)
        XCTAssertFalse(window.isVisible || store.isMainWindowOpen)
        let field = try XCTUnwrap(SnapshotRenderer.visibleReply(in: view, placeholder: "Reply to this session"))
        XCTAssertEqual(attribute("accessibilityPlaceholderValue", of: field) as? String, "Reply to this session")
        XCTAssertTrue(window.makeFirstResponder(field))
        let input = field
        let editor = inputs.editor(mount)
        input.insertText("Check ", replacementRange: input.selectedRange())
        XCTAssertNil(editor.intent)
        let invalid = try await element("vapor.session.input.send", in: view)
        XCTAssertTrue(invalid.accessibilityPerformPress?() == true)
        _ = try await element("vapor.session.input.correction", in: view, text: "Remove the space at the end.")
        XCTAssertEqual(editor.draft, "Check ")
        XCTAssertEqual(calls, ["read"])
        input.insertText("this session", replacementRange: input.selectedRange())
        XCTAssertEqual(editor.draft, "Check this session")
        XCTAssertNil(store.lastDispatch)
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        XCTAssertEqual(calls, ["read"])
        XCTAssertNotNil(MenuSessionOffer(detail.task, in: store).current(in: store))
        store.isPopoverOpen = false
        XCTAssertNil(inputs.expanded)
        XCTAssertEqual(detail.inputMount, mount)
        XCTAssertNil(MenuSessionOffer(detail.task, in: store).current(in: store))
        // A wide detail for this row sees the same draft. Do not mount unrelated
        // policy and health readers in this isolated test.
        let control = SessionInputControl(editor: editor, accepting: true, visible: true, state: .idle,
                                          current: { detail.inputMount == mount })
        let wide = NSHostingView(rootView: control.environment(\.accessibilityEnabled, true))
        wide.sizingOptions = []
        window.setContentSize(NSSize(width: 520, height: 180))
        window.contentView = wide
        wide.frame = NSRect(x: 0, y: 0, width: 520, height: 180)
        let send = try await element("vapor.session.input.send", in: wide)
        XCTAssertEqual(SnapshotRenderer.visibleReply(in: wide, placeholder: "Reply to this session")?.string, "Check this session")
        XCTAssertTrue(send.accessibilityPerformPress?() == true)
        _ = try await element("vapor.session.input.status", in: wide, text: "Submitted")
        XCTAssertEqual(editor.items.first?.phase, .submitted)
        XCTAssertEqual(calls.filter { $0 == "send" }.count, 1)
        XCTAssertTrue(editor.draft.isEmpty)
        _ = try await element("vapor.session.input.send", in: wide, text: "Queue")
        XCTAssertEqual(editor.timing, .queue)
        XCTAssertEqual(Array(calls.suffix(2)), ["send", "read"])
        XCTAssertNil(findElement("vapor.session.input.retry", in: wide))
        XCTAssertNil(store.lastDispatch)
    }

    func testAnUnrelatedFormInTheSameSessionKeepsTheTerminalDirections() async throws {
        let detail = try approvalDetail(), store = detail.store
        let question = TaskAttention(kind: .question, message: "Which folder?", sinceSecs: 10)
        let task = session(state: .waiting, attention: question)
        let rex = TaskRecord(id: task.id, prompt: "", title: "", provider: .codex, cwd: "/fixture",
                             project: "fixture", rexSession: "work", sessionId: task.sessionId, pid: task.pid,
                             state: .waiting, headline: "", createdAtSecs: 17, updatedAtSecs: 18,
                             hostId: "desk", attention: question)
        store.state.tasks = [task]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: ["local-notification-answer-v1"], host: "desk")
        let access = PoolStore.localNotificationForms(host: "desk", receiptKey: { _ in "unused" }, run: { args, _ in
            guard args == ["notification", "form", "list", "--stdin"] else { throw CocoaError(.fileReadUnknown) }
            return Data(#"{"items":[{"id":"ntf_fixture1","title":"Choose a test suite","session_id":"task-3","updated":"2026-12-11T00:00:00.000Z"}],"needs_you":1}"#.utf8)
        })
        let watch = Task { await store.sessionRequests.watch(access) }
        defer { watch.cancel() }
        let clock = ContinuousClock(), end = clock.now + .seconds(3)
        while store.sessionRequests.questions(task, access: access).isEmpty && clock.now < end { await Task.yield() }
        XCTAssertEqual(store.sessionRequests.questions(task, access: access).map(\.title), ["Choose a test suite"])
        XCTAssertTrue(store.sessionRequests.questions(session(id: "other"), access: access).isEmpty)
        let outside = SessionDetailView(task: task, store: store, model: detail.model)
        XCTAssertTrue(outside.terminalDirection.contains("Answer it there"))
        store.state.tasks = [rex]
        let inside = SessionDetailView(task: rex, store: store, model: detail.model)
        XCTAssertEqual(inside.terminalDirection, "Answer in Rex")
        store.state.hosts = [host(online: false)]
        XCTAssertNil(store.confirmedApprovalHost)
        XCTAssertEqual(inside.terminalDirection, "Answer in Rex")
    }

    private func menuRow(_ task: TaskRecord, store: PoolStore, window: NSWindow) -> NSView {
        let row = TaskRowView(task: task, store: store, showHostBadge: false, overlayCoordinator: VaporOverlayCoordinator())
        let view = NSHostingView(rootView: row.environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true))
        view.sizingOptions = []
        window.contentView = view
        view.frame = window.contentLayoutRect
        return view
    }

    // spec[verify session.live.steer]
    func testMenuSteeringWaitsForANewChoiceAfterAPermissionRequest() async throws {
        let oldTurn = String(repeating: "a", count: 32)
        let newTurn = String(repeating: "b", count: 32)
        let instance = String(repeating: "c", count: 32)
        let generation = String(repeating: "d", count: 32)
        var reads = 0
        var sends: [SentInput] = []
        let inputs = SessionInputs { args, body, endpoint in
            XCTAssertEqual(endpoint, .defaultLocal)
            if args == ["sessions", "input", "read", "--stdin"] {
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                reads += 1
                return try JSONSerialization.data(withJSONObject: [
                    "idle": false, "prompt_revision": reads == 1 ? 7 : 8,
                    "steer_turn": reads == 1 ? oldTurn : newTurn,
                    "target": ["subject": data, "generation": generation, "instance": instance]
                ])
            }
            XCTAssertEqual(args, ["sessions", "input", "send", "--stdin"])
            let sent = try JSONDecoder().decode(SentInput.self, from: body)
            sends.append(sent)
            return try JSONSerialization.data(withJSONObject: ["request_id": sent.request_id, "phase": "submitted"])
        }
        let store = try approvalDetail(menuInputs: inputs).store
        defer { store.isPopoverOpen = false }
        let working = session(state: .working, headline: "Reading files")
        store.state.tasks = [working]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [SessionApprovalMount.feature, SessionInput.feature], host: "desk")
        let mount = try XCTUnwrap(store.inputMount(working))
        let editor = inputs.editor(mount)
        let text = "Use the smaller example"
        editor.draft = text
        let frame = NSRect(x: 0, y: 0, width: 360, height: 245)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        let view = menuRow(working, store: store, window: window)
        let expand = try await element("vapor.session.input.expand", in: view)
        XCTAssertTrue(expand.accessibilityPerformPress?() == true)
        let stale = try await element("vapor.session.input.steer", in: view)
        XCTAssertEqual(editor.steerIntent?.steerTurn, oldTurn)

        // The host reports a permission request before the visible button is replaced.
        let waiting = session(state: .waiting, attention: .init(kind: .permission, message: "Review changes", sinceSecs: 18))
        store.state.tasks = [waiting]
        XCTAssertNil(store.inputMount(working))
        XCTAssertTrue(stale.accessibilityPerformPress?() == true)
        let prompt = menuRow(waiting, store: store, window: window)
        _ = try await element("vapor.task.task-3", in: prompt)
        XCTAssertNil(findElement("vapor.session.input.steer", in: prompt))
        XCTAssertNil(findElement("vapor.session.input.send", in: prompt))
        XCTAssertTrue(sends.isEmpty)
        XCTAssertTrue(editor.items.isEmpty)
        XCTAssertEqual(editor.draft, text)

        inputs.expanded = nil
        store.state.tasks = [working]
        let resumed = menuRow(working, store: store, window: window)
        let reopen = try await element("vapor.session.input.expand", in: resumed)
        XCTAssertTrue(reopen.accessibilityPerformPress?() == true)
        // The reused editor can still show the previous offer until the new row reads.
        let steer = try await element("vapor.session.input.steer", in: resumed) {
            editor.steerIntent?.steerTurn == newTurn
        }
        XCTAssertTrue(sends.isEmpty)
        XCTAssertTrue(steer.accessibilityPerformPress?() == true)
        _ = try await element("vapor.session.input.status", in: resumed, text: "Submitted")
        XCTAssertEqual(sends.count, 1)
        let sent = try XCTUnwrap(sends.first)
        XCTAssertEqual(sent.timing, "steer")
        XCTAssertEqual(sent.steer_turn, newTurn)
        XCTAssertEqual(sent.prompt_revision, 8)
        XCTAssertEqual(sent.text, text)
        XCTAssertEqual(sent.target, SessionInput.Target(subject: subject, instance: instance, generation: generation))
        XCTAssertEqual(editor.items.map(\.id), [sent.request_id])
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertNil(store.lastDispatch)
        XCTAssertFalse(window.isVisible)
    }

    func testMenuQueuesBehindLiveWorkAndCanCancelAtAQuestion() async throws {
        let application = NSApplication.shared
        let previous = application.activationPolicy()
        _ = application.setActivationPolicy(.prohibited)
        defer { _ = application.setActivationPolicy(previous) }
        guard application.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen menu") }
        var sent: [String] = []
        var cancelled: [String] = []
        let inputs = SessionInputs { args, body, _ in
            let data = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            if args[2] == "read" {
                let token = String(repeating: "a", count: 32)
                return try JSONSerialization.data(withJSONObject: [
                    "idle": false, "prompt_revision": 8, "target": ["subject": data, "generation": token, "instance": token]
                ])
            }
            let key = try XCTUnwrap(data["request_id"] as? String)
            switch args[2] {
            case "send":
                XCTAssertEqual(data["timing"] as? String, "queue")
                XCTAssertEqual(data["text"] as? String, "Try a smaller example")
                sent.append(key)
            case "cancel": cancelled.append(key)
            case "status": break
            default: XCTFail("Unexpected command")
            }
            return try JSONSerialization.data(withJSONObject: ["request_id": key, "phase": cancelled.isEmpty ? "queued" : "cancelled"])
        }
        let store = try approvalDetail(menuInputs: inputs).store
        defer { store.isPopoverOpen = false }
        let working = session(state: .working, headline: "Reading files")
        store.state.tasks = [working]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [
            "local-session-vapor-approve-v1", "local-session-input-v1"
        ], host: "desk")
        let mount = try XCTUnwrap(store.inputMount(working))
        let editor = inputs.editor(mount)
        editor.draft = "Try a smaller example"
        let frame = NSRect(x: 0, y: 0, width: 300, height: 245)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        let view = menuRow(working, store: store, window: window)
        let row = try await element("vapor.task.task-3", in: view)
        XCTAssertTrue(try XCTUnwrap(row.accessibilityLabel?()).contains("Reading files"))
        let expand = try await element("vapor.session.input.expand", in: view)
        XCTAssertTrue(expand.accessibilityPerformPress?() == true)
        let button = try await element("vapor.session.input.send", in: view)
        let queueField = try XCTUnwrap(SnapshotRenderer.visibleReply(in: view, placeholder: "Queue for the next turn"))
        XCTAssertEqual(attribute("accessibilityPlaceholderValue", of: queueField) as? String, "Queue for the next turn")
        XCTAssertEqual(button.accessibilityLabel?(), "Queue")
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(window.makeFirstResponder(queueField))
        XCTAssertTrue(queueField.isTextOnly)
        XCTAssertEqual(queueField.acceptableDragTypes, [.string])
        VaporComposerTextView.submit(in: window)
        VaporComposerTextView.submit(in: window, onDevice: true)
        func enter(repeatKey: Bool) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: 36))
        }
        queueField.keyDown(with: try enter(repeatKey: true))
        await Task.yield()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(queueField.string, editor.draft)
        queueField.keyDown(with: try enter(repeatKey: false))
        queueField.keyDown(with: try enter(repeatKey: true))
        _ = try await element("vapor.session.input.cancel", in: view)
        XCTAssertNil(findElement("vapor.session.input.check", in: view))
        XCTAssertEqual(sent.count, 1)
        let waiting = session(state: .waiting, attention: .init(kind: .question, message: "Which example?", sinceSecs: 10))
        store.state.tasks = [waiting]
        inputs.expanded = nil
        let question = menuRow(waiting, store: store, window: window)
        let replies = try await element("vapor.session.input.expand", in: question)
        XCTAssertTrue(replies.accessibilityPerformPress?() == true)
        let cancel = try await element("vapor.session.input.cancel", in: question)
        let waitingRow = try await element("vapor.task.task-3", in: question)
        let description = try XCTUnwrap(waitingRow.accessibilityLabel?())
        XCTAssertTrue(description.contains("Which example?"))
        XCTAssertFalse(description.contains("Standard"), "Use the space for the question")
        XCTAssertNil(SnapshotRenderer.visibleReply(in: question, placeholder: "Queue for the next turn"))
        XCTAssertTrue(cancel.accessibilityPerformPress?() == true)
        _ = try await element("vapor.session.input.status", in: question, text: "Cancelled")
        XCTAssertEqual(editor.items.first?.phase, .cancelled)
        XCTAssertEqual(cancelled, sent)
        XCTAssertNil(store.lastDispatch)
    }

    // spec[verify naming.compat.features]
    func testPendingHostUpdateExplainsMissingRepliesOnlyForThisLocalSession() throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.tasks = [detail.task]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        XCTAssertNil(detail.replyGuidance)
        let pending = DaemonFeatures(version: "old", features: [SessionApprovalMount.feature],
                                     updatePending: .init(version: "next"), liveSessions: 1, host: "desk")
        store.daemonFeatures = pending
        XCTAssertNil(detail.inputMount)
        XCTAssertTrue(try XCTUnwrap(detail.replyGuidance).contains("update"))
        for (row, destination) in [(session(rex: "work"), "Rex"), (session(origin: .terminal), "terminal")] {
            store.state.tasks = [row]
            let panel = SessionDetailView(task: row, store: store, model: detail.model)
            XCTAssertTrue(try XCTUnwrap(panel.replyGuidance).contains(destination))
        }
        store.state.tasks = [detail.task]
        detail.model.select("another")
        XCTAssertNil(detail.replyGuidance)
        detail.model.select(detail.task.hostIdentity)
        store.state.tasks = [session(wrapper: "replacement")]
        XCTAssertNil(detail.replyGuidance)
        store.state.tasks = [detail.task]
        store.state.hosts = [host(online: false)]
        XCTAssertNil(detail.replyGuidance)
        store.state.hosts = [host()]
        let pass = session(wrapper: "mission-" + String(repeating: "f", count: 32))
        store.state.tasks = [pass]
        XCTAssertNil(SessionDetailView(task: pass, store: store, model: detail.model).replyGuidance)
        store.state.tasks = [detail.task]
        store.daemonFeatures = .init(version: "old", features: [SessionApprovalMount.feature, SessionInput.feature],
                                     updatePending: pending.updatePending, host: "desk")
        XCTAssertNil(detail.replyGuidance)
        XCTAssertNotNil(detail.inputMount)
    }

    // spec[verify naming.compat.features]
    func testSessionInputRechecksTheHostRowAndCapabilityAcrossVisits() throws {
        let detail = try approvalDetail(), store = detail.store
        store.state.tasks = [detail.task]
        store.state.hosts = [host()]
        store.sessionsLoaded = true
        let supported = DaemonFeatures(version: nil, features: [
            "local-session-vapor-approve-v1", "local-session-input-v1"
        ], host: "desk")
        let older = store.daemonFeatures
        XCTAssertNil(detail.inputMount)
        store.daemonFeatures = supported
        let first = try XCTUnwrap(detail.inputMount)
        let draft = store.sessionInputs.editor(first)
        draft.draft = "Keep this text"
        detail.model.select("another")
        XCTAssertNil(detail.inputMount)
        detail.model.select(detail.task.hostIdentity)
        XCTAssertTrue(store.sessionInputs.editor(try XCTUnwrap(detail.inputMount)) === draft)
        store.daemonFeatures = older
        XCTAssertNil(detail.inputMount)
        store.daemonFeatures = supported
        XCTAssertNotEqual(detail.inputMount, first)
        let second = try XCTUnwrap(detail.inputMount)
        store.connectionModeOverride = .local(try XCTUnwrap(DaemonEndpoint.parse("http://127.0.0.1:29992")))
        XCTAssertNil(detail.inputMount)
        store.connectionModeOverride = .local(.defaultLocal)
        XCTAssertNotEqual(detail.inputMount, second)
        store.state.hosts = [host(), host()]
        XCTAssertNil(detail.inputMount)
        store.state.hosts = [host()]
        store.state.tasks = [detail.task, detail.task]
        XCTAssertNil(detail.inputMount)
        let other = session(wrapper: "another")
        store.state.tasks = [other]
        XCTAssertNil(detail.inputMount)
        XCTAssertTrue(store.sessionInputs.editor(try XCTUnwrap(store.inputMount(other))).draft.isEmpty)
        XCTAssertFalse(session(state: .waiting).acceptsSessionInput)
        let permission = TaskAttention(kind: .permission, message: "Review", sinceSecs: 10)
        XCTAssertFalse(session(state: .working, attention: permission).acceptsSessionInput)
    }

    private func mounted(_ model: SessionApprovalModel, decisions: [ApprovalRecord] = [],
                         size: NSSize = NSSize(width: 320, height: 140)) -> (NSWindow, NSView) {
        let control = SessionApprovalControl(mount: mount, decisions: decisions, current: { true }, model: model)
            .environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: control)
        let frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        return (window, host)
    }

    private func attribute(_ name: String, of element: AnyObject) -> AnyObject? {
        let object = element as? NSObject
        let getter = NSSelectorFromString(name)
        guard object?.responds(to: getter) == true else { return nil }
        return object?.perform(getter)?.takeUnretainedValue()
    }

    private func findElement(_ id: String, in host: NSView, text: String? = nil) -> AnyObject? {
        func find(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == id {
                if text == nil || text == attribute("accessibilityValue", of: element) as? String
                    || text == element.accessibilityLabel?() { return element }
            }
            let children = attribute("accessibilityChildrenInNavigationOrder", of: element) as? NSArray
                ?? attribute("accessibilityChildren", of: element) as? NSArray
            for child in children ?? [] {
                if let found = find(child as AnyObject) { return found }
            }
            return nil
        }
        return find(host)
    }

    private func element(_ id: String, in host: NSView, text: String? = nil,
                         ready: () -> Bool = { true }) async throws -> AnyObject {
        let clock = ContinuousClock()
        let timeout = clock.now + .seconds(3)
        while clock.now < timeout {
            host.layoutSubtreeIfNeeded()
            if ready(), let found = findElement(id, in: host, text: text) { return found }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(ready() ? findElement(id, in: host, text: text) : nil, id)
    }
}
