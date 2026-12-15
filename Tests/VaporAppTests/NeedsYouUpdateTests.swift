// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

private actor RequestHost {
    var failed = false
    var revision = 1
    var writes = 0
    func setFailure(_ value: Bool) { failed = value }
    func replaceRequest() { revision += 1 }
    func page() throws -> NotificationFormList {
        if failed { throw URLError(.timedOut) }
        return try JSONDecoder().decode(NotificationFormList.self, from: Data(#"""
        {"needs_you":1,"items":[{"id":"ntf_one","title":"Choose target","updated":"\#(revision)"}]}
        """#.utf8))
    }
    func read() throws -> NotificationFormRecord {
        if failed { throw URLError(.timedOut) }
        return try JSONDecoder().decode(NotificationFormRecord.self, from: Data(#"""
        {"id":"ntf_one","title":"Choose target","state":"open","updated":"\#(revision)",
         "request":{"answer_path":"mailbox","actions":[{"id":"choose","label":"Choose"}],
           "answer":{"kind":"choice","options":["One","Two"]}}}
        """#.utf8))
    }
    func answer() throws -> NotificationFormRecord { writes += 1; return try read() }
    nonisolated func access() -> NotificationFormAccess {
        NotificationFormAccess(host: "mac", mountID: "fixture", surface: "mac",
            receiptKey: { _ in String(repeating: "c", count: 32) },
            list: { _ in try await self.page() }, show: { _ in try await self.read() },
            answer: { _, _ in try await self.answer() })
    }
}

@MainActor func forumUpdateElement(_ id: String, in root: NSObject) -> AnyObject? {
    var seen = Set<ObjectIdentifier>()
    func visit(_ item: NSObject) -> AnyObject? {
        guard seen.count < 512, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
        if (item as AnyObject).accessibilityIdentifier?() == id || (item as AnyObject).accessibilityLabel?() == id { return item }
        for key in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder"] {
            guard item.responds(to: NSSelectorFromString(key)),
                  let children = item.value(forKey: key) as? NSArray else { continue }
            for case let child as NSObject in children {
                if let found = visit(child) { return found }
            }
        }
        return nil
    }
    return visit(root)
}

@MainActor final class NeedsYouUpdateTests: XCTestCase {
    // spec[verify notification.answer.seen-version]
    func testTemporaryReadFailureKeepsTheQuestionButCannotSendAnOldAnswer() async throws {
        let source = RequestHost()
        let access = source.access()
        let display = NotificationFormDisplay()
        await display.read("ntf_one", access: access)
        let record = try XCTUnwrap(display.record)
        let answer = try XCTUnwrap(NotificationFormSubmission(record: record, access: access, action: "choose", value: .single("Two")))
        await source.setFailure(true)
        await display.read(record.id, access: access, refreshing: true)
        XCTAssertEqual(display.record?.updated, record.updated)
        XCTAssertEqual(display.phase, .unavailable)
        await display.submit(answer, id: record.id, access: access)
        await source.setFailure(false)
        await source.replaceRequest()
        await display.read(record.id, access: access, refreshing: true)
        XCTAssertEqual(display.record?.updated, "2")
        await display.submit(answer, id: record.id, access: access)
        let writes = await source.writes
        XCTAssertEqual(writes, 0)
    }

    func testRefusedReadWithdrawsTheRecord() async throws {
        let source = RequestHost()
        let access = source.access()
        let display = NotificationFormDisplay()
        await display.read("ntf_one", access: access)
        XCTAssertNotNil(display.record)
        let refused = NotificationFormAccess(host: access.host, mountID: access.mountID, surface: access.surface,
            receiptKey: { _ in "" }, show: { _ in throw VaporClientError.httpError(statusCode: 403, message: "Denied") },
            answer: { _, _ in XCTFail(); throw CancellationError() })
        await display.read("ntf_one", access: refused, refreshing: true)
        XCTAssertNil(display.record)
        XCTAssertEqual(display.phase, .unavailable)
    }

    func testAnOldHostCannotSubmitAnAnswerOrPublishALateRead() async throws {
        let selected = OSAllocatedUnfairLock(initialState: true)
        let access = PoolStore.localNotificationForms(host: "mac",
            isCurrent: { selected.withLock { $0 } }, receiptKey: { _ in String(repeating: "c", count: 32) },
            run: { args, _ in
                XCTAssertEqual(args, ["notification", "form", "list", "--stdin"])
                selected.withLock { $0 = false }
                return Data(#"{"needs_you":0,"items":[]}"#.utf8)
            })
        let list = try XCTUnwrap(access.list)
        do {
            _ = try await list(nil)
            XCTFail("The host changed during the read")
        } catch is CancellationError {}
        let record = try await RequestHost().read()
        let input = try XCTUnwrap(NotificationFormSubmission(record: record, access: access, action: "choose", value: .single("Two")))
        do {
            _ = try await access.answer(record.id, input)
            XCTFail("Stale answer")
        } catch is CancellationError {}
    }

    // spec[verify notification.inbox.always] spec[verify notification.answer.seen-version]
    func testResumePreservesTheListAndAReviewedAnswerThroughAnInterruption() async throws {
        _ = NSApplication.shared
        for width in [CGFloat(284), 620] {
            let source = RequestHost()
            func view(_ phase: ScenePhase) -> some View {
                NeedsYouForms(access: source.access())
                    .environment(\.accessibilityEnabled, true).environment(\.scenePhase, phase)
            }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: view(.active))
            host.sizingOptions = []
            window.contentView = host
            func wait(_ id: String, enabled: Bool = true) async throws -> AnyObject {
                let limit = ContinuousClock.now + .seconds(3)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    if let item = forumUpdateElement(id, in: host), item.isAccessibilityEnabled?() == enabled { return item }
                    try await Task.sleep(for: .milliseconds(10))
                } while ContinuousClock.now < limit
                let item = try XCTUnwrap(forumUpdateElement(id, in: host), id)
                XCTAssertEqual(item.isAccessibilityEnabled?(), enabled, id)
                return item
            }
            func press(_ id: String) async throws {
                let item = try await wait(id)
                XCTAssertEqual(item.accessibilityPerformPress?(), true, id)
            }
            func interrupt() async throws {
                host.rootView = view(.background)
                host.layoutSubtreeIfNeeded()
                await Task.yield()
                await source.setFailure(true)
                host.rootView = view(.active)
            }
            let row = "notification-row-ntf_one"
            _ = try await wait(row)
            XCTAssertNil(forumUpdateElement("Refresh", in: host))
            try await interrupt()
            _ = try await wait("notification-forms-retry")
            _ = try await wait(row, enabled: false)
            await source.setFailure(false)
            try await press("notification-forms-retry")
            try await press(row)
            try await press("notification-form-option-1")
            try await press("notification-form-choose")
            _ = try await wait("notification-form-confirm")
            try await interrupt()
            _ = try await wait("notification-form-refresh")
            _ = try await wait("notification-form-confirm", enabled: false)
            _ = try await wait("notification-form-cancel")
            await source.setFailure(false)
            try await press("notification-form-refresh")
            _ = try await wait("notification-form-confirm")
            try await press("notification-form-cancel")
            let writes = await source.writes
            XCTAssertEqual(writes, 0)
            XCTAssertFalse(window.isVisible)
        }
    }
}
