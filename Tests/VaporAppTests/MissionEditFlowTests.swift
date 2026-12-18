// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import os
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporUI
#if DEBUG
@testable import VaporApp
@testable import VaporTabLink
#endif

/// A read of the new definition is the only permitted HTTP operation.
class EditedMissionRead: URLProtocol, @unchecked Sendable {
    enum Response { case saved, interrupted, previous, stale, rewrittenSave, otherProject }
    class func next() -> Response { .saved }
    class func record(saved: Bool) -> Data {
        Data("""
        {"id":"guides","host":"studio","revision":\(saved ? 8 : 7),"status":"paused","pending_wake":false,
         "balance_microfuel":0,"goals":[],"brief":{"title":"Review the guide","project":"Guides","cwd":"/demo",
         "instructions":"\(saved ? "Check the guide." : "Check the links.")","work_class":"routine",
         "daily_microfuel":\(saved ? 8000000 : 12000000),"capacity_microfuel":20000000,"estimate_microfuel":1,
         "wake":{"kind":"interval","next_at_secs":4102444800,"every_secs":\(saved ? 7200 : 3600)}}}
        """.utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard request.httpMethod == "GET", let url = request.url,
              ["/v1/missions/guides", "/v1/missions/guides/passes"].contains(url.path),
              let result = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"]) else {
            XCTFail("Unexpected operation on the Mission")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let data: Data
        if url.path.hasSuffix("/passes") {
            data = Data(#"{"host":"studio","passes":[]}"#.utf8)
        } else {
            guard let record = responseRecord() else { return }
            data = record
        }
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func responseRecord() -> Data? {
        let reply = Self.next()
        switch reply {
        case .interrupted:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return nil
        case .previous:
            return Self.record(saved: false)
        case .stale, .rewrittenSave:
            let changed = String(decoding: Self.record(saved: reply == .rewrittenSave), as: UTF8.self)
            return Data(changed.replacingOccurrences(of: "Review the guide", with: "Stale read").utf8)
        case .otherProject:
            let other = String(decoding: Self.record(saved: true), as: UTF8.self)
            return Data(other.replacingOccurrences(of: "/demo", with: "/elsewhere").utf8)
        case .saved:
            return Self.record(saved: true)
        }
    }
}

private final class DelayedMissionRead: EditedMissionRead, @unchecked Sendable {
    static let replies = OSAllocatedUnfairLock(initialState: [Response]())
    override class func next() -> Response {
        replies.withLock { $0.isEmpty ? .saved : $0.removeFirst() }
    }
}

@MainActor
final class EditSession {
    let original: VaporMission
    let page: MissionWorkspaceModel
    private let session: URLSession
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var draft = "Check the guide every two hours with 8 fuel per day."
    var available = true
    var loseReceipt = false
    var result = "proposal"
    var requests: [[String: Any]] = []
    var onRequest: () -> Void = {}

    init(reader: EditedMissionRead.Type = EditedMissionRead.self) throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [reader]
        session = URLSession(configuration: config)
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        original = try MissionWire.decode(VaporMission.self, from: EditedMissionRead.record(saved: false))
        page = MissionWorkspaceModel(client: client, host: "studio", journal: MissionCommandJournal(root: root))
        page.current = original
        page.rows = [original]
        page.screen = .detail
        page.chatDraft = draft
    }

    func close() {
        page.stop()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: root)
    }

    func replacement(host: String = "studio") -> MissionWorkspaceModel {
        MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal), session: session),
                              host: host, journal: MissionCommandJournal(root: root))
    }

    func source(generation: UInt64 = 1, schedule: MissionConversation.ScheduleShare? = nil) -> MissionConversation {
        MissionConversation(host: "studio", generation: generation, schedule: schedule, available: { self.available }) { args, data in
            if args == ["mission", "chat", "--capabilities"] {
                return Data(#"{"feature":"mission-chat-v1","max_prompt_bytes":4096}"#.utf8)
            }
            if args == ["mission", "edit", "--capabilities"] {
                return Data(#"{"feature":"mission-edit-v1","max_prompt_bytes":4096,"max_microfuel":3000000,"timeout_secs":60}"#.utf8)
            }
            XCTAssertEqual(args, ["mission", "edit", "--json-stdin"])
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            self.requests.append(request)
            self.onRequest()
            let token = try XCTUnwrap(request["request_id"] as? String)
            var response: [String: Any] = [
                "host": "studio", "id": "guides", "revision": 7, "request_id": token, "microfuel": 375_000
            ]
            switch request["action"] as? String {
            case "preview":
                XCTAssertEqual(request["prompt"] as? String, self.draft)
                response["kind"] = self.result
                if self.result == "proposal" {
                    response["proposal_id"] = String(repeating: "2", count: 32)
                    response["status"] = "paused"
                    response["schedule"] = ["kind": "interval", "next_at_secs": 4_102_444_800,
                                             "time_zone": "UTC", "runs": false] as [String: Any]
                    response["changes"] = schedule == nil ? [
                        ["field": "instructions", "before": "Check the links.", "after": "Check the guide."],
                        ["field": "daily_microfuel", "before": "12000000", "after": "8000000"],
                        ["field": "interval_secs", "before": "3600", "after": "7200"]
                    ] : [["field": "interval_secs", "before": "3600", "after": "7200"]]
                }
            case "apply":
                XCTAssertEqual(token, self.requests.first?["request_id"] as? String)
                XCTAssertEqual(request["proposal_id"] as? String, String(repeating: "2", count: 32))
                XCTAssertNil(request["prompt"])
                if self.loseReceipt { throw URLError(.networkConnectionLost) }
                response["kind"] = "applied"
                response["new_revision"] = 8
            default: throw VaporClientError.invalidResponse
            }
            var reply = try JSONSerialization.data(withJSONObject: response)
            reply.append(Data(repeating: 32, count: 65_536 - reply.count))
            reply.append(10)
            return reply
        } open: { _ in XCTFail("An edit must not start a chat"); return false }
    }

    func settle(_ target: MissionWorkspaceModel? = nil) async throws {
        let page = target ?? self.page
        let end = ContinuousClock.now + .seconds(4)
        while page.busy && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(page.busy)
    }

    func preview() async throws -> MissionEditFlow.Offer {
        page.previewEdit(original, source: source())
        page.previewEdit(original, source: source())
        try await settle()
        XCTAssertEqual(requests.count, 1)
        guard case .review(let offer) = page.chatEdit.phase else { throw VaporClientError.invalidResponse }
        return offer
    }
}

#if DEBUG
private struct EditPage: View {
    let page: MissionWorkspaceModel
    let source: MissionConversation

    var body: some View {
        VStack(spacing: 0) {
            MissionPageView(journey: page)
            if let mission = page.current {
                MissionChatFooter(mission: mission, source: source, model: page)
            }
        }
        .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
        .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
    }
}
#endif

final class MissionEditFlowTests: XCTestCase {
    #if DEBUG
    @MainActor func testReviewAndRecoverAtCompactAndWideWidths() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let directory = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        for width in [320, 720] {
            let host = try EditSession()
            defer { host.close() }
            let page = host.page
            host.loseReceipt = width == 320
            let size = CGSize(width: CGFloat(width), height: 570)

            // Keep one offscreen visit alive from draft through confirmation.
            // Detaching the Mission correctly cancels pending work.
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let root = NSHostingView(rootView: EditPage(page: page, source: host.source()))
            root.sizingOptions = []
            root.frame = NSRect(origin: .zero, size: size)
            root.appearance = NSAppearance(named: .darkAqua)
            root.wantsLayer = true
            window.contentView = root
            defer { window.contentView = nil }
            @MainActor func capture(_ stage: String, _ action: String, scroll: Bool = false, press: Bool = true) async throws {
                try await Task.sleep(for: .milliseconds(80))
                root.layoutSubtreeIfNeeded()
                XCTAssertEqual(root.window?.isVisible, false)
                if scroll {
                    _ = try SnapshotRenderer.element(in: root, id: "vapor.mission.edit.revise", enabled: true)
                    if let directory {
                        let first = directory.appendingPathComponent("mission-edit-review-\(width).png")
                        try SnapshotRenderer.writePNG(root, to: first, size: size)
                    }
                    let scroller = try XCTUnwrap(page.editScroll.scrollView)
                    let document = try XCTUnwrap(scroller.documentView)
                    page.editScroll.scrollTo(y: document.bounds.maxY, animated: false)
                    try await Task.sleep(for: .milliseconds(50))
                    let viewport = scroller.contentView.bounds
                    XCTAssertEqual(viewport.minY, max(0, document.bounds.height - viewport.height), accuracy: 1)
                    XCTAssertEqual(document.bounds.height > viewport.height, width == 320)
                }
                let control = try SnapshotRenderer.element(in: root, id: "vapor.mission.edit." + action,
                                                          inScroll: scroll, enabled: true)
                if let directory {
                    let url = directory.appendingPathComponent("mission-edit-\(stage)-\(width).png")
                    try SnapshotRenderer.writePNG(root, to: url, size: size)
                }
                if press { XCTAssertEqual(control.accessibilityPerformPress?(), true) }
            }
            try await capture("chat", "start")
            try await capture("prompt", "preview")
            try await host.settle()
            XCTAssertEqual(host.requests.count, 1)
            XCTAssertEqual(page.current?.revision, 7)
            try await capture("confirm", "save", scroll: true)
            try await host.settle()
            if host.loseReceipt {
                XCTAssertTrue(page.chatEdit.needsCheck)
                try await capture("uncertain", "check")
                try await host.settle()
            }
            XCTAssertEqual(host.requests.count, 2)
            XCTAssertEqual(page.current?.revision, 8)
            XCTAssertEqual(page.current?.status, .paused)
            XCTAssertEqual(page.chatDraft, host.loseReceipt ? host.draft : "")
            try await capture("result", "chat", press: false)
        }
    }
    #endif

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal]
    @MainActor func testPreviewEditsOnlyAfterOneSaveAndReadsThePausedDefinition() async throws {
        let host = try EditSession()
        defer { host.close() }
        let page = host.page
        let offer = try await host.preview()
        XCTAssertEqual(page.current, host.original)
        XCTAssertEqual(page.chatDraft, host.draft)
        XCTAssertTrue(MissionEditLabels.timing(offer.review).contains("Stays paused"))
        XCTAssertTrue(MissionEditLabels.timing(offer.review).contains("2100-01-01 00:00:00 UTC"))
        XCTAssertEqual(MissionEditLabels.value(.daily, "1987654"), "1.987654 fuel")
        XCTAssertEqual(MissionEditLabels.value(.interval, "7200"), "2 hours")
        XCTAssertEqual(MissionEditLabels.value(.interval, "3601"), "3601 seconds")
        let literal = "**literal**\n[read me](file:///demo)"
        XCTAssertEqual(MissionEditLabels.value(.instructions, literal), literal)
        XCTAssertTrue(page.canSaveEdit(offer, record: host.original, source: host.source()))
        page.saveEdit(offer, record: host.original, source: host.source())
        page.saveEdit(offer, record: host.original, source: host.source())
        try await host.settle()
        XCTAssertEqual(host.requests.count, 2)
        XCTAssertEqual(page.current?.revision, 8)
        XCTAssertEqual(page.rows.first, page.current)
        XCTAssertEqual(page.current?.status, .paused)
        XCTAssertEqual(page.current?.brief.dailyMicrofuel, 8_000_000)
        XCTAssertEqual(page.current?.brief.wake.everySecs, 7200)
        XCTAssertEqual(page.current?.brief.instructions, "Check the guide.")
        XCTAssertEqual(page.chatDraft, "")
        XCTAssertEqual(page.chatEdit.message, "Saved. Helper used 0.375 fuel.")
    }

    @MainActor func testUnconfirmedSaveChecksTheMissionWithoutRepeatingEitherCall() async throws {
        let host = try EditSession()
        defer { host.close() }
        host.loseReceipt = true
        let page = host.page
        let offer = try await host.preview()
        page.saveEdit(offer, record: host.original, source: host.source())
        try await host.settle()
        XCTAssertTrue(page.chatEdit.needsCheck)
        XCTAssertTrue(page.chatEdit.message?.contains("0.375 fuel") == true)
        XCTAssertFalse(page.canPreviewEdit(host.original, source: host.source()))
        page.saveEdit(offer, record: host.original, source: host.source())
        page.checkEdit(host.original, source: host.source())
        try await host.settle()
        XCTAssertFalse(page.chatEdit.needsCheck)
        XCTAssertEqual(page.current?.revision, 8)
        XCTAssertEqual(page.chatDraft, host.draft)
        XCTAssertEqual(host.requests.count, 2)
    }

    @MainActor func testInterruptedAndOlderReadsPreserveTheReceiptFloor() async throws {
        let host = try EditSession(reader: DelayedMissionRead.self)
        defer { host.close() }
        let page = host.page
        DelayedMissionRead.replies.withLock { $0 = [.interrupted, .stale, .saved] }
        let offer = try await host.preview()
        page.saveEdit(offer, record: host.original, source: host.source())
        try await host.settle()
        for _ in 0..<2 {
            XCTAssertTrue(page.chatEdit.needsCheck)
            XCTAssertEqual(page.chatEdit.receipt, 8)
            XCTAssertEqual(page.current, host.original)
            XCTAssertFalse(page.rows.contains { $0.brief.title == "Stale read" })
            XCTAssertTrue(page.chatEdit.message?.contains("Reconnect and check again") == true)
            XCTAssertTrue(page.chatEdit.message?.contains("0.375 fuel") == true)
            page.checkEdit(host.original, source: host.source())
            try await host.settle()
        }
        XCTAssertFalse(page.chatEdit.needsCheck)
        XCTAssertEqual(page.current?.revision, 8)
        XCTAssertEqual(page.chatEdit.message, "Saved. Helper used 0.375 fuel.")
        XCTAssertTrue(DelayedMissionRead.replies.withLock { $0.isEmpty })
        XCTAssertEqual(host.requests.count, 2)
    }

    @MainActor func testUnconfirmedEditRestoresOnlyAReadAfterTheWorkspaceIsReplaced() async throws {
        for firstRead in [EditedMissionRead.Response.previous, .saved] {
            let host = try EditSession(reader: DelayedMissionRead.self)
            defer { host.close() }
            let hold = MissionWorkspaceModel.Interruption()
            let page = host.page
            XCTAssertFalse(hold.attach(page))
            host.loseReceipt = true
            let offer = try await host.preview()
            page.saveEdit(offer, record: host.original, source: host.source())
            try await host.settle()
            let attempt = page.chatEdit.id
            hold.detach(page)
            XCTAssertTrue(hold.hasInput)
            XCTAssertTrue(page.chatDraft.isEmpty)
            let reader = host.replacement()
            XCTAssertTrue(hold.attach(reader))
            let rewrite: EditedMissionRead.Response = firstRead == .previous ? .stale : .rewrittenSave
            DelayedMissionRead.replies.withLock { $0 = [firstRead, rewrite, .saved] }
            await hold.recover(reader)
            let verified = try XCTUnwrap(reader.current)
            XCTAssertFalse(hold.hasInput)
            XCTAssertNotEqual(reader.chatEdit.id, attempt)
            XCTAssertTrue(reader.chatEdit.needsCheck)
            XCTAssertNil(reader.chatEdit.receipt)
            XCTAssertTrue(reader.chatEdit.message?.contains("0.375 fuel") == true)
            XCTAssertEqual(reader.chatDraft, host.draft)
            XCTAssertFalse(reader.canPreviewEdit(verified, source: host.source()))
            XCTAssertFalse(reader.canSaveEdit(offer, record: verified, source: host.source()))
            reader.checkEdit(verified, source: host.source(generation: 2))
            try await host.settle(reader)
            XCTAssertTrue(reader.chatEdit.needsCheck)
            XCTAssertTrue(reader.chatEdit.message?.contains("check again") == true)
            XCTAssertEqual(reader.current?.brief.title, verified.brief.title)
            XCTAssertEqual(reader.current?.revision, verified.revision)
            XCTAssertEqual(reader.chatDraft, host.draft)
            XCTAssertEqual(host.requests.count, 2)
            reader.checkEdit(verified, source: host.source(generation: 2))
            try await host.settle(reader)
            XCTAssertFalse(reader.chatEdit.needsCheck)
            XCTAssertTrue(reader.chatEdit.message?.contains("Mission changed") == true)
            XCTAssertEqual(reader.current?.revision, 8)
            XCTAssertTrue(DelayedMissionRead.replies.withLock { $0.isEmpty })
            XCTAssertEqual(host.requests.count, 2)
        }
    }

    @MainActor func testConfirmedSaveSurvivesMissingDraftAndAStaleReconnect() async throws {
        let host = try EditSession(reader: DelayedMissionRead.self)
        defer { host.close() }
        let hold = MissionWorkspaceModel.Interruption()
        let page = host.page
        XCTAssertFalse(hold.attach(page))
        DelayedMissionRead.replies.withLock { $0 = [.interrupted, .previous, .saved, .saved] }
        let offer = try await host.preview()
        page.saveEdit(offer, record: host.original, source: host.source())
        try await host.settle()
        XCTAssertEqual(page.chatEdit.receipt, 8)
        XCTAssertTrue(page.chatDraft.isEmpty)
        XCTAssertTrue(hold.protectsInput)
        hold.detach(page)
        let reader = host.replacement()
        XCTAssertTrue(hold.attach(reader))
        await hold.recover(reader)
        XCTAssertTrue(hold.waiting)
        XCTAssertNil(reader.current)
        XCTAssertTrue(hold.hasInput)
        await hold.recover(reader)
        let verified = try XCTUnwrap(reader.current)
        XCTAssertEqual(verified.revision, 8)
        XCTAssertEqual(reader.chatEdit.receipt, 8)
        XCTAssertTrue(reader.chatDraft.isEmpty)
        XCTAssertFalse(hold.waiting)
        XCTAssertFalse(hold.hasInput)
        reader.checkEdit(verified, source: host.source(generation: 2))
        try await host.settle(reader)
        XCTAssertEqual(reader.chatEdit.message, "Saved. Helper used 0.375 fuel.")
        XCTAssertFalse(reader.chatEdit.needsCheck)
        XCTAssertTrue(DelayedMissionRead.replies.withLock { $0.isEmpty })
        XCTAssertEqual(host.requests.count, 2)
    }

    @MainActor func testChangedHostProjectOrBriefCannotInheritAnInterruptedSave() async throws {
        for (server, reply) in [("other", EditedMissionRead.Response.saved), ("studio", .otherProject), ("studio", .stale)] {
            let host = try EditSession(reader: DelayedMissionRead.self)
            defer { host.close() }
            let hold = MissionWorkspaceModel.Interruption()
            XCTAssertFalse(hold.attach(host.page))
            host.page.chatEdit = MissionEditFlow(phase: .applying, confirmedCost: 375_000)
            hold.detach(host.page)
            let reader = host.replacement(host: server)
            XCTAssertTrue(hold.attach(reader))
            DelayedMissionRead.replies.withLock { $0 = [reply] }
            await hold.recover(reader)
            XCTAssertFalse(hold.hasInput)
            XCTAssertNil(reader.current)
            XCTAssertNil(reader.chatEdit.message)
            XCTAssertTrue(reader.chatDraft.isEmpty)
            XCTAssertNotNil(reader.alert)
            XCTAssertTrue(host.requests.isEmpty)
        }
    }

    @MainActor func testReviewCannotTravelAcrossAConnectionScreenDraftOrDeadline() async throws {
        let host = try EditSession()
        defer { host.close() }
        let page = host.page
        let offer = try await host.preview()
        func canSave() -> Bool { page.canSaveEdit(offer, record: host.original, source: host.source()) }
        XCTAssertFalse(page.canSaveEdit(offer, record: host.original, source: host.source(generation: 2)))
        host.available = false
        XCTAssertFalse(canSave())
        host.available = true
        page.chatDraft += "!"
        XCTAssertFalse(canSave())
        page.chatDraft = host.draft
        XCTAssertTrue(canSave())
        page.screen = .list
        page.screen = .detail
        XCTAssertFalse(canSave())
        page.expireEdit(offer)
        XCTAssertTrue(page.chatEdit.needsCheck)
        page.saveEdit(offer, record: host.original, source: host.source())
        XCTAssertEqual(host.requests.count, 1)
    }

    @MainActor func testClosingAReviewKeepsTheDraftAndDiscardsTheGrant() async throws {
        let host = try EditSession()
        defer { host.close() }
        let offer = try await host.preview()
        host.page.discardEdit(offer)
        XCTAssertEqual(host.page.chatDraft, host.draft)
        XCTAssertTrue(host.page.chatEdit.message?.contains("0.375 fuel") == true)
        host.page.saveEdit(offer, record: host.original, source: host.source())
        XCTAssertEqual(host.requests.count, 1)
    }

    @MainActor func testOldHostUnavailableAndMalformedResultsCannotEnableConfirmation() async throws {
        let host = try EditSession()
        defer { host.close() }
        let old = MissionConversation(host: "studio") { args, _ in
            XCTAssertEqual(args, ["mission", "edit", "--capabilities"])
            return Data(#"{"feature":"mission-chat-v1","max_prompt_bytes":4096}"#.utf8)
        } open: { _ in false }
        let supports = await old.supportsEdits()
        XCTAssertFalse(supports)
        for result in ["unsure", "unavailable", "wrong", "stale"] {
            host.result = result
            host.page.previewEdit(host.original, source: host.source())
            try await host.settle()
            XCTAssertNotNil(host.page.chatEdit.message)
            XCTAssertEqual(host.page.chatDraft, host.draft)
            XCTAssertEqual(host.page.chatEdit.needsCheck, result == "stale")
            if case .review = host.page.chatEdit.phase { XCTFail("Unexpected save option") }
        }
        XCTAssertEqual(host.requests.count, 4)
    }

    @MainActor func testCanceledPreviewNeverReappearsAfterNavigation() async throws {
        let host = try EditSession()
        defer { host.close() }
        host.onRequest = { [weak host] in host?.page.stop() }
        host.page.previewEdit(host.original, source: host.source())
        try await host.settle()
        XCTAssertEqual(host.requests.count, 1)
        XCTAssertEqual(host.page.chatDraft, host.draft)
        XCTAssertTrue(host.page.chatEdit.message?.contains("interrupted") == true)
        guard case .idle = host.page.chatEdit.phase else { return XCTFail("Canceled preview became actionable") }
    }
}
