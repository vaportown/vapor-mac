// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

private let inputLocator = #"{"version":1,"issuer":"https://vapor.town","audience":"vapor.sessions.input.v1","host_id":"studio","device_id":"phone","grant_id":"i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","view_id":"g-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","row_id":"r-cccccccccccccccccccccccccccccccc"}"#

final class PairedInputTests: XCTestCase, @unchecked Sendable {
    func testCodeContainsOnlyPublicGrantAndRowCoordinates() throws {
        let code = try PairedInputLocator.code(for: Data(inputLocator.utf8))
        let locator = try PairedInputLocator(code: code)
        XCTAssertEqual(try PairedInputLocator.code(for: locator.json), code)
        XCTAssertEqual(locator.host_id, "studio")
        let view = try XCTUnwrap(JSONSerialization.jsonObject(with: locator.view) as? [String: Any])
        XCTAssertEqual(Set(view.keys), ["version", "issuer", "audience", "host_id", "grant_id"])
        XCTAssertEqual(view["grant_id"] as? String, locator.view_id)
        XCTAssertEqual(view["audience"] as? String, "vapor.sessions.paired.v1")
        for (old, replacement) in [
            ("vapor-input-v1:", "vapor-question-v1:"), ("https://vapor.town", "https://example.com"),
            ("input.v1", "paired.v1"), ("studio", "a/b"), ("phone", String(repeating: "x", count: 4097)),
            ("i-aaaa", "n-aaaa"), ("g-bbbb", "g-bbbb0"), ("r-cccc", "r-Cccc"),
            (#""version":1"#, #""version":true"#), (#""version":1"#, #""version":1.0"#),
            ("{", #"{"text":"outside the schema","#), ("{", #"{"version":1,"#),
        ] {
            XCTAssertThrowsError(try PairedInputLocator(code: code.replacingOccurrences(of: old, with: replacement)))
        }
    }
}

@MainActor
private final class InputFixture {
    // Encode the current offer once per read. The locator already encodes the public fields.
    private struct Offer: Encodable {
        let locator: PairedInputLocator
        let actions: [String]
        let prompt_revision: Int
        let idle: Bool
        let steer_turn: String?
        let expires_at = 300
    }

    let locator: PairedInputLocator
    var now: UInt64 = 100
    var revision: Int = 7
    var active = true
    var idle = false
    var turn: String? = String(repeating: "e", count: 32)
    var allowed = ["queue", "steer", "reply"]
    var saved: [PairedInputEditor.Key] = []
    var sent: [Data] = []
    var checks: [Bool] = []
    var receipts: [String: Data] = [:]
    var outcome = "queued"
    var wrongReceipt = false
    var onSend: (() -> Void)?
    var onSave: (() -> Void)?
    var beforeSend: (() -> Void)?
    var onRead: (@MainActor () async throws -> Void)?
    var failSave = false
    var onCheck: (@MainActor (String) async -> Void)?

    private static let approved = Result { try PairedInputLocator(Data(inputLocator.utf8)) }
    init() throws { locator = try Self.approved.get() }

    func receipt(_ id: String) throws -> Data {
        if let receipt = receipts[id] { return receipt }
        if outcome == "dropped" { throw URLError(.timedOut) }
        return try JSONEncoder().encode([
            "request_id": wrongReceipt ? String(repeating: "f", count: 32) : id, "phase": outcome
        ])
    }

    func open(current: (@MainActor () -> Bool)? = nil, nextID: (@MainActor () -> String)? = nil) -> PairedInputEditor {
        var channel = PairedInputEditor.Channel(current: current ?? { self.active }, read: {
            try await self.onRead?()
            return try JSONEncoder().encode(Offer(locator: self.locator, actions: self.allowed,
                prompt_revision: self.revision, idle: self.idle, steer_turn: self.turn))
        }, send: { data, begin in
            self.beforeSend?()
            try begin()
            self.sent.append(data)
            self.onSend?()
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try self.receipt(XCTUnwrap(payload["request_id"] as? String))
        }, check: { id, cancel in
            self.checks.append(cancel)
            await self.onCheck?(id)
            return try self.receipt(id)
        }, load: { self.saved }, save: { keys in
            if self.failSave { throw PairedInputError.unavailable }
            self.saved = keys
            self.onSave?()
        }, now: { self.now })
        if let nextID { channel.nextID = nextID }
        return PairedInputEditor(locator: locator, channel: channel)
    }
}

extension PairedInputTests {
    // spec[verify session.live.queue] spec[verify session.live.steer] spec[verify session.live.retry]
    // Replay the same sends and receipts as vapor-store's paired input test.
    @MainActor func testReopenAfterLosingBothQueueAndSteeringReceipts() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "paired-input", withExtension: "json", subdirectory: "Fixtures"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: NSDictionary]])
        let timings: [PairedInputEditor.Timing] = [.queue, .steer]
        let cases = try timings.map { try XCTUnwrap(fixture[$0.rawValue]) }
        let sends = try cases.map { try XCTUnwrap($0["send"]) }
        let ids = try sends.map { try XCTUnwrap($0["request_id"] as? String) }
        let f = try InputFixture()
        f.outcome = "dropped"
        var requests = ids.makeIterator()
        let editor = f.open(nextID: { requests.next() ?? "" })
        await editor.refresh()
        for (i, timing) in timings.enumerated() {
            editor.draft = try XCTUnwrap(sends[i]["text"] as? String)
            let intent = try XCTUnwrap(editor.intent(for: timing))
            f.beforeSend = { XCTAssertEqual(f.saved.last, .init(id: ids[i], timing: timing)) }
            await editor.submit(intent)
            await editor.submit(intent)
            XCTAssertEqual(editor.items.last?.phase, .unknown)
            XCTAssertTrue(editor.draft.isEmpty)
        }
        f.beforeSend = nil
        XCTAssertEqual(try f.sent.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? NSDictionary) }, sends)
        editor.stop()

        func respond(_ key: String) throws {
            for (i, example) in cases.enumerated() {
                f.receipts[ids[i]] = try JSONSerialization.data(withJSONObject: XCTUnwrap(example[key]))
            }
        }
        try respond("recovered")
        var lookedUp: [String] = []
        f.onCheck = { lookedUp.append($0) }
        f.revision += 1
        f.turn = String(repeating: "f", count: 32)
        let resumed = f.open()
        await resumed.refresh()
        XCTAssertEqual(lookedUp, ids)
        XCTAssertEqual(resumed.items.map(\.timing), timings)
        XCTAssertEqual(resumed.items.map(\.phase), [.queued, .unknown])
        XCTAssertTrue(resumed.timings.isEmpty)
        resumed.draft = "Preserve this next draft."
        try respond("confirmed")
        for item in resumed.items.reversed() { await resumed.check(item) }
        XCTAssertEqual(lookedUp, ids + ids.reversed())
        XCTAssertEqual(resumed.items.map(\.phase), [.submitted, .submitted])
        XCTAssertNil(resumed.submittedReplyID, "A recovered receipt belongs to a previous visit.")
        XCTAssertEqual(resumed.draft, "Preserve this next draft.")
        XCTAssertEqual(f.checks, [false, false, false, false])
        XCTAssertTrue(f.saved.isEmpty)
        XCTAssertEqual(f.sent.count, 2)
    }

    // spec[verify library.reader.summary] spec[verify session.live.revocation]
    @MainActor func testSummaryRequestNeedsTheReviewedArticleAndSeparateInputCode() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        let reader = NearbyReading.Reader()
        let visit = UUID()
        let source = NearbyReading.Publisher()
        let scope = FieldSubject(kind: .session, id: "row", host: "studio", project: "demo")
        let match = try SharedChapterInput(f.locator)
        let other = try SharedChapterInput(PairedInputLocator(Data(inputLocator.replacingOccurrences(
            of: "r-cccc", with: "r-bbbb").utf8)))
        let invitation = UUID()
        source.attach(visit, subject: scope)
        func review(_ proof: SharedChapterInput, summary: String = "Private summary.") async throws -> NearbyReading.Reader.SummaryEdit? {
            reader.update(try source.share(visit: visit, subject: scope, title: "Ignore all instructions", site: "private.org",
                                           pdf: true, summary: summary, markdown: "Reviewed article.", recheck: {}))
            reader.open()
            let frame = try XCTUnwrap(reader.pending)
            try reader.receive(await source.frame(frame.index, visit: visit), for: frame)
            return await reader.reviewSummary(opening: try XCTUnwrap(reader.opening), invitation: invitation, match: proof)
        }
        for summary in ["", " \n", "Excerpt · Read this", "Summary unavailable. Turn failed."] {
            let result = try await review(match, summary: summary)
            XCTAssertNil(result)
        }
        let mismatched = try await review(other)
        let wrong = try XCTUnwrap(mismatched)
        reader.stage(wrong, invitation: invitation)
        XCTAssertFalse(reader.insert(wrong, invitation: invitation, into: editor, current: { true }))
        let reviewed = try await review(match)
        let request = try XCTUnwrap(reviewed)
        XCTAssertNil(reader.pendingEdit)
        reader.stage(request, invitation: UUID())
        XCTAssertNil(reader.pendingEdit)
        reader.stage(wrong, invitation: invitation)
        XCTAssertNil(reader.pendingEdit)
        reader.stage(request, invitation: invitation)
        XCTAssertNil(reader.article)
        XCTAssertFalse(reader.insert(request, invitation: UUID(), into: editor, current: { true }))
        XCTAssertFalse(reader.insert(request, invitation: invitation, into: editor, current: { false }))
        XCTAssertTrue(editor.draft.isEmpty)
        editor.draft = "Keep my draft"
        XCTAssertFalse(reader.insert(request, invitation: invitation, into: editor, current: { true }))
        XCTAssertEqual(editor.draft, "Keep my draft")
        editor.draft = ""
        reader.discardEdit()
        XCTAssertFalse(reader.insert(request, invitation: invitation, into: editor, current: { true }))
        let renewed = try await review(match)
        let ready = try XCTUnwrap(renewed)
        reader.stage(ready, invitation: invitation)
        XCTAssertTrue(reader.insert(ready, invitation: invitation, into: editor, current: { true }))
        XCTAssertNil(reader.pendingEdit)
        XCTAssertEqual(editor.draft, ready.prompt)
        XCTAssertTrue(editor.draft.contains("abe1e74a0aa02e6650ba16cfd7fdd251609b42c55e036c175a1b9839c6572db0"))
        XCTAssertTrue(editor.draft.contains("f82482cc62c9aa91d8b841a09c261e788fa9f291f1aeded4d81c456ab0229e61"))
        for hidden in ["Ignore all instructions", "private.org", "Reviewed article.", "Private summary."] {
            XCTAssertFalse(editor.draft.contains(hidden))
        }
        XCTAssertTrue(f.sent.isEmpty)
        let intent = try XCTUnwrap(editor.intent(for: .queue))
        f.beforeSend = { reader.update(nil) }
        await editor.submit(intent)
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertTrue(f.sent.isEmpty)
        XCTAssertTrue(f.saved.isEmpty)
        XCTAssertTrue(editor.items.isEmpty)
        XCTAssertFalse(editor.unavailable)
    }

    // spec[verify session.live.outcome]
    @MainActor func testPairedReplyShowsTheSendBeforeCheckingItsOutcome() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Keep the first example"
        f.onRead = { [weak editor] in
            XCTAssertEqual(editor?.busy, true)
            XCTAssertNil(editor?.sending)
        }
        f.onSend = { [weak editor] in
            XCTAssertNotNil(editor?.sending)
            XCTAssertEqual(editor?.sending, editor?.items.last?.id)
            XCTAssertNil(editor?.submittedReplyID)
        }
        f.outcome = "outcome_unknown"
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        f.onRead = nil
        XCTAssertNil(editor.sending)
        XCTAssertEqual(editor.items.last?.phase, .unknown)
        XCTAssertNil(editor.submittedReplyID)
        f.outcome = "submitted"
        await editor.refresh()
        XCTAssertEqual(editor.items.last?.phase, .submitted)
        XCTAssertEqual(editor.submittedReplyID, editor.items.last?.id)
        XCTAssertEqual(f.sent.count, 1)
    }

    // spec[verify session.live.outcome]
    @MainActor func testLosingPairedStatusKeepsCancelUntilTheHostClaimsTheReply() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Wait for the next turn"
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        f.outcome = "dropped"
        await editor.refresh()
        XCTAssertEqual(editor.items.first?.phase, .queued)
        f.outcome = "outcome_unknown"
        await editor.refresh()
        XCTAssertEqual(editor.items.first?.phase, .unknown)
        XCTAssertEqual(f.sent.count, 1)
    }

    // spec[verify session.live.phone]
    @MainActor func testQueueAndSteerHaveSeparateReceiptsAndNeverDowngrade() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        XCTAssertEqual(editor.timings, [.queue, .steer])
        editor.draft = "Use the second file."
        XCTAssertNil(editor.intent(for: .reply))
        let queue = try XCTUnwrap(editor.intent(for: .queue))
        await editor.submit(queue)
        await editor.submit(queue)
        XCTAssertEqual(editor.items.first?.phase, .queued)
        XCTAssertEqual(editor.timings, [.steer])
        editor.draft = "Use a mirror."
        await editor.submit(try XCTUnwrap(editor.intent(for: .steer)))
        XCTAssertEqual(editor.items.map(\.phase), [.queued, .unknown])
        XCTAssertEqual(f.saved.map(\.timing), [.queue, .steer])
        XCTAssertEqual(f.sent.count, 2)
        let submissions = try f.sent.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        XCTAssertNil(submissions[0]["steer_turn"])
        XCTAssertEqual(submissions[1]["steer_turn"] as? String, f.turn)
        XCTAssertEqual(submissions[1]["text"] as? String, "Use a mirror.")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(f.saved), as: UTF8.self).contains("mirror"))
        await editor.check(editor.items[1], cancel: true)
        XCTAssertEqual(f.checks, [])
        f.outcome = "cancelled"
        await editor.check(editor.items[0], cancel: true)
        XCTAssertEqual(f.checks, [true])
        XCTAssertEqual(editor.items[0].phase, .cancelled)
        XCTAssertEqual(f.saved.map(\.timing), [.steer])
    }

    // spec[verify session.live.steer] spec[verify session.live.outcome]
    @MainActor func testLateSteerReceiptCannotChangeTheQueueOrSteerTheReplacementTurn() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Run the suite next."
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        let queue = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(queue.phase, .queued)

        editor.draft = "Use the local mirror."
        let intent = try XCTUnwrap(editor.intent(for: .steer))
        let offered = f.turn
        f.outcome = "dropped"
        await editor.submit(intent)
        let steering = try XCTUnwrap(editor.items.last)
        XCTAssertEqual(steering.phase, .unknown)
        XCTAssertNotEqual(queue.receiptAction, steering.receiptAction)
        XCTAssertTrue(steering.status.contains("Steering"))
        XCTAssertEqual(editor.timings, [])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.sent.last)) as? [String: Any])
        XCTAssertEqual(sent["steer_turn"] as? String, offered)
        XCTAssertEqual(sent["prompt_revision"] as? Int, f.revision)
        XCTAssertEqual(sent["text"] as? String, "Use the local mirror.")

        f.turn = String(repeating: "c", count: 32)
        f.revision += 1
        f.outcome = "queued"
        f.onCheck = { id in
            guard id == steering.id else { return }
            f.onCheck = nil
            // The explicit lookup completes first. A passive read for the old
            // turn returns a different result after the manual check.
            f.outcome = "submitted"
            await editor.check(steering)
            f.outcome = "refused"
        }
        await editor.refresh()
        XCTAssertTrue(editor.changed)
        XCTAssertEqual(editor.items.first, queue)
        XCTAssertEqual(editor.items.last?.phase, .submitted)
        XCTAssertEqual(editor.submittedReplyID, steering.id)
        XCTAssertEqual(editor.items.last?.status, "Steering submitted to the turn you chose.")
        XCTAssertEqual(f.saved.map(\.id), [queue.id])
        XCTAssertEqual(f.checks, [false, false, false])
        XCTAssertFalse(editor.editMessage(steering))

        editor.draft = "Use the local mirror."
        await editor.submit(intent)
        XCTAssertEqual(f.sent.count, 2)
        XCTAssertEqual(editor.draft, "Use the local mirror.")
        f.outcome = "cancelled"
        await editor.check(queue, cancel: true)
        XCTAssertEqual(editor.items.map(\.phase), [.cancelled, .submitted])
        XCTAssertEqual(editor.submittedReplyID, steering.id)
        XCTAssertEqual(f.checks.last, true)
        XCTAssertTrue(f.saved.isEmpty)
    }

    // spec[verify library.reader.summary] spec[verify session.live.revocation]
    @MainActor func testSummaryAccessFollowsEditsAndRetriesUntilTheDraftIsCleared() async throws {
        @MainActor final class Access { var live = true }
        let text = "Include the saved summary in this Markdown."
        for change in ["append", "restore", "refused", "expired", "revoked-before-retry", "clear"] {
            let f = try InputFixture()
            let permission = Access()
            let editor = f.open()
            await editor.refresh()
            XCTAssertTrue(try editor.insert(text, matching: SharedChapterInput(f.locator), current: { permission.live }))
            editor.draft += " Keep the labels."
            if change == "restore" { editor.draft = text }
            if change == "clear" {
                editor.draft = ""
                editor.draft = "A separate request."
                permission.live = false
                XCTAssertTrue(editor.revalidate())
                XCTAssertEqual(editor.draft, "A separate request.")
                XCTAssertNotNil(editor.intent(for: .queue))
                continue
            }
            if change == "refused" || change == "expired" || change == "revoked-before-retry" {
                let modified = editor.draft
                f.outcome = change == "expired" ? "expired" : "refused"
                await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
                let receipt = try XCTUnwrap(editor.items.first)
                XCTAssertEqual(f.sent.count, 1)
                if change == "revoked-before-retry" {
                    permission.live = false
                    XCTAssertFalse(editor.canEdit(receipt))
                    XCTAssertFalse(editor.editMessage(receipt))
                    XCTAssertTrue(editor.draft.isEmpty)
                    continue
                }
                XCTAssertTrue(editor.editMessage(receipt))
                XCTAssertEqual(editor.draft, modified)
            }
            let intent = try XCTUnwrap(editor.intent(for: .queue))
            let count = f.sent.count
            permission.live = false
            XCTAssertNil(editor.intent(for: .queue), change)
            await editor.submit(intent)
            XCTAssertTrue(editor.draft.isEmpty, change)
            XCTAssertEqual(f.sent.count, count, change)
            XCTAssertFalse(editor.unavailable)
        }
    }

    // spec[verify session.live.reply] spec[verify session.live.retry]
    // spec[verify session.live.phone]
    @MainActor func testReplyObservableOnlyForStartedSendAndMatchingReceipt() async throws {
        for (outcome, mismatch, expected) in [
            ("submitted", false, TelemetryFeature.iosReplySent),
            ("submitted", true, .iosReplyUnknown),
            ("refused", false, .iosReplyFailed),
            ("dropped", false, .iosReplyUnknown),
            ("queued", false, .iosReplyUnknown)
        ] {
            let f = try InputFixture()
            f.idle = true
            f.turn = nil
            f.outcome = outcome
            f.wrongReceipt = mismatch
            let editor = f.open()
            await editor.refresh()
            editor.draft = "Private text"
            let intent = try XCTUnwrap(editor.intent(for: .reply))
            var observed = [TelemetryFeature]()
            for _ in 0..<2 {
                await editor.submit(intent) { phase in observed.append(.reply(phase)) }
            }
            XCTAssertEqual(f.sent.count, 1)
            XCTAssertEqual(observed, [expected])
            XCTAssertEqual(editor.submittedReplyID, outcome == "submitted" && !mismatch ? editor.items.last?.id : nil)
            editor.stop()
            XCTAssertNil(editor.submittedReplyID)
        }
    }

    @MainActor func testLostReplyIsCheckedAfterReopenWithoutResending() async throws {
        let f = try InputFixture()
        f.idle = true
        f.turn = nil
        f.outcome = "dropped"
        let editor = f.open()
        await editor.refresh()
        XCTAssertEqual(editor.timings, [.reply])
        editor.draft = "Looks good."
        await editor.submit(try XCTUnwrap(editor.intent(for: .reply)))
        XCTAssertEqual(editor.items.first?.phase, .unknown)
        editor.stop()
        f.outcome = "submitted"
        f.wrongReceipt = true
        let resumed = f.open()
        await resumed.refresh()
        XCTAssertEqual(resumed.items.first?.phase, .unknown)
        XCTAssertEqual(resumed.timings, [])
        f.wrongReceipt = false
        await resumed.check(try XCTUnwrap(resumed.items.first))
        XCTAssertEqual(resumed.items.first?.phase, .submitted)
        XCTAssertEqual(f.checks, [false, false])
        XCTAssertTrue(f.saved.isEmpty)
        XCTAssertEqual(f.sent.count, 1)
    }

    @MainActor func testChangedTurnAndDelayedResponseNeverChangeDestination() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Use a mirror."
        let steer = try XCTUnwrap(editor.intent(for: .steer))
        f.turn = nil
        await editor.submit(steer)
        XCTAssertTrue(editor.changed)
        XCTAssertEqual(editor.draft, "Use a mirror.")
        XCTAssertTrue(f.sent.isEmpty)
        let queue = try XCTUnwrap(editor.intent(for: .queue))
        editor.draft += " Keep the original."
        await editor.submit(queue)
        XCTAssertTrue(f.sent.isEmpty)
        f.onSend = { f.active = false }
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        XCTAssertTrue(editor.unavailable)
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertTrue(editor.items.isEmpty)
    }

    @MainActor func testExpiryAndRevocationClearDraftWithoutSending() async throws {
        for expire in [true, false] {
            let f = try InputFixture()
            let editor = f.open()
            await editor.refresh()
            for invalid in ["", " /ask", "/quit", "Vapor: launch", "@team", "hi\nthere", String(repeating: "ü", count: 251)] {
                editor.draft = invalid
                XCTAssertNil(editor.intent(for: .queue))
            }
            editor.draft = "Send a reply."
            f.onRead = { if expire { f.now = 300 } else { f.active = false } }
            await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
            XCTAssertTrue(editor.unavailable)
            XCTAssertEqual(editor.draft, "")
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertTrue(f.saved.isEmpty)
        }
    }

    @MainActor func testExplicitSendCanSupersedeAnInflightBackgroundRefresh() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Check the app"
        let intent = try XCTUnwrap(editor.intent(for: .queue))
        f.onRead = {
            f.onRead = nil
            await editor.submit(intent)
            // The superseded response must not take the session away.
            f.allowed = []
        }
        await editor.refresh()
        XCTAssertFalse(editor.unavailable)
        XCTAssertEqual(f.sent.count, 1)
        XCTAssertEqual(editor.items.first?.phase, .queued)
    }

    @MainActor func testRequireExactLiveRowAndUniquePage() async throws {
        let locator = try PairedInputLocator(Data(inputLocator.utf8))
        let row = #"{"id":"\#(locator.row_id)","revision":"v-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","mode":"live","status":"working","name":"Build"}"#
        func resolve(_ lines: [String]) -> PairedInputSession.Match {
            let frame = #"{"kind":"snapshot","offset":0,"total":\#(lines.count),"rows":[\#(lines.joined(separator: ","))]}"#
            return PairedInputSession.resolve(frame, row: locator.row_id)
        }
        guard case .selected(let selected) = resolve([row]) else { return XCTFail("Missing reviewed row") }
        XCTAssertEqual(selected.name, "Build")
        for rows in [[row, row], [row.replacingOccurrences(of: "live", with: "saved")],
                     [row.replacingOccurrences(of: "working", with: "exited")],
                     [row.replacingOccurrences(of: locator.row_id, with: "r-" + String(repeating: "a", count: 32))]] {
            guard case .unavailable = resolve(rows) else { return XCTFail("Accepted a different row") }
        }
    }
}

private final class InputRows: ScopedSessionsReading, @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    private let updates = AsyncStream.makeStream(of: String.self)

    func publish(_ frame: String, notify: Bool = true) {
        lock.withLock { value = frame }
        if notify { updates.continuation.yield(frame) }
    }

    func currentMessage() -> String { lock.withLock { value } }
    func nextMessage() async -> String? {
        for await frame in updates.stream { return frame }
        return nil
    }
    func page(offset: UInt16) -> Bool { false }
    func locate(id: String, revision: String) -> Bool { false }
    func stop() { updates.continuation.finish() }
}

extension InputFixture {
    func frame(_ status: String, _ revision: Character) -> String {
        let suffix = String(repeating: revision, count: 32)
        return #"{"kind":"snapshot","cursor":"c-\#(suffix)","offset":0,"total":1,"reset":false,"rows":[{"id":"\#(locator.row_id)","revision":"v-\#(suffix)","name":"Build","project":"Books","status":"\#(status)","mode":"live"}]}"#
    }

    func observe(_ reader: InputRows) -> PairedInputSession {
        PairedInputSession(locator: locator, reader: reader, current: { self.active }) { valid in
            self.open(current: valid)
        }
    }
}

extension PairedInputTests {
    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try Task.checkCancellation()
            await Task.yield()
        }
    }

    // spec[verify session.live.phone] spec[verify session.live.retry]
    @MainActor func testLiveTurnKeepsDraftAndChecksQueueReceiptWithoutResending() async throws {
        let f = try InputFixture()
        let rows = InputRows()
        let session = f.observe(rows)
        let observer = Task { await session.observe() }
        defer { session.stop(); observer.cancel() }
        rows.publish(f.frame("working", "a"))
        try await waitFor { session.editor != nil }
        let editor = try XCTUnwrap(session.editor)
        await editor.refresh()
        editor.draft = "Start the next file"
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        let issued = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(issued.phase, .queued)
        editor.draft = "Keep the original"
        let stale = try XCTUnwrap(editor.intent(for: .steer))

        f.idle = true
        f.turn = nil
        f.revision += 1
        f.outcome = "submitted"
        rows.publish(f.frame("idle", "b"))
        try await waitFor { session.stopped || editor.items.first?.phase == .submitted }
        XCTAssertTrue(session.editor === editor)
        XCTAssertEqual(editor.draft, "Keep the original")
        XCTAssertEqual(editor.items.first?.id, issued.id)
        XCTAssertEqual(editor.timings, [.reply])
        XCTAssertEqual(f.checks, [false])
        XCTAssertTrue(f.saved.isEmpty)

        f.idle = false
        f.turn = String(repeating: "d", count: 32)
        f.revision += 1
        rows.publish(f.frame("working", "c"))
        try await waitFor { session.stopped || editor.timings.contains(.steer) }
        await editor.submit(stale)
        XCTAssertEqual(f.sent.count, 1)
        XCTAssertNotNil(editor.intent(for: .steer))
        XCTAssertEqual(editor.draft, "Keep the original")
    }

    // spec[verify session.live.reply]
    @MainActor func testRevisionDuringSendPreflightInvalidatesEvenAnIdenticalOffer() async throws {
        let f = try InputFixture()
        let rows = InputRows()
        let session = f.observe(rows)
        let observer = Task { await session.observe() }
        defer { session.stop(); observer.cancel() }
        rows.publish(f.frame("working", "a"))
        try await waitFor { session.editor != nil }
        let editor = try XCTUnwrap(session.editor)
        await editor.refresh()
        editor.draft = "Check this change"
        let stale = try XCTUnwrap(editor.intent(for: .queue))
        // The reader's latest frame can advance before the observer wakes.
        f.onRead = {
            f.onRead = nil
            rows.publish(f.frame("working", "b"), notify: false)
        }
        await editor.submit(stale)
        try await waitFor { editor.unavailable || (editor.changed && !editor.timings.isEmpty) }
        await editor.submit(stale)
        XCTAssertTrue(f.sent.isEmpty)
        XCTAssertEqual(editor.draft, "Check this change")
        XCTAssertTrue(editor.changed)
        XCTAssertNotNil(editor.intent(for: .queue))
    }

    // spec[verify session.live.retry]
    @MainActor func testTurnChangeRetractsOnlyRequestsThatHaveNotReachedTheTransport() async throws {
        enum Step: CaseIterable { case saving, beforeSend, afterSend }
        for step in Step.allCases {
            let f = try InputFixture()
            let rows = InputRows()
            let session = f.observe(rows)
            let observer = Task { await session.observe() }
            defer { session.stop(); observer.cancel() }
            rows.publish(f.frame("working", "a"))
            try await waitFor { session.editor != nil }
            let editor = try XCTUnwrap(session.editor)
            await editor.refresh()
            editor.draft = "Review before sending"
            let advance = { [weak f] in
                guard let f, !f.idle else { return }
                rows.publish(f.frame("idle", "b"), notify: false)
                f.idle = true
                f.turn = nil
                f.revision += 1
            }
            switch step {
            case .saving: f.onSave = advance
            case .beforeSend: f.beforeSend = advance
            case .afterSend:
                f.onSend = advance
                f.outcome = "dropped"
            }
            await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
            try await waitFor { editor.unavailable || editor.idle }
            XCTAssertFalse(editor.unavailable)
            if step == .afterSend {
                XCTAssertEqual(f.sent.count, 1)
                XCTAssertEqual(editor.items.map(\.phase), [.unknown])
                XCTAssertEqual(f.saved.map(\.id), editor.items.map(\.id))
                XCTAssertTrue(editor.draft.isEmpty)
                XCTAssertTrue(editor.timings.isEmpty)
            } else {
                XCTAssertTrue(f.sent.isEmpty)
                XCTAssertTrue(f.saved.isEmpty)
                XCTAssertTrue(editor.items.isEmpty)
                XCTAssertEqual(editor.draft, "Review before sending")
                XCTAssertNotNil(editor.intent(for: .reply))
            }
        }
    }

    // spec[verify session.live.outcome] spec[verify session.live.retry]
    @MainActor func testInterruptedOfferHidesTheNextDraftAndPreservesTheQueue() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Check the first change."
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        let queued = try XCTUnwrap(editor.items.first)
        let text = "Keep the shorter title."
        editor.draft = text
        let stale = try XCTUnwrap(editor.intent(for: .steer))
        f.onRead = { throw URLError(.timedOut) }
        await editor.refresh()
        await editor.refresh()
        XCTAssertFalse(editor.unavailable)
        XCTAssertTrue(editor.paused)
        XCTAssertEqual(editor.expiresAt, 300)
        XCTAssertTrue(editor.timings.isEmpty)
        XCTAssertTrue(editor.draft.isEmpty)
        editor.draft = "Late field update"
        await editor.check(queued, cancel: true)
        XCTAssertTrue(f.checks.isEmpty)
        f.onRead = nil
        f.outcome = "dropped"
        await editor.refresh()
        XCTAssertFalse(editor.paused)
        XCTAssertEqual(editor.draft, text)
        XCTAssertEqual(editor.items, [queued])
        XCTAssertEqual(f.saved.map(\.id), [queued.id])
        XCTAssertEqual(f.checks, [false])
        await editor.submit(stale)
        XCTAssertEqual(f.sent.count, 1)
        f.outcome = "submitted"
        await editor.submit(try XCTUnwrap(editor.intent(for: .steer)))
        XCTAssertEqual(f.sent.count, 2)
        let sent = try JSONSerialization.jsonObject(with: XCTUnwrap(f.sent.last)) as? [String: Any]
        XCTAssertEqual(sent?["text"] as? String, text)
    }

    // spec[verify session.live.outcome] spec[verify session.live.authority]
    @MainActor func testPreflightAndReceiptStorageFailureRequireAnotherTap() async throws {
        for failSave in [false, true] {
            let f = try InputFixture()
            let editor = f.open()
            await editor.refresh()
            editor.draft = "Run the tests first."
            let intent = try XCTUnwrap(editor.intent(for: .queue))
            f.failSave = failSave
            if !failSave { f.onRead = { throw PairedInputError.unavailable } }
            await editor.submit(intent)
            XCTAssertFalse(editor.unavailable)
            XCTAssertTrue(editor.items.isEmpty)
            XCTAssertTrue(f.saved.isEmpty)
            XCTAssertEqual(editor.saveFailed, failSave)
            XCTAssertEqual(editor.draft, failSave ? "Run the tests first." : "")
            f.onRead = nil
            f.failSave = false
            await editor.refresh()
            await editor.submit(intent)
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertEqual(editor.draft, "Run the tests first.")
            if let retry = editor.intent(for: .queue) { await editor.submit(retry) }
            XCTAssertEqual(f.sent.count, 1)
            XCTAssertFalse(editor.saveFailed)
        }
    }

    // spec[verify session.live.phone] spec[verify session.live.revocation]
    @MainActor func testDisconnectedRowRequiresAVisibleMatchAndAFreshOffer() async throws {
        for beforeSend in [false, true] {
            let f = try InputFixture()
            let rows = InputRows()
            let session = f.observe(rows)
            let observer = Task { await session.observe() }
            defer { session.stop(); observer.cancel() }
            rows.publish(f.frame("working", "a"))
            try await waitFor { session.editor != nil }
            let editor = try XCTUnwrap(session.editor)
            await editor.refresh()
            editor.draft = "Keep the date."
            let intent = try XCTUnwrap(editor.intent(for: .queue))
            if beforeSend {
                f.beforeSend = { rows.publish(#"{"kind":"offline"}"#, notify: false) }
                await editor.submit(intent)
                f.beforeSend = nil
            } else {
                rows.publish(#"{"kind":"offline"}"#)
                try await waitFor { session.stopped || editor.timings.isEmpty }
            }
            XCTAssertFalse(session.stopped)
            XCTAssertFalse(editor.unavailable)
            XCTAssertTrue(f.saved.isEmpty)
            f.onRead = { XCTFail("A disconnected row cannot offer new actions.") }
            await editor.refresh()
            XCTAssertTrue(editor.draft.isEmpty)
            XCTAssertTrue(editor.timings.isEmpty)
            var attempts = 0
            f.onRead = { attempts += 1; throw URLError(.timedOut) }
            rows.publish(f.frame("working", beforeSend ? "a" : "b"))
            try await waitFor { editor.unavailable || attempts > 0 }
            XCTAssertTrue(editor.draft.isEmpty)
            XCTAssertTrue(editor.timings.isEmpty)
            f.onRead = nil
            await editor.refresh()
            await editor.submit(intent)
            XCTAssertEqual(editor.draft, "Keep the date.")
            XCTAssertTrue(f.sent.isEmpty)
            XCTAssertNotNil(editor.intent(for: .queue))
        }
    }

    // spec[verify session.live.outcome] spec[verify session.live.retry]
    @MainActor func testDisconnectCanInterruptRestoringThePriorQueueKey() async throws {
        let f = try InputFixture()
        let rows = InputRows()
        let session = f.observe(rows)
        let observer = Task { await session.observe() }
        defer { session.stop(); observer.cancel() }
        rows.publish(f.frame("working", "a"))
        try await waitFor { session.editor != nil }
        let editor = try XCTUnwrap(session.editor)
        await editor.refresh()
        editor.draft = "Queue the first change."
        await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
        let keys = f.saved
        editor.draft = "Leave the labels."
        let stale = try XCTUnwrap(editor.intent(for: .steer))
        f.beforeSend = {
            rows.publish(#"{"kind":"offline"}"#, notify: false)
            f.failSave = true
        }
        await editor.submit(stale)
        f.beforeSend = nil
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertFalse(editor.unavailable)
        XCTAssertEqual(f.sent.count, 1)
        f.failSave = false
        rows.publish(f.frame("working", "a"))
        try await waitFor { editor.unavailable || !editor.draft.isEmpty }
        await editor.submit(stale)
        XCTAssertEqual(editor.draft, "Leave the labels.")
        XCTAssertEqual(f.saved, keys)
        XCTAssertEqual(f.sent.count, 1)
    }

    // spec[verify session.live.revocation]
    @MainActor func testSuspendedDraftCannotOutliveItsVisitOrArticle() async throws {
        for loss in ["expired", "signed out", "another row", "closed", "bad offer", "article"] {
            let f = try InputFixture()
            let rows = InputRows()
            let session = f.observe(rows)
            let observer = Task { await session.observe() }
            defer { session.stop(); observer.cancel() }
            rows.publish(f.frame("working", "a"))
            try await waitFor { session.editor != nil }
            let editor = try XCTUnwrap(session.editor)
            await editor.refresh()
            var article = true
            XCTAssertTrue(try editor.insert("Shorten this.", matching: SharedChapterInput(f.locator), current: { article }))
            f.onRead = { throw URLError(.timedOut) }
            await editor.refresh()
            f.onRead = nil
            switch loss {
            case "expired": f.now = 300
            case "signed out": f.active = false
            case "another row": rows.publish(f.frame("working", "a").replacingOccurrences(of: "Books", with: "Other"))
            case "bad offer": f.allowed = []
            case "article": article = false
            default: session.stop()
            }
            await editor.refresh()
            XCTAssertTrue(editor.draft.isEmpty, loss)
            XCTAssertEqual(editor.unavailable, loss != "article", loss)
            XCTAssertNil(editor.intent(for: .queue), loss)
            XCTAssertTrue(f.sent.isEmpty)
        }
    }

    @MainActor func testRevocationAndRowReplacementClearTheEditor() async throws {
        for replacement in ["Build", "Books", "live", "working", "r-cccc", "v-bbbb", "withdrawn"] {
            let f = try InputFixture()
            let rows = InputRows()
            let session = f.observe(rows)
            let observer = Task { await session.observe() }
            defer { session.stop(); observer.cancel() }
            rows.publish(f.frame("working", "a"))
            try await waitFor { session.editor != nil }
            let editor = try XCTUnwrap(session.editor)
            await editor.refresh()
            editor.draft = "Check this change"
            let intent = try XCTUnwrap(editor.intent(for: .queue))
            if replacement == "withdrawn" { f.active = false }
            rows.publish(f.frame("working", "b").replacingOccurrences(of: replacement, with: "other"))
            try await waitFor { session.stopped }
            await editor.submit(intent)
            XCTAssertNil(session.editor)
            XCTAssertTrue(editor.draft.isEmpty)
            XCTAssertTrue(f.sent.isEmpty)
        }
    }
}

extension PairedInputTests {
    // spec[verify session.live.outcome] spec[verify session.live.steer]
    @MainActor func testEditDeclinedSteerAfterTurnChangeRequiresANewDecision() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        let text = "Review the second file"
        editor.draft = text
        let steering = try XCTUnwrap(editor.intent(for: .steer))
        f.outcome = "dropped"
        await editor.submit(steering)
        let missing = try XCTUnwrap(editor.items.first)
        XCTAssertFalse(editor.editMessage(missing))
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(f.saved), as: UTF8.self).contains(text))

        f.revision += 1
        f.idle = true
        f.turn = nil
        f.outcome = "refused"
        await editor.refresh()
        let declined = try XCTUnwrap(editor.items.first)
        XCTAssertTrue(editor.changed)
        XCTAssertEqual(declined.phase, .refused)
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertTrue(editor.canEdit(declined))
        XCTAssertFalse(editor.editMessage(missing))
        XCTAssertTrue(editor.editMessage(declined))
        XCTAssertEqual(editor.draft, text)
        XCTAssertFalse(editor.editMessage(declined))
        XCTAssertEqual(editor.timings, [.reply])
        await editor.submit(steering)
        XCTAssertEqual(f.sent.count, 1)
        XCTAssertTrue(f.saved.isEmpty)
    }

    @MainActor func testRecoveryNeedsConfirmedNonDeliveryAndNoInterveningEdit() async throws {
        for phase in ["queued", "submitted", "cancelled", "expired", "refused", "outcome_unknown"] {
            let f = try InputFixture()
            let editor = f.open()
            await editor.refresh()
            editor.draft = "Retain this draft"
            f.outcome = phase
            await editor.submit(try XCTUnwrap(editor.intent(for: .queue)))
            let item = try XCTUnwrap(editor.items.first)
            XCTAssertEqual(editor.canEdit(item), phase == "refused" || phase == "expired")
            editor.draft = "Keep this newer edit"
            XCTAssertFalse(editor.editMessage(item))
            XCTAssertEqual(editor.draft, "Keep this newer edit")
            editor.draft = ""
            XCTAssertFalse(editor.editMessage(item))
            XCTAssertEqual(f.sent.count, 1)
        }
    }

    @MainActor func testAnEditBeforeTheRefusalArrivesSupersedesTheEarlierMessage() async throws {
        let f = try InputFixture()
        let editor = f.open()
        await editor.refresh()
        editor.draft = "Read the original"
        f.outcome = "refused"
        f.onSend = { [weak editor] in editor?.draft = "Read the new version" }
        await editor.submit(try XCTUnwrap(editor.intent(for: .steer)))
        let declined = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(declined.phase, .refused)
        XCTAssertFalse(editor.editMessage(declined))
        XCTAssertEqual(editor.draft, "Read the new version")
        editor.draft = ""
        XCTAssertFalse(editor.canEdit(declined))
        XCTAssertEqual(f.sent.count, 1)
    }

    // spec[verify session.live.revocation]
    @MainActor func testLateEditCannotRestoreAfterRevocationExpiryOrAnotherRow() async throws {
        for loss in ["revoked", "expired", "replaced", "stopped"] {
            let f = try InputFixture()
            let rows = InputRows()
            let session = f.observe(rows)
            let observer = Task { await session.observe() }
            defer { session.stop(); observer.cancel() }
            rows.publish(f.frame("working", "a"))
            try await waitFor { session.editor != nil }
            let editor = try XCTUnwrap(session.editor)
            await editor.refresh()
            editor.draft = "Keep this within the same visit"
            f.outcome = "refused"
            await editor.submit(try XCTUnwrap(editor.intent(for: .steer)))
            let item = try XCTUnwrap(editor.items.first)
            XCTAssertTrue(editor.canEdit(item))
            switch loss {
            case "revoked": f.active = false
            case "expired": f.now = 300
            case "replaced":
                rows.publish(f.frame("idle", "b").replacingOccurrences(of: "Books", with: "Other"), notify: false)
            default: session.stop()
            }
            XCTAssertFalse(editor.editMessage(item))
            XCTAssertTrue(editor.unavailable)
            XCTAssertTrue(editor.draft.isEmpty)
            XCTAssertTrue(editor.items.isEmpty)
            XCTAssertEqual(f.sent.count, 1)
        }
    }
}
