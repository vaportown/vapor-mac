// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import os
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

private let requestID = "ntf_fixture1"
private struct FormFixture {
    static func approval(generation: Int = 0, kind: String = "approval", path: String = "mailbox",
                         action: String = "allow_once", surface: String = "mac", body: String = "Read **logs**",
                         session: String = "existing-session", resolved: Bool = false,
                         expires: Date? = nil) throws -> NotificationFormRecord {
        var json: [String: Any] = ["id": requestID, "title": "Review build", "body": body,
            "updated": "2026-12-11T00:00:0\(generation).000Z", "session_id": session,
            "state": resolved ? "resolved" : "open",
            "request": ["answer_path": path, "answer": ["kind": kind],
                        "actions": [["id": action, "label": "Allow once", "surfaces": [surface]]]]]
        if let expires, var request = json["request"] as? [String: Any] {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            request["expires"] = formatter.string(from: expires)
            json["request"] = request
        }
        if resolved { json["resolution"] = ["reason": "answered", "action": action] }
        return try JSONDecoder().decode(NotificationFormRecord.self, from: JSONSerialization.data(withJSONObject: json))
    }

    static func record(id: String = requestID, generation: Int = 0, resolved: String? = nil,
                       surface: [String] = [], path: String = "mailbox", body: String? = nil) throws -> NotificationFormRecord {
        var json: [String: Any] = ["id": id, "title": "Select a **synthetic** `target`", "state": resolved == nil ? "open" : "resolved",
            "updated": "2026-12-11T00:00:0\(generation).000Z", "session_id": "existing-session", "mission_id": "fixture-mission",
            "request": ["answer_path": path, "actions": [["id": "choose", "label": "Choose target", "surfaces": surface]],
                        "answer": ["kind": "choice", "options": ["Storage", "Renderer"]]]]
        json["body"] = body
        if let resolved { json["resolution"] = ["reason": "answered", "action": "choose", "value": resolved] }
        return try JSONDecoder().decode(NotificationFormRecord.self, from: JSONSerialization.data(withJSONObject: json))
    }
}

private actor FormFixtureHost {
    var record: NotificationFormRecord
    var writes: [String] = []
    var reads = 0
    var loseBefore = false
    var loseAfter = false
    init(_ record: NotificationFormRecord) { self.record = record }
    func update(_ record: NotificationFormRecord) { self.record = record }
    func fail(before: Bool) { loseBefore = before; loseAfter = !before }
    func show(_ id: String) throws -> NotificationFormRecord {
        reads += 1
        guard id == record.id else { throw CocoaError(.fileNoSuchFile) }
        return record
    }
    func answer(_ id: String, _ answer: NotificationFormSubmission) throws -> NotificationFormRecord {
        writes.append(answer.request_id)
        if loseBefore { loseBefore = false; throw URLError(.timedOut) }
        if record.state != .resolved, record.updated == answer.seen_updated {
            if record.request?.answer?.kind == "approval" {
                record = try FormFixture.approval(generation: 1, action: answer.action, resolved: true)
            } else {
                record = try FormFixture.record(id: id, resolved: answer.value?.display ?? "")
            }
        }
        if loseAfter { loseAfter = false; throw URLError(.networkConnectionLost) }
        return record
    }
    nonisolated func access(surface: String = "mac") -> NotificationFormAccess {
        NotificationFormAccess(host: "fixture", mountID: "device-" + surface, surface: surface, receiptKey: { _ in String(repeating: "c", count: 32) },
                               show: { try await self.show($0) }, answer: { try await self.answer($0, $1) })
    }
}

@MainActor
final class NotificationFormTests: XCTestCase {
    func testQuestionRowsObserveOnlyChangesToTheirSession() throws {
        let list = SessionRequestList()
        let data = Data(#"{"id":"ntf_fixture1","title":"Test","session_id":"a","updated":"2026-12-11T00:00:00.000Z"}"#.utf8)
        let row = try JSONDecoder().decode(NotificationFormList.Item.self, from: data)
        let a = Data("a".utf8), b = Data("b".utf8)
        let changed = OSAllocatedUnfairLock(initialState: 0)
        func observe(_ key: Data) {
            withObservationTracking {
                _ = list[row: key]
            } onChange: {
                changed.withLock { $0 += 1 }
            }
        }
        observe(a)
        observe(b)
        list.publish([a: [row]])
        XCTAssertEqual(changed.withLock { $0 }, 1)
        observe(a)
        list.publish([a: [row]])
        XCTAssertEqual(changed.withLock { $0 }, 1)
        list.publish([:])
        XCTAssertEqual(changed.withLock { $0 }, 2)
        XCTAssertTrue(list[row: a].isEmpty)
    }

    // spec[verify notification.needs-you.declared]
    func testSessionApprovalPointsToRequestsAndKeepsTheNextQuestion() async throws {
        let page = try JSONDecoder().decode(NotificationFormList.self, from: Data(#"""
        {"needs_you":2,"items":[
            {"id":"ntf_approval","title":"Review build","session_id":"existing-session","updated":"2026-12-11T00:00:00.000Z"},
            {"id":"ntf_fixture1","title":"Pick a target","session_id":"existing-session","updated":"2026-12-11T00:00:00.000Z"}]}
        """#.utf8))
        let approval = try JSONDecoder().decode(NotificationFormRecord.self, from: Data(#"""
        {"id":"ntf_approval","title":"Review build","session_id":"existing-session","updated":"2026-12-11T00:00:00.000Z",
         "state":"open","request":{"answer_path":"mailbox","answer":{"kind":"approval"},
         "actions":[{"id":"allow_once","label":"Allow once","surfaces":["mac"]}]}}
        """#.utf8))
        let access = NotificationFormAccess(host: "desk", mountID: "mac", surface: "mac",
            receiptKey: { _ in "unused" }, list: { _ in page }, show: { id in
                if id == approval.id { return approval }
                return try FormFixture.record(id: id)
            }, answer: { _, _ in XCTFail("Reading a request must not answer it."); throw CocoaError(.userCancelled) })
        let list = SessionRequestList()
        let watch = Task { await list.watch(access) }
        defer { watch.cancel() }
        let key = Data("existing-session".utf8)
        let limit = ContinuousClock.now + .seconds(2)
        while list[row: key].isEmpty && ContinuousClock.now < limit { await Task.yield() }
        let rows = list[row: key]
        XCTAssertEqual(rows.map(\.id), ["ntf_approval", requestID])
        let first = try XCTUnwrap(rows.first)
        let last = try XCTUnwrap(rows.last)
        let scoped = try XCTUnwrap(access.question(first, taskID: "existing-session") { true })
        let sibling = try XCTUnwrap(access.question(last, taskID: "existing-session") { true })
        let display = NotificationFormDisplay()
        await display.read(first.id, access: scoped)
        XCTAssertEqual(display.phase, .unavailable)
        XCTAssertNil(display.record)
        await display.read(last.id, access: sibling)
        XCTAssertEqual(display.record?.actions(for: "mac").map(\.id), ["choose"])
        await display.read(first.id, access: access)
        XCTAssertEqual(display.record?.actions(for: "mac").map(\.id), ["allow_once"])
        let root = NotificationFormView(access: scoped, notificationID: first.id)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 284, height: 430)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        hosting.frame = rect
        defer { window.contentView = nil }
        _ = try await control("Check Requests in the Vapor menu.", in: hosting)
    }

    private func sessionAccess(_ fixture: FormFixtureHost, changes: NotificationFormAccess.Changes? = nil) throws -> NotificationFormAccess {
        let item = try JSONDecoder().decode(NotificationFormList.Item.self, from: Data(
            #"{"id":"ntf_fixture1","title":"Review build","session_id":"existing-session","updated":"2026-12-11T00:00:00.000Z"}"#.utf8))
        let owner = NotificationFormAccess(host: "desk", mountID: "local", surface: "mac",
            receiptKey: { _ in String(repeating: "a", count: 32) }, list: { _ in throw CocoaError(.userCancelled) },
            show: { try await fixture.show($0) }, answer: { try await fixture.answer($0, $1) })
        XCTAssertNil(fixture.access().sessionRequest(item, taskID: "existing-session") { true })
        let local = changes.map { owner.observing(UUID(), changes: $0) } ?? owner
        let scoped = try XCTUnwrap(local.sessionRequest(item, taskID: "existing-session") { true })
        XCTAssertNil(scoped.list)
        return scoped
    }

    func testReceiptNamesOneTimeDecisionsWithoutRewritingAnswers() throws {
        func label(_ json: String) throws -> String? {
            try JSONDecoder().decode(NotificationFormRecord.Resolution.self, from: Data(json.utf8)).answerLabel
        }
        XCTAssertEqual(try FormFixture.approval(resolved: true).resolution?.answerLabel, "Allowed once")
        XCTAssertEqual(try FormFixture.approval(action: "reject_once", resolved: true).resolution?.answerLabel, "Rejected once")
        XCTAssertEqual(try label(#"{"reason":"answered","text":"allow_once","action":"reply"}"#), "allow_once")
        XCTAssertEqual(try label(#"{"reason":"answered","value":"reject_once","action":"choose"}"#), "reject_once")
        XCTAssertEqual(try label(#"{"reason":"expired","action":"allow_once"}"#), "allow_once")
        XCTAssertNil(try label(#"{"reason":"closed"}"#))
    }

    // spec[verify notification.answer.seen-version] spec[verify needs-you.answer.once]
    // spec[verify session.live.menu] spec[verify session.live.window]
    func testLocalSessionReviewsOneDeclaredApprovalAndRecoversTheAnswer() async throws {
        let original = try FormFixture.approval()
        let fixture = FormFixtureHost(original)
        let access = try sessionAccess(fixture)
        let id = original.id
        let display = NotificationFormDisplay()
        await display.read(id, access: access)
        XCTAssertEqual(display.phase, .current)
        XCTAssertEqual(display.record?.actions(for: "mac").map(\.id), ["allow_once"])
        let input = try XCTUnwrap(NotificationFormSubmission(record: original, access: access, action: "allow_once"))
        for changed in try [FormFixture.approval(generation: 1), FormFixture.approval(kind: "text"),
                            FormFixture.approval(action: "allow_always"), FormFixture.approval(surface: "ios"),
                            FormFixture.approval(path: "keys"), FormFixture.approval(session: "another"),
                            FormFixture.approval(body: "Review a different build")] {
            await fixture.update(changed)
            do {
                _ = try await access.answer(id, input)
                XCTFail("An offer changed before the person confirmed it.")
            } catch {}
        }
        let early = await fixture.writes
        XCTAssertTrue(early.isEmpty)
        await fixture.update(original)
        await fixture.fail(before: false)
        await display.submit(input, id: id, access: access)
        XCTAssertEqual(display.phase, .unconfirmed)
        await display.read(id, access: access)
        XCTAssertEqual(display.record?.resolution?.action, "allow_once")
        await display.retry(id, access: access)
        let writes = await fixture.writes
        XCTAssertEqual(writes, [input.request_id])
    }

    func testSessionQuestionNeedsTheSameTaskAndTheReviewedGeneration() async throws {
        let original = try FormFixture.record()
        let host = FormFixtureHost(original)
        let item = try JSONDecoder().decode(NotificationFormList.Item.self, from: Data(
            #"{"id":"ntf_fixture1","title":"Test","session_id":"existing-session","updated":"2026-12-11T00:00:00.000Z"}"#.utf8))
        let local = NotificationFormAccess(host: "fixture", mountID: "mac", surface: "mac",
            receiptKey: { _ in String(repeating: "c", count: 32) }, list: { _ in throw CocoaError(.userCancelled) },
            show: { try await host.show($0) }, answer: { try await host.answer($0, $1) })
        XCTAssertNil(local.question(item, taskID: "different") { true })
        let active = try XCTUnwrap(local.question(item, taskID: "existing-session") { true })
        let departed = try XCTUnwrap(local.question(item, taskID: "existing-session") { false })
        let input = try XCTUnwrap(NotificationFormSubmission(record: original, access: active,
                                                              action: "choose", value: .single("Renderer")))
        let display = NotificationFormDisplay()
        await display.read(item.id, access: departed)
        XCTAssertEqual(display.phase, .unavailable)
        await display.read(item.id, access: active)
        XCTAssertEqual(display.phase, .current)
        try await host.update(FormFixture.record(generation: 1))
        await display.submit(input, id: item.id, access: active)
        XCTAssertEqual(display.phase, .unconfirmed)
        let early = await host.writes
        XCTAssertTrue(early.isEmpty)
        await host.update(original)
        let settled = try await active.answer(item.id, input)
        XCTAssertEqual(settled.resolution?.value, .single("Renderer"))
        let writes = await host.writes
        XCTAssertEqual(writes, [input.request_id])
    }

    func testReviewedAnswerStaysWithItsRequestAndConnection() async throws {
        let original = try FormFixture.record()
        let other = try FormFixture.record(id: "ntf_other")
        XCTAssertEqual(original.updated, other.updated)
        let host = FormFixtureHost(other)
        let access = host.access()
        let reviewed = try XCTUnwrap(NotificationFormSubmission(record: original, access: access, action: "choose", value: .single("Storage")))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(reviewed)) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["host_id", "request_id", "seen_updated", "action", "value"])

        let display = NotificationFormDisplay()
        await display.read(other.id, access: access)
        await display.submit(reviewed, id: other.id, access: access)
        XCTAssertEqual(display.phase, .current)
        XCTAssertEqual(display.record?.state, .open)

        func destination(_ mount: String, _ surface: String) -> NotificationFormAccess {
            NotificationFormAccess(host: access.host, mountID: mount, surface: surface,
                receiptKey: { _ in String(repeating: "c", count: 32) },
                show: { try await host.show($0) }, answer: { try await host.answer($0, $1) })
        }
        let replacement = destination("new-device", access.surface)
        let phone = destination(access.mountID, "ios")
        for (destination, id) in [(access, other.id), (replacement, original.id), (phone, original.id)] {
            do {
                _ = try await destination.answer(id, reviewed)
                XCTFail("A reviewed answer reached a different request or connection.")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadCorruptFile)
            }
        }
        await host.update(original)
        await display.read(original.id, access: replacement)
        await display.submit(reviewed, id: original.id, access: access)
        XCTAssertEqual(display.record?.state, .open)
        let rejected = await host.writes
        XCTAssertTrue(rejected.isEmpty)

        let accepted = try await access.answer(original.id, reviewed)
        XCTAssertEqual(accepted.resolution?.value, .single("Storage"))
        let writes = await host.writes
        XCTAssertEqual(writes, [reviewed.request_id])
    }

    func testReenteringSameAuthorizedAnswerAfterRelaunchReusesOnlyItsOriginalID() throws {
        let suite = "town.vapor.tests.notification-form." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let record = try FormFixture.record()
        XCTAssertEqual(record.mission_id, "fixture-mission")
        func reopened(_ mount: String = "mac") -> NotificationFormAccess {
            NotificationFormAccess(host: "studio", mountID: mount, surface: "mac", receiptKey: NotificationFormAccess.deviceReceiptKey(defaults: defaults),
                                   show: { _ in throw CocoaError(.fileNoSuchFile) }, answer: { _, _ in throw CocoaError(.fileNoSuchFile) })
        }
        func id(_ record: NotificationFormRecord, _ access: NotificationFormAccess, _ option: String = "Storage") throws -> String {
            try XCTUnwrap(NotificationFormSubmission(record: record, access: access, action: "choose", value: .single(option))).request_id
        }
        let original = try id(record, reopened())
        XCTAssertEqual(try id(record, reopened()), original)
        XCTAssertNotEqual(try id(record, reopened(), "Renderer"), original)
        XCTAssertNotEqual(try id(record, reopened("other-device")), original)
        XCTAssertNotEqual(try id(FormFixture.record(generation: 1), reopened()), original)
        let persisted = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertEqual(Set(persisted.keys), ["notificationForm.receiptSalt.v1"])
        XCTAssertEqual((persisted.values.first as? Data)?.count, 32)
    }

    private func find(_ identifier: String, in hosting: NSView) -> NSObject? {
        var seen = Set<ObjectIdentifier>()
        func visit(_ item: NSObject) -> NSObject? {
            guard seen.count < 512, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
            if (item as AnyObject).accessibilityIdentifier?() == identifier ||
                (item as AnyObject).accessibilityLabel?() == identifier { return item }
            if item.responds(to: NSSelectorFromString("accessibilityValue")),
               item.value(forKey: "accessibilityValue") as? String == identifier { return item }
            for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                let selector = NSSelectorFromString(name)
                guard item.responds(to: selector), let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                for case let child as NSObject in children { if let found = visit(child) { return found } }
            }
            return nil
        }
        return visit(hosting)
    }

    private func control(_ identifier: String, in hosting: NSView) async throws -> NSObject {
        let until = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < until {
            hosting.layoutSubtreeIfNeeded()
            if let node = find(identifier, in: hosting) { return node }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try XCTUnwrap(find(identifier, in: hosting), identifier)
    }

    // spec[verify markdown.rich.shared]
    func testSessionDetailFormatsAQuestionButKeepsThePermissionLiteral() async throws {
        let message = "Review **one** target."
        for kind in [AttentionKind.permission, .question] {
            let task = TaskRecord(id: "task", prompt: "Check a file", title: "Review", provider: .codex, cwd: "/test", project: "reader",
                                  rexSession: "", rexWindow: "", rexBlock: "", accountId: "fixture", sessionId: "s",
                                  state: .waiting, headline: "Waiting", createdAtSecs: 1, updatedAtSecs: 2,
                                  attention: TaskAttention(kind: kind, message: message, sinceSecs: 2))
            let store = SnapshotRenderer.makeStore(nowSecs: 1_000, tasks: [task])
            let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in
                model.compactLayout = true
                model.select(task.hostIdentity, store: store, pushCompactDetail: true)
            }
            let rect = NSRect(x: 0, y: 0, width: 400, height: 640)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            let hosting = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            hosting.sizingOptions = []
            window.contentView = hosting
            hosting.frame = rect
            defer { window.contentView = nil }
            _ = try await control(kind == .question ? "Review one target." : message, in: hosting)
        }
    }

    func testShortListFillsTheViewportWithOlderRequestsWithoutOpeningOrAnsweringThem() async throws {
        let access = NotificationFormAccess(host: "fixture", mountID: "mac", surface: "mac",
            receiptKey: { _ in String(repeating: "d", count: 32) }, list: { before in
                let id = before == nil ? "ntf_newest" : "ntf_oldest"
                guard before == nil || before == "ntf_newest" else { throw CocoaError(.fileReadCorruptFile) }
                var page: [String: Any] = ["needs_you": 2, "items": [["id": id, "title": "Synthetic question", "updated": "2026-12-11T00:00:00.000Z"]]]
                if before == nil { page["next_before"] = id }
                return try JSONDecoder().decode(NotificationFormList.self, from: JSONSerialization.data(withJSONObject: page))
            }, show: { try FormFixture.record(id: $0) }, answer: { _, _ in throw CocoaError(.userCancelled) })
        let root = NeedsYouForms(access: access).environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: 440, height: 430)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let hosted = NSHostingView(rootView: root)
        window.contentView = hosted
        hosted.frame = rect
        defer { window.contentView = nil }
        _ = try await control("notification-row-ntf_newest", in: hosted)
        _ = try await control("notification-row-ntf_oldest", in: hosted)
        _ = try await control("notification-row-ntf_newest", in: hosted)
    }

    private func mountForm(_ fixture: FormFixtureHost, width: CGFloat, access: NotificationFormAccess? = nil) -> (NSWindow, NSView) {
        let root = NotificationFormView(access: access ?? fixture.access(), notificationID: requestID)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        let rect = NSRect(x: 0, y: 0, width: width, height: 570)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        hosting.frame = rect
        return (window, hosting)
    }

    func testDecodedDeadlinePreservesReceiptTextAndChecksTimeOnEachUse() throws {
        func request(_ expires: Any?) throws -> NotificationFormRecord {
            var fields: [String: Any] = ["answer_path": "mailbox",
                "actions": [["id": "reject_once", "label": "Reject once"]]]
            fields["expires"] = expires
            let row: [String: Any] = ["id": requestID, "title": "Review", "state": "open",
                                      "updated": "first", "request": fields]
            return try JSONDecoder().decode(NotificationFormRecord.self, from: JSONSerialization.data(withJSONObject: row))
        }
        let raw = "2026-01-01T00:00:00.000+00:00"
        let deadline = Date(timeIntervalSince1970: 1_767_225_600)
        let timed = try request(raw)
        XCTAssertEqual(timed.request?.expires, raw)
        XCTAssertEqual(timed.answerDeadline, deadline)
        for surface in ["mac", "ios"] {
            XCTAssertEqual(timed.actions(for: surface, now: deadline.addingTimeInterval(-1)).count, 1)
            XCTAssertTrue(timed.actions(for: surface, now: deadline).isEmpty)
            XCTAssertTrue(timed.actions(for: surface, now: deadline.addingTimeInterval(1)).isEmpty)
            XCTAssertEqual(try request(nil).actions(for: surface).count, 1)
            XCTAssertEqual(try request(NSNull()).actions(for: surface).count, 1)
            XCTAssertTrue(try request("invalid").actions(for: surface).isEmpty)
        }
        XCTAssertThrowsError(try request(1))
    }

    func testClockCorrectionReschedulesOnlyTheActiveReview() throws {
        let deadline = Date(timeIntervalSince1970: 2_000_000_000)
        var clock = NotificationFormClock()
        XCTAssertNil(clock.wake(for: nil))
        let first = try XCTUnwrap(clock.wake(for: deadline))
        XCTAssertEqual(first, clock.wake(for: deadline))
        clock.check(first, at: deadline.addingTimeInterval(-3_600))
        let revised = try XCTUnwrap(clock.wake(for: deadline))
        XCTAssertNotEqual(first, revised)
        clock.check(first, at: deadline.addingTimeInterval(1))
        XCTAssertNil(clock.elapsed)
        XCTAssertEqual(revised, clock.wake(for: deadline))
        clock.check(revised, at: deadline)
        XCTAssertEqual(clock.elapsed, deadline)
        XCTAssertNil(clock.wake(for: deadline))
    }

    func testForwardClockJumpRetiresReviewAndRollbackCannotReopenIt() throws {
        let deadline = Date(timeIntervalSince1970: 2_000_000_000)
        var clock = NotificationFormClock()
        let initial = try XCTUnwrap(clock.wake(for: deadline))
        clock.check(initial, at: deadline.addingTimeInterval(3_600))
        clock.check(initial, at: deadline.addingTimeInterval(-3_600))
        XCTAssertNil(clock.wake(for: deadline))
        XCTAssertNotNil(clock.wake(for: deadline.addingTimeInterval(7_200)))
    }

    func testDeadlineRetiresReviewBeforeTheNextHostEvent() async throws {
        let deadline = Date().addingTimeInterval(3)
        let fixture = try FormFixtureHost(FormFixture.approval(expires: deadline))
        let (changes, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let scoped = try sessionAccess(fixture, changes: { id in
            XCTAssertEqual(id, requestID)
            signal.yield(())
            return changes
        })
        let (window, hosting) = mountForm(fixture, width: 320, access: scoped)
        defer { window.contentView = nil }
        let choose = try await control("notification-form-allow_once", in: hosting)
        XCTAssertTrue((choose as AnyObject).accessibilityPerformPress?() == true)
        _ = try await control("notification-form-confirm", in: hosting)
        XCTAssertLessThan(Date(), deadline)
        let timeout = ContinuousClock.now + .seconds(6)
        while find("notification-form-confirm", in: hosting) != nil && ContinuousClock.now < timeout {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(find("notification-form-confirm", in: hosting))
        XCTAssertNotNil(find("notification-form-closed", in: hosting))
        XCTAssertNil(find("notification-form-disposition", in: hosting))
        let initial = await fixture.reads
        XCTAssertEqual(initial, 1)
        await fixture.update(try FormFixture.approval(action: "reject_once", resolved: true, expires: deadline))
        signal.yield(())
        _ = try await control("Rejected once", in: hosting)
        let reads = await fixture.reads, writes = await fixture.writes
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(writes.isEmpty)
    }

    func testBackgroundDetachesReaderAndForegroundChecksThePeerAnswer() async throws {
        let fixture = try FormFixtureHost(FormFixture.approval())
        let closed = OSAllocatedUnfairLock(initialState: 0)
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let scoped = try sessionAccess(fixture, changes: { id in
            XCTAssertEqual(id, requestID)
            opened.withLock { $0 += 1 }
            return AsyncStream { signal in
                signal.onTermination = { _ in closed.withLock { $0 += 1 } }
                signal.yield(())
            }
        })
        func editor(_ phase: ScenePhase) -> some View {
            NotificationFormView(access: scoped, notificationID: requestID)
                .environment(\.accessibilityEnabled, true).environment(\.scenePhase, phase)
        }
        let rect = NSRect(x: 0, y: 0, width: 320, height: 570)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: editor(.active))
        window.contentView = hosting
        hosting.frame = rect
        defer { window.contentView = nil }
        let choose = try await control("notification-form-allow_once", in: hosting)
        XCTAssertTrue((choose as AnyObject).accessibilityPerformPress?() == true)
        _ = try await control("notification-form-confirm", in: hosting)
        hosting.rootView = editor(.background)
        let deadline = ContinuousClock.now + .seconds(3)
        while closed.withLock({ $0 }) == 0 && ContinuousClock.now < deadline {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(opened.withLock { $0 }, 1)
        XCTAssertEqual(closed.withLock { $0 }, 1)
        await fixture.update(try FormFixture.approval(generation: 1, action: "reject_once", resolved: true))
        hosting.rootView = editor(.active)
        _ = try await control("Rejected once", in: hosting)
        XCTAssertEqual(opened.withLock { $0 }, 2)
        let writes = await fixture.writes
        XCTAssertTrue(writes.isEmpty)
    }

    // spec[verify notification.needs-you.declared]
    func testPeerAnswerRetiresAnUnsentReviewWithoutSubmitting() async throws {
        let fixture = try FormFixtureHost(FormFixture.approval())
        let (changes, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let scoped = try sessionAccess(fixture, changes: { id in
            XCTAssertEqual(id, requestID)
            signal.yield(())
            return changes
        })
        let (window, hosting) = mountForm(fixture, width: 320, access: scoped)
        defer { window.contentView = nil }
        let choose = try await control("notification-form-allow_once", in: hosting)
        XCTAssertTrue((choose as AnyObject).accessibilityPerformPress?() == true)
        _ = try await control("notification-form-confirm", in: hosting)
        await fixture.update(try FormFixture.approval(generation: 1, action: "reject_once", resolved: true))
        signal.yield(())
        _ = try await control("notification-form-disposition", in: hosting)
        _ = try await control("Rejected once", in: hosting)
        let reads = await fixture.reads, writes = await fixture.writes
        XCTAssertEqual(reads, 2)
        XCTAssertTrue(writes.isEmpty)
    }

    // spec[verify notification.needs-you.declared]
    func testSessionApprovalNeedsASecondPressAndCanBeCancelled() async throws {
        for width: CGFloat in [284, 620] {
            let fixture = try FormFixtureHost(FormFixture.approval())
            let (window, hosting) = try mountForm(fixture, width: width, access: sessionAccess(fixture))
            defer { window.contentView = nil }
            for name in ["allow_once", "cancel", "allow_once", "confirm"] {
                let button = try await control("notification-form-" + name, in: hosting)
                let writes = await fixture.writes
                XCTAssertTrue(writes.isEmpty)
                XCTAssertTrue((button as AnyObject).accessibilityPerformPress?() == true)
            }
            _ = try await control("notification-form-disposition", in: hosting)
            let writes = await fixture.writes
            XCTAssertEqual(writes.count, 1)
        }
    }

    // spec[verify markdown.rich.shared]
    func testApprovalKeepsCommandPunctuationInTitleBodyAndDetail() async throws {
        for kind in ["approval", "text"] {
            let data = Data(#"""
            {"id":"ntf_fixture1","title":"Allow `build`?","body":"Read `*.txt`","detail":"Match `**`",
             "state":"open","updated":"2026-12-11T00:00:00.000Z",
             "request":{"answer_path":"mailbox","answer":{"kind":"\#(kind)"},"actions":[{"id":"allow_once","label":"Allow once"}]}}
            """#.utf8)
            let fixture = try FormFixtureHost(JSONDecoder().decode(NotificationFormRecord.self, from: data))
            let (window, hosting) = mountForm(fixture, width: 284)
            defer { window.contentView = nil }
            for text in ["Allow `build`?", "Read `*.txt`", "Match `**`"] {
                _ = try await control(text, in: hosting)
            }
            let writes = await fixture.writes
            XCTAssertTrue(writes.isEmpty)
        }
    }

    // spec[verify markdown.rich.shared]
    func testMountedMacFormReviewsExactMissionThenConfirmsOneAnswer() async throws {
        let fixture = try FormFixtureHost(FormFixture.record(body: "Review **one** target."))
        let (window, hosting) = mountForm(fixture, width: 395)
        defer { window.contentView = nil }
        _ = try await control("Select a synthetic target", in: hosting)
        _ = try await control("Review one target.", in: hosting)
        for id in ["notification-form-option-0", "notification-form-choose"] {
            let control = try await control(id, in: hosting)
            XCTAssertTrue((control as AnyObject).accessibilityPerformPress?() == true)
        }
        let recipient = try await control("notification-form-recipient", in: hosting)
        let witness = ["accessibilityLabel", "accessibilityValue"].compactMap { name -> String? in
            let selector = NSSelectorFromString(name)
            guard recipient.responds(to: selector) else { return nil }
            return recipient.perform(selector)?.takeUnretainedValue() as? String
        }.joined(separator: " ")
        XCTAssertTrue(witness.contains("fixture-mission"))
        let cancel = try await control("notification-form-cancel", in: hosting)
        let initial = try await control("notification-form-confirm", in: hosting)
        let sendFrame = try XCTUnwrap((initial as AnyObject).accessibilityFrame?())
        let cancelFrame = try XCTUnwrap((cancel as AnyObject).accessibilityFrame?())
        XCTAssertEqual(cancelFrame.midY, sendFrame.midY, accuracy: 1)
        XCTAssertLessThanOrEqual(cancelFrame.maxX, sendFrame.minX)
        XCTAssertTrue((cancel as AnyObject).accessibilityPerformPress?() == true)
        let choose = try await control("notification-form-choose", in: hosting)
        XCTAssertTrue((choose as AnyObject).accessibilityPerformPress?() == true)
        let before = await fixture.writes
        XCTAssertEqual(before, [])
        let confirm = try await control("notification-form-confirm", in: hosting)
        XCTAssertTrue((confirm as AnyObject).accessibilityPerformPress?() == true)
        _ = try await control("notification-form-disposition", in: hosting)
        let after = await fixture.writes
        XCTAssertEqual(after.count, 1)
    }

    func testTwoDevicesRecoverFirstAnswerAcrossLostReplyWithoutAnotherWrite() async throws {
        let host = try FormFixtureHost(FormFixture.record())
        let mac = NotificationFormDisplay(), phone = NotificationFormDisplay()
        let local = host.access(), paired = host.access(surface: "ios")
        await mac.read(requestID, access: local)
        await phone.read(requestID, access: paired)
        let initial = try XCTUnwrap(mac.record)
        let first = try XCTUnwrap(NotificationFormSubmission(record: initial, access: local, action: "choose", value: .single("Storage")))
        let second = try XCTUnwrap(NotificationFormSubmission(record: initial, access: paired, action: "choose", value: .single("Renderer")))
        await host.fail(before: false)
        await mac.submit(first, id: requestID, access: local)
        XCTAssertEqual(mac.phase, .unconfirmed)
        await mac.retry(requestID, access: local)
        let before = await host.writes
        XCTAssertEqual(before, [first.request_id])
        await phone.submit(second, id: requestID, access: paired)
        XCTAssertEqual(phone.record?.resolution?.value, .single("Storage"))
        await mac.read(requestID, access: local)
        XCTAssertEqual(mac.record?.resolution?.value, .single("Storage"))
        XCTAssertEqual(mac.phase, .current)
        await mac.retry(requestID, access: local)
        let after = await host.writes
        XCTAssertEqual(after, [first.request_id, second.request_id])
    }

    func testUncertainAnswerNeedsFreshGenerationAndOriginalIDToRetry() async throws {
        let host = try FormFixtureHost(FormFixture.record())
        let access = host.access(), model = NotificationFormDisplay()
        await model.read(requestID, access: access)
        let initial = try XCTUnwrap(model.record)
        let answer = try XCTUnwrap(NotificationFormSubmission(record: initial, access: access, action: "choose", value: .single("Renderer")))
        await host.fail(before: true)
        await model.submit(answer, id: requestID, access: access)
        await model.retry(requestID, access: access)
        var ids = await host.writes
        XCTAssertEqual(ids, [answer.request_id])
        await model.read(requestID, access: access)
        XCTAssertEqual(model.phase, .retryAvailable)
        await model.retry(requestID, access: access)
        ids = await host.writes
        XCTAssertEqual(ids, [answer.request_id, answer.request_id])
        XCTAssertEqual(model.record?.state, .resolved)

        await host.update(try FormFixture.record(generation: 1))
        await model.read(requestID, access: access)
        await model.submit(answer, id: requestID, access: access)
        ids = await host.writes
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(try FormFixture.record(surface: ["ios"]).actions(for: "mac").isEmpty)
        XCTAssertTrue(try FormFixture.record(path: "keys").actions(for: "mac").isEmpty)
        XCTAssertNil(NotificationFormSubmission(record: initial, access: access, action: "choose", value: .single("Unlisted")))
    }
}
