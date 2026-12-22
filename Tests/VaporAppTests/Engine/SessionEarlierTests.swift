// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Observation
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionEarlierTests: XCTestCase {
    private typealias Fixture = SnapshotRenderer.SceneFixture

    private func page(_ request: SessionChapterRequest, _ fixture: Fixture, count: Int = 4,
                      first: String = "Café", last: String? = nil) throws -> SessionChapters? {
        XCTAssertEqual(request.expand, 1)
        XCTAssertNil(request.earlier)
        XCTAssertNil(request.timeline)
        let trail = try XCTUnwrap(SessionSummaryRequest.Selection(fixture.task, host: "studio")?.trailID)
        let turns: [[String: Any]] = (1...count).map { number in
            let text = number == count ? (last ?? fixture.latest) : number == 1 ? first : "Checked page \(number)."
            return ["turn": number, "exchange_id": "proof-\(number)", "summary": text]
        }
        let chapter: [String: Any] = [
            "first_turn": 1, "last_turn": count, "title": "Field guide proof", "turns": turns,
            "summary": "We checked the page order and the bird index against the print layout."
        ]
        let response: [String: Any] = [
            "host_id": "studio", "task_id": "press-proof", "session_id": "wrapper",
            "trail_session_id": trail, "state": "ready", "source": "supplied_digests", "chapters": [chapter]
        ]
        return try request.read(JSONSerialization.data(withJSONObject: response))
    }

    private func digest(_ row: TaskRecord, latest: Int, text: String, preview: Bool = false) throws -> SessionSummary {
        let features = DaemonFeatures(version: nil, features: [SessionSummaryRequest.boundFeature], host: "studio")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [row], features: features, local: true))
        var item: [String: Any] = [
            "task_id": row.id, "session_id": try XCTUnwrap(row.sessionId), "source": "supplied_digests",
            "trail_session_id": try XCTUnwrap(batch.tasks.first?.trailID),
            "chapter": ["first_turn": 1, "last_turn": latest, "title": "Field guide proof",
                        "summary": "We checked the page order and the bird index against the print layout."],
            "latest_turn": ["turn": latest, "exchange_id": "proof-\(latest)", "summary": text]
        ]
        if preview {
            item["pending_from"] = latest + 1
            item["pending_turn"] = ["turn": latest + 1, "exchange_id": "next",
                                    "request": "Confirm the index.", "response": "Checked."] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["host_id": "studio", "sessions": [item]])
        return try XCTUnwrap(batch.read(data).first)
    }

    // spec[verify session.timeline.chapter-reader]
    func testInlineTurnsExcludeTheLatestAndBoundTheVisibleRange() async throws {
        let fixture = try Fixture(count: 1)
        defer { fixture.close() }
        fixture.restore(originals: true)
        await fixture.store.summaries.refresh?.value
        let model = MainWindowModel(defaults: nil)
        var serial: UInt64 = 0
        func next() -> UInt64 { serial += 1; return serial }
        for count in [0, 1, 32, 33, 8_192] {
            let earlier = SessionEarlier()
            let row = try digest(fixture.task, latest: count + 1, text: fixture.latest)
            var reader = VaporScene.Reader(id: fixture.selected, epoch: 1, title: "Proof")
            _ = earlier.project(&reader, task: fixture.task, summary: row, store: fixture.store,
                                model: model, next: next)
            guard count > 0, count < 8_192 else { XCTAssertNil(reader.earlier); continue }
            let offer = try XCTUnwrap(reader.earlier)
            let expected = Array((1...count).suffix(32))
            XCTAssertEqual(offer.first, expected.first)
            XCTAssertEqual(offer.last, count)
            XCTAssertEqual(offer.hasOlder, count > 32)
            XCTAssertNotEqual(offer.binding, 0)
            earlier.activate(offer, recheck: false, next: next, read: { request in
                try self.page(request, fixture, count: count + 1)
            }, current: { 1 })
            XCTAssertEqual(earlier.control?.hasOlder, offer.hasOlder)
            XCTAssertEqual(earlier.control?.binding, offer.binding)
            await earlier.pending?.value
            XCTAssertEqual(earlier.control?.rows.map(\.number), expected)
            XCTAssertEqual(earlier.control?.hasOlder, offer.hasOlder)
            XCTAssertEqual(earlier.control?.binding, offer.binding)
        }
    }

    // spec[verify session.timeline.live-history]
    func testSelectedRowObservationIgnoresAnotherSessionsPreviewExpiry() throws {
        let fixture = try Fixture(count: 1)
        defer { fixture.close() }
        let task = fixture.task
        let other = TaskRecord(id: "neighbor", prompt: "Index", title: "Next", provider: .codex,
                               cwd: "/fixture", project: "neighbor", rexSession: "two", sessionId: "second",
                               state: .idle, headline: "Index", createdAtSecs: 1, updatedAtSecs: 2, hostId: "studio",
                               facets: task.facets)
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_600, tasks: [task, other])
        let cache = store.summaries
        let selected = try digest(task, latest: 4, text: fixture.latest)
        let neighbor = try digest(other, latest: 3, text: "Proof.", preview: true)
        cache.installFixture([selected, neighbor], store: store)
        @MainActor final class Watch { var changed = false }
        let watch = Watch()
        withObservationTracking {
            _ = cache.summary(task)
        } onChange: {
            MainActor.assumeIsolated { watch.changed = true }
        }
        cache.installFixture([selected, neighbor.withoutPreview()], store: store)
        cache.installFixture([selected], store: store)
        XCTAssertFalse(watch.changed)
        cache.installFixture([], store: store)
        XCTAssertTrue(watch.changed)
    }

    // spec[verify summary.reader.recovery] spec[verify session.live.revocation]
    func testInitialExpansionCanCrossOneClockTickWithoutDisclosingAnOldAnswer() async throws {
        let fixture = try Fixture(count: 1)
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        fixture.restore(originals: true)
        try fixture.reply(1)
        await store.summaries.refresh?.value
        let summary = try XCTUnwrap(store.summaries.summary(fixture.task))
        let current = store.summaries.readerCheck(for: fixture.selected, active: true).revision
        var serial: UInt64 = 0
        func next() -> UInt64 { serial += 1; return serial }
        enum Scenario: CaseIterable { case before, during, expired, empty }
        for scenario in Scenario.allCases {
            var reader = VaporScene.Reader(id: fixture.selected, epoch: 1, title: "Proof")
            let earlier = SessionEarlier()
            func project() {
                _ = earlier.project(&reader, task: fixture.task, summary: summary, store: store, model: model, next: next)
            }
            project()
            var checks = 0, calls = 0
            earlier.activate(try XCTUnwrap(reader.earlier), recheck: false, next: next, read: { request in
                calls += 1
                project()
                XCTAssertEqual(reader.earlier?.state, .loading)
                if scenario == .empty { return nil }
                let old = scenario != .before && calls == 1
                return try self.page(request, fixture, first: old ? "Earlier answer." : "Confirmed.")
            }, current: {
                checks += 1
                if scenario == .expired && calls == 2 { return current &+ 1 }
                return checks == 1 || (scenario != .before && calls == 0) ? current &- 1 : current
            })
            await earlier.pending?.value
            XCTAssertEqual(calls, scenario == .before || scenario == .empty ? 1 : 2)
            if scenario == .expired || scenario == .empty {
                XCTAssertEqual(earlier.control?.state, .unavailable)
            } else {
                XCTAssertEqual(earlier.control?.rows.first?.passage.text, "Confirmed.")
            }
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify summary.reader.recovery]
    func testOnlyAnExplicitPressLoadsTheCurrentChapterAndAnEmptyReadNeedsRetry() async throws {
        let fixture = try Fixture(count: 1, includeReplyExcerpts: true)
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        try fixture.reply(1, excerpt: "A later reply.")
        await store.summaries.refresh?.value
        let unsupported = try XCTUnwrap(bindings.reader())
        XCTAssertNil(unsupported.earlier)
        fixture.restore(originals: true)
        await store.summaries.refresh?.value
        var calls = 0
        bindings.earlierActive = { false }
        bindings.readEarlier = { request in
            calls += 1
            if calls == 1 { return nil }
            if calls == 2 { return try self.page(request, fixture, last: "A superseded turn.") }
            return try self.page(request, fixture, first: "See https://press.invalid/guide")
        }
        let first = try XCTUnwrap(bindings.reader())
        let show = try XCTUnwrap(first.earlier)
        XCTAssertEqual([show.first, show.last], [1, 3])
        bindings.earlier(first, show)
        XCTAssertNil(bindings.earlierRead)
        bindings.earlierActive = { true }
        bindings.earlier(first, show)
        let reading = try XCTUnwrap(bindings.reader())
        let cancelled = try XCTUnwrap(bindings.earlierRead)
        bindings.earlier(reading, try XCTUnwrap(reading.earlier))
        await cancelled.value
        bindings.earlier(first, show)
        XCTAssertNil(bindings.earlierRead)
        XCTAssertEqual(calls, 0)
        let folded = try XCTUnwrap(bindings.reader())
        bindings.earlier(folded, try XCTUnwrap(folded.earlier))
        await bindings.earlierRead?.value
        let unavailable = try XCTUnwrap(bindings.reader())
        XCTAssertEqual(unavailable.earlier?.state, .unavailable)
        XCTAssertEqual(unavailable.earlier?.binding, show.binding)
        XCTAssertNil(bindings.earlierRead)
        XCTAssertEqual(calls, 1)
        bindings.earlier(unavailable, try XCTUnwrap(unavailable.earlier))
        await bindings.earlierRead?.value
        let mismatch = try XCTUnwrap(bindings.reader())
        XCTAssertEqual(mismatch.earlier?.state, .unavailable)
        XCTAssertNil(bindings.earlierRead)
        XCTAssertEqual(calls, 2)
        bindings.earlier(mismatch, try XCTUnwrap(mismatch.earlier))
        await bindings.earlierRead?.value
        let expanded = try XCTUnwrap(bindings.reader())
        guard case .expanded(let turns) = expanded.earlier?.state else { return XCTFail("Missing earlier turns") }
        XCTAssertEqual(turns.map(\.number), [1, 2, 3])
        XCTAssertTrue(turns.allSatisfy(\.generated))
        XCTAssertEqual(expanded.completed?.number, 4)
        XCTAssertEqual(expanded.latest, "A later reply.")
        XCTAssertEqual(expanded.originals, first.originals)
        XCTAssertEqual(fixture.originalReads, 0)
        let passage = turns[0].passage
        let target = VaporScene.Target(id: "review", epoch: expanded.epoch, intent: .action("review"),
                                       edit: passage.revision, session: expanded.id)
        XCTAssertTrue(bindings.permits(passage, target: target))
        bindings.earlier(expanded, try XCTUnwrap(expanded.earlier))
        XCTAssertFalse(bindings.permits(passage))
        XCTAssertEqual(bindings.reader()?.earlier?.state, .folded)
        XCTAssertEqual(calls, 3)
    }

    // spec[verify session.timeline.live-history] spec[verify markdown.source.utf8]
    func testForegroundCheckReusesUnchangedTurnsAndNeverReopensAFoldedChapter() async throws {
        let fixture = try Fixture(count: 1)
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        fixture.restore(originals: true)
        try fixture.reply(1)
        await store.summaries.refresh?.value
        let summary = try XCTUnwrap(store.summaries.summary(fixture.task))
        var reader = VaporScene.Reader(id: fixture.selected, epoch: 1, title: "Proof")
        let earlier = SessionEarlier()
        var serial: UInt64 = 0
        func next() -> UInt64 { serial += 1; return serial }
        func project() -> VaporScene.Earlier? {
            earlier.project(&reader, task: fixture.task, summary: summary, store: store, model: model, next: next)
        }
        var clock = store.summaries.readerCheck(for: reader.id, active: true).revision &- 1
        var calls = 0
        var first = "Café"
        func activate(_ control: VaporScene.Earlier, check: Bool) {
            earlier.activate(control, recheck: check, next: next, read: { request in
                calls += 1
                return try self.page(request, fixture, first: first)
            }, current: { clock })
        }
        XCTAssertNil(project())
        let show = try XCTUnwrap(reader.earlier)
        activate(show, check: false)
        await earlier.pending?.value
        let old = try XCTUnwrap(project())
        let passage = try XCTUnwrap(old.rows.first?.passage)
        clock &+= 1
        XCTAssertFalse(earlier.permits(passage, revision: clock))
        activate(old, check: true)
        XCTAssertNil(project())
        await earlier.pending?.value
        XCTAssertNil(project())
        XCTAssertEqual(reader.earlier, old)
        XCTAssertTrue(earlier.permits(passage, revision: clock))
        clock &+= 1
        first = "Cafe\u{301}"
        activate(old, check: true)
        await earlier.pending?.value
        let corrected = try XCTUnwrap(earlier.control)
        XCTAssertNotEqual(old.revision, corrected.revision)
        XCTAssertEqual(corrected.binding, old.binding)
        XCTAssertFalse(earlier.permits(passage, revision: clock))
        XCTAssertTrue(corrected.rows[0].passage.text.utf8.elementsEqual(first.utf8))
        XCTAssertTrue(corrected.rows[1].passage === old.rows[1].passage)
        clock &+= 1
        activate(corrected, check: true)
        let late = try XCTUnwrap(earlier.pending)
        activate(corrected, check: false)
        await late.value
        XCTAssertNil(project())
        XCTAssertEqual(reader.earlier?.state, .folded)
        XCTAssertEqual(calls, 3)
    }

    // spec[verify session.live.revocation] spec[verify session.timeline.live-history]
    func testWithdrawnChapterCannotBeRestoredByAnEarlierAnswerOrOldPress() async throws {
        let fixture = try Fixture(count: 1)
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        fixture.restore(originals: true)
        try fixture.reply(1)
        await store.summaries.refresh?.value
        bindings.earlierActive = { true }
        var calls = 0
        bindings.readEarlier = { request in
            calls += 1
            let result = try self.page(request, fixture)
            fixture.withholdSummary()
            await store.summaries.refresh?.value
            try fixture.reply(1)
            await store.summaries.refresh?.value
            return result
        }
        let initial = try XCTUnwrap(bindings.reader())
        let show = try XCTUnwrap(initial.earlier)
        bindings.earlier(initial, show)
        let late = try XCTUnwrap(bindings.earlierRead)
        await late.value
        XCTAssertTrue(late.isCancelled)
        let rebound = try XCTUnwrap(bindings.reader())
        XCTAssertEqual(rebound.earlier?.state, .folded)
        XCTAssertNotEqual(rebound.earlier?.revision, show.revision)
        XCTAssertNotEqual(rebound.earlier?.binding, show.binding)
        bindings.earlier(initial, show)
        XCTAssertNil(bindings.earlierRead)
        XCTAssertEqual(calls, 1)
        fixture.showFallback()
        await store.summaries.refresh?.value
        XCTAssertNil(bindings.reader()?.earlier)
    }
}
