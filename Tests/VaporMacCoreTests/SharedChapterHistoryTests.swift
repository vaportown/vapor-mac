// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

// Linux XCTest discovery passes this stateless fixture to its MainActor test.
final class SharedChapterHistoryTests: XCTestCase, @unchecked Sendable {
    private func row(_ host: String = "fixture-host", wrapper: String? = "fixture-wrapper",
                     created: UInt64 = 1, native: Bool = true) -> TaskRecord {
        var record = TaskRecord(id: "fixture-task", prompt: "Private request.", title: "", provider: .claude,
            cwd: "", project: "", rexSession: "", sessionId: wrapper, state: .working,
            headline: "", createdAtSecs: created, updatedAtSecs: 3, hostId: host)
        if native {
            record.facets["vapor.native_session"] = .object([
                "provider": .string("claude"), "id": .string("11111111-1111-1111-1111-111111111111")
            ])
        }
        return record
    }

    func testLiveRoutingRowAndAccountMustAgreeEvenWhenPhoneHasNoNativeFacet() throws {
        let local = try XCTUnwrap(SharedChapterScope(row()))
        let paired = try XCTUnwrap(SharedChapterScope(row(native: false)))
        let binding = try local.binding(owner: "account")
        XCTAssertEqual(try paired.binding(owner: "account"), binding)
        XCTAssertNotEqual(local, paired)
        for other in [row("other"), row(created: 2), row(wrapper: "other")] {
            XCTAssertNotEqual(try XCTUnwrap(SharedChapterScope(other)).binding(owner: "account"), binding)
        }
        XCTAssertNotEqual(try paired.binding(owner: "account2"), binding)
        XCTAssertThrowsError(try paired.binding(owner: nil))
        XCTAssertThrowsError(try paired.binding(owner: ""))
        XCTAssertNil(SharedChapterScope(row(wrapper: nil)))
        XCTAssertNil(SharedChapterScope(row("bad host")))
    }

    // spec[verify session.live.revocation]
    @MainActor func testOneLiveRowOnOneMacIsRequiredThroughTheWholeVisit() async throws {
        let scope = try XCTUnwrap(SharedChapterScope(row()))
        let host = HostSummary(hostId: "fixture-host", name: "Studio", online: true, lastSeenSecs: 12,
                               projectCount: 1, activeTasks: 1)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [row()], hosts: [host])
        XCTAssertNotNil(scope.resolve(in: state))
        var withdrawals = 0
        let access = SharedChapterAccess(scope: scope) { withdrawals += 1 }
        access.observe(state)
        XCTAssertEqual(withdrawals, 0)
        state.tasks.append(row(wrapper: "other"))
        XCTAssertNil(scope.resolve(in: state))
        access.observe(state)
        state.tasks = [row()]
        access.observe(state)
        access.revoke()
        XCTAssertEqual(withdrawals, 1)
        state.hosts.append(host)
        XCTAssertNil(scope.resolve(in: state))
        state.hosts = [host]
        state.tasks = [row(native: false)]
        XCTAssertNil(scope.resolve(in: state))
    }

    private func page(_ name: String = "supplied_digests", latest: String? = nil) throws -> SessionChapters {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/SessionChapters"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        if let latest {
            json["latest_turn"] = ["turn": 3, "exchange_id": "private-id", "summary": latest]
            json["pending_turn"] = ["turn": 4, "exchange_id": "private-id", "request": "private-request", "response": "private-response"]
        }
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1"], host: "fixture-host")
        var request = try XCTUnwrap(SessionChapterRequest(task: row(), features: features, local: true))
        request.expand = 1
        return try XCTUnwrap(request.read(JSONSerialization.data(withJSONObject: json)))
    }

    // spec[verify session.summary.relay-form] spec[verify session.timeline.chapter-reader]
    func testOnlyGeneratedFieldsAndRequestedExpansionLeaveTheMac() throws {
        let shared = try SharedChapterHistory(page(latest: "Finished."), prompt: row().prompt)
        let body = try shared.encode()
        let text = String(decoding: body, as: UTF8.self)
        for field in ["private", "fixture", "exchange", "request", "response", "session", "trail"] {
            XCTAssertFalse(text.contains(field), field)
        }
        let read = try SharedChapterHistory.read(body, expand: 1)
        XCTAssertEqual(read, shared)
        XCTAssertTrue(read.pending)
        XCTAssertEqual(read.firstMissingTurn, 4)
        XCTAssertEqual(read.latest, "Finished.")
        XCTAssertEqual(read.chapters.first?.turns, ["Checked the baseline.", "Compared the second sample."])
        XCTAssertTrue(read.permits(1))
        XCTAssertFalse(read.permits(3))
        XCTAssertFalse(read.permits(999))
        XCTAssertThrowsError(try SharedChapterHistory.read(body, expand: nil))
        XCTAssertThrowsError(try SharedChapterHistory.read(body, expand: 3))
        XCTAssertThrowsError(try SharedChapterHistory(page("indexed_activity"), prompt: ""))
        for value in ["Excerpt · private.", "  Excerpt · private.", "Summary unavailable. Turn failed.",
                      "Private request.", "The first turn has no generated summary.", "Read /private/home.",
                      "Read C:\\Users\\private.", "file:%2fprivate", "See ../secret.", "See ~/private."] {
            XCTAssertNil(try SharedChapterHistory(page(latest: value), prompt: row().prompt).latest, value)
        }
    }

    // spec[verify summary.pending.original]
    func testPendingNumberUsesLastSharedTurnEvenOnAnOlderPartialPage() throws {
        func read(_ last: Int, pending: Bool = true) throws -> SharedChapterHistory {
            // No latest text, optional offers or pending turn fields on the wire.
            let body = #"{"chapters":[{"first":26,"last":\#(last)}],"pending":\#(pending)}"#
            return try SharedChapterHistory.read(Data(body.utf8), expand: nil)
        }
        XCTAssertEqual(try read(29).firstMissingTurn, 30)
        XCTAssertNil(try read(29, pending: false).firstMissingTurn)
        XCTAssertEqual(try read(Int(UInt32.max) - 1).firstMissingTurn, Int(UInt32.max))
        XCTAssertNil(try read(Int(UInt32.max)).firstMissingTurn)
    }

    // spec[verify session.timeline.live-history]
    func testChapterChecksKeepTheirDeadlinesDuringAPreview() {
        let start = ContinuousClock.now
        let page = SharedChapterRefresh(expand: nil, revision: 1, issued: start, received: start, idle: false)
        var preview = page
        for block in 0..<3 {
            let now = start + .milliseconds(block * 750)
            XCTAssertEqual(preview.next(at: now, expand: nil, revision: 1, transferring: true), .block)
        }
        XCTAssertEqual(preview.next(at: start + .milliseconds(2250), expand: nil, revision: 1, transferring: true), .page)
        // A fast transfer still checks the host immediately after the last block.
        var fast = page
        XCTAssertEqual(fast.next(at: start, expand: nil, revision: 1, transferring: true), .block)
        XCTAssertEqual(fast.next(at: start, expand: nil, revision: 1, transferring: false), .page)
        var quiet = SharedChapterRefresh(expand: nil, revision: 1, issued: start, received: start, idle: true)
        XCTAssertEqual(quiet.next(at: start + .seconds(4), expand: nil, revision: 1, transferring: false), .wait)
        XCTAssertEqual(quiet.next(at: start + .seconds(5), expand: nil, revision: 1, transferring: false), .page)
    }

    func testChapterSelectionAndActivityShareOneReadStreamWithAPreview() {
        let start = ContinuousClock.now
        var preview = SharedChapterRefresh(expand: 3, revision: 1, issued: start, received: start, idle: false)
        XCTAssertEqual(preview.next(at: start, expand: 3, revision: 1, transferring: true), .block)
        XCTAssertEqual(preview.next(at: start + .milliseconds(999), expand: 3, revision: 2, transferring: true), .block)
        XCTAssertEqual(preview.next(at: start + .seconds(1), expand: 3, revision: 2, transferring: true), .page)
        // Even if the person changes chapters during every page request, each
        // response lets the preview advance once before checking the new selection.
        for first in [nil, 1, 3] as [Int?] {
            let now = start + .seconds(3)
            var page = SharedChapterRefresh(expand: 2, revision: 2, issued: start, received: now, idle: false)
            XCTAssertEqual(page.next(at: now, expand: first, revision: 2, transferring: true), .block)
            XCTAssertEqual(page.next(at: now, expand: first, revision: 2, transferring: true), .page)
        }
    }

    func testChangingExpansionKeepsTheNewSummaryButOnlyTheRequestedTurns() throws {
        let wire = #"{"chapters":[{"first":1,"last":1,"turns":["First."]},{"first":2,"last":4}],"latest":"Done.","pending":false}"#
        let body = Data(wire.utf8)
        let same = try SharedChapterHistory.read(body, requested: 1, displaying: 1)
        XCTAssertEqual(same.chapters.first?.turns, ["First."])
        for selection in [nil, 2] as [Int?] {
            let changed = try SharedChapterHistory.read(body, requested: 1, displaying: selection)
            XCTAssertEqual(changed.latest, "Done.")
            XCTAssertFalse(changed.pending)
            XCTAssertTrue(changed.chapters.allSatisfy { $0.turns == nil })
            XCTAssertTrue(changed.permits(2))
            XCTAssertFalse(changed.permits(3))
            let waiting = try SharedChapterHistory.read(changed.encode(), requested: nil, displaying: 2)
            XCTAssertEqual(waiting, changed)
        }
        XCTAssertThrowsError(try SharedChapterHistory.read(body, requested: 2, displaying: 1))
        let invalid = Data(wire.replacingOccurrences(of: "First.", with: "Excerpt · private").utf8)
        XCTAssertThrowsError(try SharedChapterHistory.read(invalid, requested: 1, displaying: nil))
    }

    func testSharedCorrectionsReplaceEquivalentUnicodeInEachVisibleField() throws {
        let original = "Caf\u{e9}"
        let replacement = "Cafe\u{301}"
        XCTAssertEqual(original, replacement)
        func read(_ fields: [String]) throws -> SharedChapterHistory {
            let chapter = ["first": 1, "last": 2, "summary": fields[0], "turns": [fields[1]]] as [String: Any]
            let data = try JSONSerialization.data(withJSONObject: ["chapters": [chapter], "latest": fields[2], "pending": false])
            return try SharedChapterHistory.read(data, expand: 1)
        }
        let fields = Array(repeating: original, count: 3)
        let before = try read(fields)
        XCTAssertEqual(before, try read(fields))
        for index in fields.indices {
            var corrected = fields
            corrected[index] = replacement
            XCTAssertNotEqual(before, try read(corrected))
        }
    }

    // spec[verify session.live.revocation] spec[verify session.timeline.chapter-reader]
    // spec[verify files.preview.from-paired-host]
    @MainActor func testReadingTheSameCompletedTurnAgainDoesNotRestoreASeparateFile() async throws {
        let source = try page(latest: "Finished.")
        let summaries = try SharedChapterHistory(source, prompt: row().prompt)
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let visit = UUID()
        let subject = FieldSubject(kind: .session, id: row().id, host: "fixture-host", project: "")
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let digest = TelemetryHash.sha256(Array(png)).map { String(format: "%02x", $0) }.joined()
        let selection = try XCTUnwrap(NearbyFilePreview.Selection(file: "f_" + String(repeating: "a", count: 26),
            mime: "image/png", bytes: png.count, sha256: digest))
        host.attach(visit, subject: subject) { _, index in index == nil ? Data() : png }
        var offered = summaries
        offered.preview = try await host.approve(selection, subject: subject, visit: visit)
        let body = try offered.encode()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let preview = try XCTUnwrap(json["preview"] as? [String: Any])
        XCTAssertEqual(Set(preview.keys), ["bytes", "format", "first", "sha256"])
        let received = try SharedChapterHistory.read(body, expand: 1)
        XCTAssertEqual(received.chapters.last?.last, 3)
        XCTAssertTrue(received.pending)
        XCTAssertEqual(received.preview?.label, "Shared PNG")
        phone.update(received.preview)
        XCTAssertNil(phone.request)
        phone.open()
        let request = try XCTUnwrap(phone.request)
        let bytes = await host.frame(request, visit: visit)
        try phone.receive(bytes, for: request)
        XCTAssertEqual(phone.content, png)

        let toggled = NearbyFilePreview.Reader()
        toggled.update(received.preview)
        toggled.open()
        XCTAssertEqual(toggled.request, request)
        host.detach(visit)
        phone.update(nil)
        let resumed = try SharedChapterHistory.read(summaries.encode(), expand: 1)
        phone.update(resumed.preview)
        try phone.receive(bytes, for: request)
        XCTAssertEqual(resumed.chapters.last?.last, 3)
        XCTAssertEqual(resumed.latest, "Finished.")
        XCTAssertNil(phone.offer)
        XCTAssertNil(phone.content)
        XCTAssertNil(phone.request)

        let collapsed = try SharedChapterHistory.read(summaries.encode(), requested: 1, displaying: nil)
        XCTAssertNil(collapsed.chapters.first?.turns)
        toggled.update(collapsed.preview)
        try toggled.receive(bytes, for: request)
        XCTAssertNil(toggled.offer)
        XCTAssertNil(toggled.content)
        XCTAssertNil(toggled.request)
    }

    @MainActor func testOnlyTheSecondCodeForThisExactLiveConversationCanOpenInlineInput() async throws {
        let task = row()
        let grant = SharedChapterAccess(scope: try XCTUnwrap(SharedChapterScope(task))) {}
        let raw = #"{"version":1,"issuer":"https://vapor.town","audience":"vapor.sessions.input.v1","host_id":"fixture-host","device_id":"phone","grant_id":"i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","view_id":"g-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","row_id":"r-cccccccccccccccccccccccccccccccc"}"#
        let locator = try PairedInputLocator(Data(raw.utf8))
        let code = try PairedInputLocator.code(for: locator.json)
        let until = Date().addingTimeInterval(60)
        for other in [row("elsewhere"), row(wrapper: "other"), row(created: 2), row(native: false)] {
            grant.showInput(locator, for: other, until: until)
            XCTAssertNil(grant.input)
        }
        grant.showInput(locator, for: task, until: .distantPast)
        XCTAssertNil(grant.input)
        grant.showInput(locator, for: task, until: until)
        let bytes = try SharedChapterHistory(page(), prompt: task.prompt, input: grant.input).encode()
        let text = String(decoding: bytes, as: UTF8.self)
        for field in ["fixture", "phone", "grant_id", "i-aaaa", "vapor-input", "view_id", "row_id"] {
            XCTAssertFalse(text.contains(field))
        }
        let match = try XCTUnwrap(SharedChapterHistory.read(bytes, expand: 1).input)
        XCTAssertTrue(match.matches(code))
        XCTAssertFalse(match.matches("vapor-history-v1:wrong"))
        for pair in [("fixture-host", "other"), ("phone", "new"), ("i-aa", "i-00"),
                     ("g-bb", "g-00"), ("r-cc", "r-00")] {
            let replacement = try PairedInputLocator(code: code.replacingOccurrences(of: pair.0, with: pair.1))
            XCTAssertFalse(match.matches(try PairedInputLocator.code(for: replacement.json)))
            grant.hideInput(replacement)
            XCTAssertEqual(grant.input, match)
        }
        grant.hideInput(locator)
        XCTAssertNil(grant.input)
        let removed = try SharedChapterHistory(page(), prompt: task.prompt, input: grant.input)
        let collapsed = try SharedChapterHistory.read(removed.encode(), requested: 1, displaying: nil)
        XCTAssertNil(collapsed.input)
        XCTAssertNil(collapsed.chapters.first?.turns)
        grant.showInput(locator, for: task, until: until)
        grant.revoke()
        grant.showInput(locator, for: task, until: until)
        XCTAssertNil(grant.input)
    }

    func testRejectsUntrustedRangesTextPathsAndOverflow() throws {
        let shared = try SharedChapterHistory(page(), prompt: "")
        let body = try shared.encode()
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let chapter = try XCTUnwrap((fields["chapters"] as? [[String: Any]])?.first)
        for invalid in [
            ["first": 2, "last": 1],
            ["first": 1, "last": Int.max],
            ["first": 1, "last": 2, "summary": "Excerpt · raw"],
            ["first": 1, "last": 2, "summary": "Open c:\\private"],
            ["first": 1, "last": 2, "summary": String(repeating: "a", count: 2049)],
        ] as [[String: Any]] {
            fields["chapters"] = [invalid]
            XCTAssertThrowsError(try SharedChapterHistory.read(JSONSerialization.data(withJSONObject: fields), expand: nil))
        }
        fields["chapters"] = [chapter, chapter]
        XCTAssertThrowsError(try SharedChapterHistory.read(JSONSerialization.data(withJSONObject: fields), expand: 1))
        XCTAssertThrowsError(try SharedChapterHistory.read(Data(repeating: 0, count: 400_000), expand: nil))
    }
}
