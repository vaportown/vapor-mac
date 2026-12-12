// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionApprovalControlTests: XCTestCase {
    @MainActor
    private final class DelayedRead {
        var next: Data?
        var pending: CheckedContinuation<Data, Never>?
    }

    private let subject = SessionApprovalSubject(hostID: "desk", taskID: "task-3", createdAtSecs: 17, sessionID: "wrapper-1")
    private var mount: SessionApprovalMount { .init(subject: subject, pid: 1024) }

    private func response(revision: Int, enabled: Bool, applied: Bool, session: String = "wrapper-1",
                          instance: String = String(repeating: "b", count: 32), permissions: String = "off") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "subject": ["host_id": "desk", "task_id": "task-3", "created_at_secs": 17, "session_id": session],
            "instance": instance, "revision": revision, "enabled": enabled, "applied": applied,
            "limits": ["permissions": permissions, "launch_questions": true, "transient_retries": false]
        ])
    }

    func testControlRequiresTheCurrentHostWrapperAndManagedPersonConnection() {
        let features = DaemonFeatures(version: "fixture", features: ["local-session-vapor-approve-v1"], host: "desk")
        let task = TaskRecord(id: "task-3", prompt: "", title: "", provider: .codex, cwd: "/fixture",
                              project: "fixture", rexSession: "", sessionId: "wrapper-1", pid: 1024,
                              state: .idle, headline: "", createdAtSecs: 17, updatedAtSecs: 18, hostId: "desk")
        XCTAssertEqual(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: [task]), mount)
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: false, currentTasks: [task]))
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: []))
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: .init(version: "older", features: [], host: "desk"), managed: true, currentTasks: [task]))
        var other = task
        other.hostId = "other"
        XCTAssertNil(SessionApprovalMount.selected(task: task, features: features, managed: true, currentTasks: [other]))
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

    private func mounted(_ model: SessionApprovalModel, decisions: [ApprovalRecord] = []) -> (NSWindow, NSView) {
        let control = SessionApprovalControl(mount: mount, decisions: decisions, current: { true }, model: model)
            .environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: control)
        let frame = NSRect(x: 0, y: 0, width: 320, height: 140)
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

    private func element(_ id: String, in host: NSView) async throws -> AnyObject {
        func find(_ element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == id { return element }
            let children = attribute("accessibilityChildrenInNavigationOrder", of: element) as? NSArray
                ?? attribute("accessibilityChildren", of: element) as? NSArray
            for child in children ?? [] {
                if let found = find(child as AnyObject) { return found }
            }
            return nil
        }
        let clock = ContinuousClock()
        let timeout = clock.now + .seconds(3)
        while clock.now < timeout {
            host.layoutSubtreeIfNeeded()
            if let found = find(host) { return found }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(find(host), id)
    }
}
