// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import os
import VaporMacCore
import XCTest
@testable import VaporUI

@MainActor
final class SessionSlotScopeTests: XCTestCase {
    private func task(_ host: String?, id: String = "same", session: String = "wrapper",
                      account: String = "account", native: String? = "conversation",
                      headline: String = "Reading files", provider: ProviderKind = .codex,
                      project: String = "app", updated: UInt64 = 2, state: TaskState = .working) -> VaporTask {
        var task = VaporTask(id: id, prompt: "Read this", title: "Review", provider: provider, cwd: "/work",
                             project: project, rexSession: "app", accountId: account, sessionId: session, state: state,
                             headline: headline, createdAtSecs: 1, updatedAtSecs: updated, hostId: host)
        if let native {
            task.facets["vapor.native_session"] = .object(["provider": .string("codex"), "id": .string(native)])
        }
        return task
    }

    private func read(_ tasks: [VaporTask], host: String?) async -> VaporSessionSlotProjection {
        await VaporSessionSlotProjection.resolve(tasks: tasks, hostId: host, remote: false, runtime: VaporAppCoreBridge()) {
            _, _, target in
            let label = target == nil ? "Local" : (SessionIdentity.same(target, "café") ? "First" : "Second")
            let node = JSONValue.object(["kind": .string("badge_pill"), "label": .string(label)])
            return ["same": ["session.row.badges": node], "café": ["session.row.badges": node],
                    "": ["composer.chips": node]]
        }
    }

    // spec[verify sync.compat.released-apps+2]
    func testOnlyUnchangedDeviceRowsCanReuseAnEarlierEvaluation() async throws {
        typealias Projection = VaporSessionSlotProjection
        let runtime = VaporAppCoreBridge()
        let first = task("studio")
        var second = task("studio", id: "two")
        second.facets["test"] = .string("café")
        func load(_ rows: [VaporTask], previous: Projection.Fallback = .init()) async -> Projection.Batch {
            await Projection.batch(tasks: rows, hostId: nil, remote: true, runtime: runtime, previous: previous) { _, _, _ in nil }
        }
        let initial = await load([first, second])
        let cached = try XCTUnwrap(initial.fallback.rows[first.hostIdentity])
        let other = try XCTUnwrap(initial.fallback.rows[second.hostIdentity])
        let original = SessionSlotLoader.Input(records: [second], mode: nil, host: nil)
        second.facets["test"] = .string("cafe\u{301}")
        XCTAssertNotEqual(original, .init(records: [second], mode: nil, host: nil))
        let changed = await load([second, first], previous: initial.fallback)
        XCTAssertTrue(changed.fallback.rows[first.hostIdentity] === cached)
        XCTAssertFalse(changed.fallback.rows[second.hostIdentity] === other)
        let cold = await load([second, first])
        XCTAssertEqual(changed.projection, cold.projection)
        let rebound = await load([task("studio", native: nil)], previous: initial.fallback)
        XCTAssertFalse(rebound.fallback.rows[first.hostIdentity] === cached)

        let bare = task(nil, id: "bare")
        let mixed = await load([bare, task("café")])
        let before = try XCTUnwrap(mixed.fallback.rows[bare.hostIdentity])
        let shifted = await load([bare, task("cafe\u{301}")], previous: mixed.fallback)
        XCTAssertFalse(shifted.fallback.rows[bare.hostIdentity] === before)

        let custom = OSAllocatedUnfairLock(initialState: 0)
        runtime.registerLens(.init(id: "test", pluginId: "synthetic", slot: .sessionRowBadges, advice: .replace) { _, _ in
            custom.withLock { $0 += 1 }
            return .defaultSlot
        })
        let next = await load([first], previous: initial.fallback)
        XCTAssertEqual(custom.withLock { $0 }, 1)
        XCTAssertTrue(next.fallback.rows.isEmpty)
        runtime.resetCustomLenses()
        let restored = await load([first], previous: initial.fallback)
        XCTAssertFalse(restored.fallback.rows[first.hostIdentity] === cached)
    }

    // spec[verify session.grid.scale]
    func testSlotInputComparisonMatchesFullReadsAcrossFiltersMovesAndInterruptedUpdates() {
        typealias Input = SessionSlotLoader.Input
        let lead = task("other", id: "lead", updated: 60)
        let first = task("studio", id: "one", headline: "café", updated: 40)
        let second = task("studio", id: "two", updated: 20)
        for selected in [nil, "studio", "other", "missing"] {
            var state = PoolState(tasks: [second, lead, first])
            state.selectedHostId = selected
            var reads: [Input] = []
            func save(_ next: VaporTask? = nil) {
                if let next { _ = PoolReducer.reduce(state: &state, event: .taskUpdated(next), nowSecs: 300) }
                reads.append(Input(pool: state, mode: nil))
            }
            save(first)
            save(first)
            save(task("studio", id: "one", headline: "cafe\u{301}", updated: 40))
            if selected == nil || selected == "studio" { XCTAssertNotEqual(reads[1], reads[2]) }
            save(second)
            save(task("studio", id: "two", updated: 80))
            save(task("other", id: "lead", headline: "Editing", updated: 60))
            save(task("studio", id: "one", session: "another", updated: 40))
            state.tasks[0].facets["label"] = .string("Direct edit")
            save()
            state.tasks.append(first)
            save(first)
            save(task("studio", id: "one", updated: 120))
            state.selectedHostId = selected == nil ? "studio" : nil
            save()
            reads.append(Input(pool: state, mode: .local(.defaultLocal)))
            for a in reads {
                let full = Input(records: a.records, mode: a.mode, host: a.host)
                for b in reads {
                    let other = Input(records: b.records, mode: b.mode, host: b.host)
                    XCTAssertEqual(a == b, full == other)
                    XCTAssertEqual(a == other, full == other)
                }
            }
        }
    }

    // spec[verify session.grid.scale]
    func testIdenticalEventReusesTheListButEditsAndRefreshesInvalidateIt() {
        let n = PoolState.maxTrackedTasks
        let rows = (0..<n).map { task("studio", id: "row-\($0)", updated: UInt64(n - $0)) }
        let last = rows[n - 1]
        var state = PoolState()
        PoolReducer.setTasks(state: &state, tasks: rows)
        let initial = state.sessionListRevision
        let baseline = SessionSlotLoader.Input(pool: state, mode: nil)
        func deliver(_ row: VaporTask) {
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row), nowSecs: 200)
        }
        deliver(last)
        XCTAssertEqual(state.sessionListRevision, initial)
        XCTAssertEqual(baseline, SessionSlotLoader.Input(pool: state, mode: nil))
        var edit = last
        edit.facets["sample"] = .object(["prompt": .string("café")])
        deliver(edit)
        let first = state.sessionListRevision
        XCTAssertNotEqual(first, initial)
        deliver(edit)
        XCTAssertEqual(state.sessionListRevision, first)
        XCTAssertEqual(state.changedSession(since: initial)?.id, last.id)
        edit.facets["sample"] = .object(["prompt": .string("cafe\u{301}")])
        deliver(edit)
        XCTAssertNotEqual(state.sessionListRevision, first)
        XCTAssertNil(state.changedSession(since: initial))
        let changed = state.sessionListRevision
        let fresh = state.tasks
        PoolReducer.setTasks(state: &state, tasks: fresh)
        XCTAssertNotEqual(state.sessionListRevision, changed)
        XCTAssertNil(state.changedSession(since: changed))
    }

    // spec[verify session.grid.scale]
    func testAnEventWithdrawsReboundControlsBeforeTheDeviceReadAndNeverAdmitsADuplicate() async {
        let first = task("studio")
        let second = task("studio", id: "two")
        for records in [[first, second], [first, second, first]] {
            var state = PoolState(tasks: records)
            let publication = SessionSlotLoader.Publication()
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(second), nowSecs: 2)
            let start = publication.request(.init(pool: state, mode: nil), grants: 0)
            let ticket = publication.begin(start)
            let response = await read(state.tasks, host: "studio")
            publication.publish(response, ticket: ticket)
            func verify() {
                let input = SessionSlotLoader.Input(pool: state, mode: nil)
                let incremental = publication.request(input, grants: 0)
                let rebuilt = SessionSlotLoader.Request(input: input, grants: 0)
                XCTAssertEqual(publication.visible(incremental), publication.visible(rebuilt))
                _ = publication.begin(incremental)
            }
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(task("studio", id: "two", updated: 3)), nowSecs: 3)
            verify()
            let next = task("studio", native: "other", updated: 4)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(next), nowSecs: 4)
            verify()
            state.selectedHostId = "elsewhere"
            verify()
            state.selectedHostId = nil
            state.tasks.append(first)
            verify()
        }
    }

    #if DEBUG
    // spec[verify session.grid.scale] spec[verify sync.compat.released-apps+2]
    func testAdjacentActivityRetainsControlsUntilTheBindingOrHostSetChanges() async throws {
        let original = task("studio")
        let other = task("studio", id: "two")
        var pool = PoolState()
        PoolReducer.setTasks(state: &pool, tasks: [original, other, task("remote", id: "three")])
        let publication = SessionSlotLoader.Publication()
        func request(_ edit: VaporTask? = nil) -> SessionSlotLoader.Request {
            if let edit { _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(edit), nowSecs: 9) }
            return publication.request(.init(pool: pool, mode: nil), grants: 0)
        }
        let initial = request()
        let ticket = publication.begin(initial)
        let batch = await VaporSessionSlotProjection.batch(input: initial.input, remote: true,
            runtime: VaporAppCoreBridge(), previous: .init()) { _, _, _ in nil }
        let cached = try XCTUnwrap(batch.fallback.rows[original.hostIdentity])
        let kept = try XCTUnwrap(batch.fallback.rows[other.hostIdentity])
        let reply = await read(pool.tasks, host: nil)
        publication.publish(reply, ticket: ticket, fallback: batch.fallback)
        let label = VaporViewNode.badgePill(text: "Second")
        let baseline = publication.filterPasses
        for time in 3...6 {
            let next = request(task("studio", headline: "Reading file \(time)", updated: UInt64(time)))
            XCTAssertEqual(publication.presented(next).node(.sessionRowBadges, task: original), label)
            XCTAssertTrue(publication.start(next).previous.rows[original.hostIdentity] === cached)
        }
        XCTAssertEqual(publication.filterPasses, baseline)
        let replacement = task("studio", native: "new", updated: 7)
        let changed = request(replacement)
        XCTAssertEqual(publication.presented(changed).node(.sessionRowBadges, task: original), .defaultSlot)
        let before = publication.start(changed)
        XCTAssertNil(before.previous.rows[original.hostIdentity])
        XCTAssertTrue(before.previous.rows[other.hostIdentity] === kept)
        XCTAssertGreaterThan(publication.filterPasses, baseline)

        // The draft host and the unambiguous bindings can both stay the same
        // while two ambiguous rows introduce a third host.
        let ambiguous = task("elsewhere", id: "duplicate")
        pool.tasks += [ambiguous, ambiguous]
        XCTAssertTrue(publication.start(request()).previous.rows.isEmpty)
    }

    // spec[verify session.grid.scale]
    func testOneAcceptedEventEncodesOnlyThatDeviceRowAndSkippedEventsRecheckTheList() async throws {
        typealias Projection = VaporSessionSlotProjection
        let runtime = VaporAppCoreBridge()
        let n = PoolState.maxTrackedTasks
        let rows = (0..<n).map { task("studio", id: "row-\($0)") }
        var state = PoolState(tasks: rows)
        let start = ContinuousClock.now
        let reads = OSAllocatedUnfairLock(initialState: [Int]())
        func load(_ previous: Projection.Fallback = .init(), elapsed: Int = 0) async -> Projection.Batch {
            await Projection.batch(input: .init(pool: state, mode: nil), remote: true, runtime: runtime,
                                   previous: previous, now: { start + .seconds(elapsed) }) { ids, _, _ in
                reads.withLock { $0.append(ids.count) }
                return nil
            }
        }
        func edit(_ index: Int, _ tick: UInt64) {
            let row = task("studio", id: rows[index].id, headline: "Reading file \(tick)", updated: tick)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row), nowSecs: tick)
        }

        edit(1, 3)
        let initial = await load()
        XCTAssertEqual(initial.encodedRows, n)
        edit(n - 1, 4)
        let warm = await load(initial.fallback)
        XCTAssertEqual(warm.encodedRows, 1)
        // The device may save work. Every requested daemon ID must still be read.
        XCTAssertEqual(reads.withLock { $0 }, [n, n])
        XCTAssertTrue(warm.fallback.rows[rows[1].hostIdentity] === initial.fallback.rows[rows[1].hostIdentity])
        XCTAssertFalse(warm.fallback.rows[rows[n - 1].hostIdentity] === initial.fallback.rows[rows[n - 1].hostIdentity])
        let fresh = await load()
        XCTAssertEqual(warm.projection, fresh.projection)
        XCTAssertEqual(warm.fallback.rows.mapValues(\.digest), fresh.fallback.rows.mapValues(\.digest))

        edit(3, 5)
        edit(4, 6)
        let skipped = await load(warm.fallback)
        XCTAssertEqual(skipped.encodedRows, n)
        state.tasks[0].facets["caption"] = .string("cafe\u{301}")
        let direct = await load(skipped.fallback)
        XCTAssertEqual(direct.encodedRows, n)
        let expired = await load(direct.fallback, elapsed: 15)
        XCTAssertEqual(expired.encodedRows, n)
    }
    #endif

    func testDeviceRefreshDeadlineDoesNotSlideWhenAnotherRowChanges() async throws {
        typealias Projection = VaporSessionSlotProjection
        let runtime = VaporAppCoreBridge()
        let record = task("studio")
        let start = ContinuousClock.now
        func load(_ elapsed: Int, _ previous: Projection.Fallback = .init()) async -> Projection.Fallback {
            let rows = [record, task("studio", id: "two", headline: "Update \(elapsed)")]
            return await Projection.batch(tasks: rows, hostId: "studio", remote: true, runtime: runtime,
                                          previous: previous, now: { start + .seconds(elapsed) }) { _, _, _ in nil }.fallback
        }
        let initial = await load(0)
        let cached = try XCTUnwrap(initial.rows[record.hostIdentity])
        let warm = await load(14, initial)
        XCTAssertTrue(warm.rows[record.hostIdentity] === cached)
        let refreshed = await load(15, warm)
        XCTAssertFalse(refreshed.rows[record.hostIdentity] === cached)
        XCTAssertEqual(refreshed.rows.count, 2)
    }

    func testSupersededReadKeepsOnlyEligibleUnchangedDeviceRows() async throws {
        typealias Projection = VaporSessionSlotProjection
        let runtime = VaporAppCoreBridge()
        let first = task("studio")
        let second = task("studio", id: "two")
        let third = task("studio", id: "three")
        let initial = [first, second, third]
        func request(_ rows: [VaporTask]) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: "studio"), grants: 0)
        }
        func load(_ rows: [VaporTask], previous: Projection.Fallback = .init()) async -> Projection.Batch {
            await Projection.batch(tasks: rows, hostId: "studio", remote: true, runtime: runtime,
                                   previous: previous) { _, _, _ in nil }
        }
        let value = await load(initial)
        let cached = try XCTUnwrap(value.fallback.rows[first.hostIdentity])
        let other = try XCTUnwrap(value.fallback.rows[second.hostIdentity])
        let changed = task("studio", id: "two", headline: "Reviewing the test")
        for transient in [[], [third, third], [task("studio", id: "three", native: nil)]] {
            let publication = SessionSlotLoader.Publication()
            let firstRead = publication.start(request(initial))
            publication.publish(value.projection, ticket: firstRead.ticket, fallback: value.fallback)
            let stale = publication.start(request([first, changed] + transient))
            let final = [third, changed, first]
            let current = publication.start(request(final))
            XCTAssertTrue(current.previous.rows[first.hostIdentity] === cached)
            XCTAssertNil(current.previous.rows[third.hostIdentity])
            let next = await load(final, previous: current.previous)
            XCTAssertTrue(next.fallback.rows[first.hostIdentity] === cached)
            XCTAssertFalse(next.fallback.rows[second.hostIdentity] === other)
            publication.publish(next.projection, ticket: current.ticket, fallback: next.fallback)
            publication.publish(.init(), ticket: stale.ticket)
            XCTAssertTrue(publication.start(request(final)).previous.rows[first.hostIdentity] === cached)
        }
    }

    func testAuthoritativeRowsComposerAndGrantChangesAlwaysGetAFreshRead() async throws {
        typealias Projection = VaporSessionSlotProjection
        let runtime = VaporAppCoreBridge()
        let record = task("studio")
        let first = await Projection.batch(tasks: [record], hostId: "studio", remote: false,
                                           runtime: runtime, previous: .init()) { _, _, _ in nil }
        let entry = try XCTUnwrap(first.fallback.rows[record.hostIdentity])
        let fresh = await Projection.batch(tasks: [record], hostId: "studio", remote: false,
                                           runtime: runtime, previous: first.fallback) { ids, _, host in
            XCTAssertEqual(host, "studio")
            XCTAssertEqual(ids, ["same"])
            let node = JSONValue.object(["kind": .string("badge_pill"), "label": .string("From host")])
            return ["same": ["session.row.badges": node], "": ["composer.chips": node]]
        }
        XCTAssertTrue(fresh.fallback.rows.isEmpty)
        XCTAssertEqual(fresh.projection.node(.sessionRowBadges, task: record), .badgePill(text: "From host"))
        XCTAssertEqual(fresh.projection.node(.composerChips, task: nil), .badgePill(text: "From host"))

        func request(grants: Int = 0, host: String? = "studio", mode: RelayConnectionMode? = nil) -> SessionSlotLoader.Request {
            .init(input: .init(records: [record], mode: mode, host: host), grants: grants)
        }
        for change in [request(grants: 1), request(host: "other"), request(mode: .local(.defaultLocal))] {
            let publication = SessionSlotLoader.Publication()
            let read = publication.start(request())
            publication.publish(first.projection, ticket: read.ticket, fallback: first.fallback)
            let repeatRead = publication.start(request())
            XCTAssertTrue(repeatRead.previous.rows[record.hostIdentity] === entry)
            publication.publish(first.projection, ticket: repeatRead.ticket, fallback: first.fallback)
            XCTAssertTrue(publication.start(change).previous.rows.isEmpty)
            publication.publish(first.projection, ticket: repeatRead.ticket, fallback: first.fallback)
            XCTAssertTrue(publication.start(request()).previous.rows.isEmpty)
        }
    }

    // spec[verify sync.compat.released-apps+2]
    func testAWithdrawnBatchStopsBeforeTheNextDeviceLens() async {
        let records = [task("studio"), task("studio", id: "another")]
        let runtime = VaporAppCoreBridge()
        let visited = OSAllocatedUnfairLock(initialState: [String]())
        runtime.registerLens(.init(id: "test", pluginId: "synthetic", slot: .sessionRowBadges, advice: .replace) { input, _ in
            if let id = input.task?.id { visited.withLock { $0.append(id) } }
            withUnsafeCurrentTask { $0?.cancel() }
            return .defaultSlot
        })
        let cancelled = Task {
            await VaporSessionSlotProjection.resolve(tasks: records, hostId: "studio", remote: false, runtime: runtime) { _, _, _ in nil }
        }
        _ = await cancelled.value
        XCTAssertEqual(visited.withLock { $0 }, ["same"])
    }

    func testAByteOnlyPromptChangeRestartsProjection() {
        func input(_ prompt: String) -> SessionSlotLoader.Input {
            let row = VaporTask(id: "sample", prompt: prompt, title: "", provider: .codex, cwd: "/work",
                                project: "app", rexSession: "app", state: .working, headline: "",
                                createdAtSecs: 1, updatedAtSecs: 2)
            return .init(records: [row], mode: nil, host: nil)
        }
        XCTAssertNotEqual(input("café"), input("cafe\u{301}"))
    }

    // spec[verify sync.compat.released-apps+2]
    func testTwoMacsWithTheSameSessionIDKeepTheirOwnRows() async {
        let first = task("café")
        let second = task("cafe\u{301}")
        let both = await read([first, second], host: nil)
        XCTAssertEqual(both.node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        XCTAssertEqual(both.node(.sessionRowBadges, task: second), .badgePill(text: "Second"))
        let selected = await read([first, second], host: first.hostId)
        XCTAssertEqual(selected.node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        XCTAssertEqual(selected.node(.sessionRowBadges, task: second), .defaultSlot)
        XCTAssertEqual(selected.node(.composerChips, task: nil), .badgePill(text: "First"))
        let local = await read([task(nil)], host: nil)
        XCTAssertEqual(local.node(.sessionRowBadges, task: task(nil)), .badgePill(text: "Local"))
        let empty = await read([], host: nil)
        XCTAssertEqual(empty.node(.composerChips, task: nil), .badgePill(text: "Local"))
    }

    func testAStoredRowCannotFollowTheSameWrapperToAnotherConversation() async {
        let current = task("café", session: "café", account: "café", native: "café")
        let value = await read([current], host: current.hostId)
        XCTAssertEqual(value.node(.sessionRowBadges, task: current), .badgePill(text: "First"))
        for next in [
            task("café", session: "cafe\u{301}", account: "café", native: "café"),
            task("café", session: "café", account: "cafe\u{301}", native: "café"),
            task("café", session: "café", account: "café", native: "cafe\u{301}"),
            task("café", session: "café", account: "café", native: nil),
        ] {
            XCTAssertEqual(value.node(.sessionRowBadges, task: next), .defaultSlot)
        }
        let other = task("café", id: "cafe\u{301}")
        let mismatched = await read([other], host: other.hostId)
        XCTAssertNotEqual(mismatched.node(.sessionRowBadges, task: other), .badgePill(text: "First"))
    }

    // spec[verify sync.compat.released-apps+2]
    func testRecheckedControlsRequireTheSameProjectAndCompleteNativeFacet() async {
        func row(project: String = "café", account: JSONValue = "café", provider: String = "codex",
                 headline: String = "Reading files") -> VaporTask {
            var row = task("studio", headline: headline, project: project)
            row.facets["vapor.native_session"] = .object([
                "id": .string("conversation"), "provider": .string(provider), "account_id": account,
            ])
            return row
        }
        func request(_ row: VaporTask) -> SessionSlotLoader.Request {
            .init(input: .init(records: [row], mode: nil, host: "studio"), grants: 0)
        }
        let current = row()
        let publication = SessionSlotLoader.Publication()
        let ticket = publication.begin(request(current))
        publication.publish(await read([current], host: "studio"), ticket: ticket)
        let progress = row(headline: "Editing files")
        XCTAssertEqual(publication.visible(request(progress)).node(.sessionRowBadges, task: current), .badgePill(text: "Second"))
        XCTAssertNotNil(VaporSessionSlotProjection.actionTarget(current, in: [progress], selectedHost: "studio"))
        for replacement in [row(project: "cafe\u{301}"), row(account: "cafe\u{301}"), row(account: .null), row(provider: "claude")] {
            XCTAssertEqual(publication.visible(request(replacement)).node(.sessionRowBadges, task: current), .defaultSlot)
            XCTAssertNil(VaporSessionSlotProjection.actionTarget(current, in: [replacement], selectedHost: "studio"))
        }
    }

    func testAnUnknownProviderCannotInheritControlsThroughASecondSpelling() async {
        let current = task("studio", native: nil, provider: .unknown("café"))
        let changed = task("studio", native: nil, provider: .unknown("cafe\u{301}"))
        let value = await read([current], host: "studio")
        XCTAssertEqual(value.node(.sessionRowBadges, task: current), .badgePill(text: "Second"))
        XCTAssertEqual(value.node(.sessionRowBadges, task: changed), .defaultSlot)
        XCTAssertNil(VaporSessionSlotProjection.actionTarget(current, in: [changed], selectedHost: "studio"))
    }

    // spec[verify sync.compat.released-apps+2]
    func testASingleHostKeepsItsExactSelectionAndRejectsAmbiguousIDs() async {
        let first = task("café")
        let second = task("café", id: "café")
        let ambiguous = task("café", id: "cafe\u{301}")
        let rows = [second, first]
        let onHost = await read(rows, host: nil)
        XCTAssertEqual(onHost.node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        XCTAssertEqual(onHost.node(.sessionRowBadges, task: second), .badgePill(text: "First"))
        let elsewhere = await read(rows, host: "cafe\u{301}")
        XCTAssertEqual(elsewhere.node(.sessionRowBadges, task: first), .defaultSlot)
        let local = await read([task(nil)], host: "café")
        XCTAssertEqual(local.node(.sessionRowBadges, task: task(nil)), .badgePill(text: "First"))

        let target = VaporSessionSlotProjection.actionTarget
        XCTAssertNotNil(target(first, rows, first.hostId))
        XCTAssertNil(target(first, rows, "cafe\u{301}"))
        XCTAssertNil(target(first, rows, ""))
        XCTAssertNil(target(task(""), [task("")], nil))
        XCTAssertNil(target(task(nil), [first, task(nil)], nil))
        XCTAssertNil(target(second, rows + [ambiguous], first.hostId))
        XCTAssertNotNil(target(first, rows + [ambiguous], first.hostId))
    }

    // spec[verify session.grid.activity]
    func testDeviceRowsMatchIndividualSlotsForStockAndLegacyArt() async throws {
        let runtime = VaporAppCoreBridge()
        let digest = String(repeating: "a5", count: 32)
        var saved = task("studio", id: "saved")
        saved.facets["session-art"] = .object([
            "icon_sha256": .string(digest), "fallback_glyph": .string("V"), "accent_hex": .string("#33aacc")
        ])
        var legacy = task("studio", id: "legacy")
        legacy.facets["icon_sha256"] = .string("sha256:" + digest)
        var custom = task("studio", id: "custom")
        custom.facets["session-art"] = .object(["fallback_glyph": .string("F"), "accent_hex": .string("#44bbcc")])
        var malformed = task("studio", id: "malformed")
        malformed.facets["session-art"] = .object([
            "icon_sha256": .string(digest), "fallback_glyph": .string("two"), "accent_hex": .string("#123456")
        ])
        let ordinary = task("studio", id: "cafe\u{301}")
        let tasks = [ordinary, saved, legacy, custom, malformed]
        let result = await VaporSessionSlotProjection.batch(tasks: tasks, hostId: "studio", remote: true,
                                                           runtime: runtime, previous: .init()) { _, _, _ in nil }
        for record in tasks {
            for slot in VaporSlotId.allCases where slot != .workspacePages {
                let expected = runtime.evaluateTaskSlot(slot, task: record).sessionVisual(slot, record: record)
                XCTAssertEqual(result.projection.node(slot, task: record), expected, "\(record.id) \(slot.rawValue)")
            }
        }
        // A stock avatar should leave no tile in the cache to render again.
        for record in [ordinary, saved] {
            XCTAssertTrue(try XCTUnwrap(result.fallback.rows[record.hostIdentity]).slots.isEmpty)
        }
    }

    func testNativeAvatarUsesTheCurrentRecordWhileTheNextSlotReadIsPending() async {
        let runtime = VaporAppCoreBridge()
        let slot = VaporSlotId.sessionRowLeadingVisual
        func row(_ waiting: Bool) -> VaporTask {
            VaporTask(id: "manager", prompt: "Build", title: "Review", provider: .codex, cwd: "/work",
                      project: "app", rexSession: "app", state: waiting ? .waiting : .working,
                      headline: "", createdAtSecs: 1, updatedAtSecs: waiting ? 3 : 2,
                      attention: waiting ? TaskAttention(kind: .question, message: "Which build?", sinceSecs: 3) : nil)
        }
        let working = row(false), waiting = row(true)
        func read(_ record: VaporTask, fromHost: Bool) async -> VaporSessionSlotProjection {
            await VaporSessionSlotProjection.resolve(tasks: [record], hostId: nil, remote: false, runtime: runtime) { _, _, _ in
                guard fromHost else { return nil }
                let native = JSONValue.object(["kind": .string("default_slot")])
                return [record.id: [slot.rawValue: native, VaporSlotId.sessionDetailHeaderVisual.rawValue: native]]
            }
        }

        for fromHost in [false, true] {
            let before = await read(working, fromHost: fromHost)
            let after = await read(waiting, fromHost: fromHost)
            XCTAssertEqual(before.node(slot, task: waiting), .sessionAvatar(id: waiting.id, size: 18, status: .needsYou))
            XCTAssertEqual(before.node(.sessionDetailHeaderVisual, task: waiting),
                           .sessionAvatar(id: waiting.id, size: 20, status: .needsYou))
            XCTAssertEqual(after.node(slot, task: working), .sessionAvatar(id: working.id, size: 18, status: .working))
            XCTAssertEqual(before, after, "A native status change must not invalidate every session's slots")
        }

        // A device lens can deliberately return an avatar identical to the native one.
        let custom = VaporViewNode.sessionAvatar(id: working.id, size: 18, status: .working)
        let tile = VaporViewNode.iconTile(sha256: "", fallbackGlyph: "*")
        runtime.registerLens(.init(id: "custom", pluginId: "fixture", slot: slot, advice: .replace) { input, _ in
            input.task?.needsYou == true ? tile : custom
        })
        let initial = await read(working, fromHost: false)
        let changed = await read(waiting, fromHost: false)
        XCTAssertEqual(initial.node(slot, task: waiting), custom)
        XCTAssertEqual(changed.node(slot, task: waiting), tile)
        XCTAssertNotEqual(initial, changed)
    }

    func testNestedDefaultsReadTheCurrentMarkWithoutChangingCustomVisuals() async {
        let slot = VaporSlotId.sessionRowLeadingVisual
        let work = task(nil)
        let question = TaskAttention(kind: .question, message: "Continue?", sinceSecs: 3)
        let waiting = VaporTask(id: work.id, prompt: work.prompt, title: work.title, provider: work.provider,
                                cwd: work.cwd, project: work.project, rexSession: work.rexSession, accountId: work.accountId,
                                sessionId: work.sessionId, state: .waiting, headline: question.message,
                                createdAtSecs: work.createdAtSecs, updatedAtSecs: 3,
                                attention: question, facets: work.facets)
        let badge = VaporViewNode.badgePill(text: "Tests")
        let wire = JSONValue.object(["kind": .string("stack"), "axis": .string("horizontal"), "children": .array([
            .object(["kind": .string("default_slot")]),
            .object(["kind": .string("icon_tile"), "size_pt": .int(32), "child": .object(["kind": .string("default_slot")])]),
            .object(["kind": .string("badge_pill"), "label": .string("Tests")])
        ])])
        let runtime = VaporAppCoreBridge()
        func read(_ record: VaporTask) async -> VaporSessionSlotProjection {
            await VaporSessionSlotProjection.resolve(tasks: [record], hostId: nil, remote: false, runtime: runtime) { _, _, _ in
                [record.id: [slot.rawValue: wire]]
            }
        }
        let before = await read(work)
        let after = await read(waiting)
        XCTAssertEqual(before, after)
        let avatar = VaporViewNode.sessionAvatar(id: work.id, size: 18, status: .needsYou)
        XCTAssertEqual(before.node(slot, task: waiting), .stack(axis: .horizontal, spacingPt: 0, children: [
            avatar, .iconTile(sha256: "", sizePt: 32, statusMark: .needsYou, wrapsDefaultSlot: true), badge
        ]))

        let own = VaporViewNode.iconTile(sha256: "own", statusMark: .failed, wrapsDefaultSlot: true)
        let fixed = VaporViewNode.sessionAvatar(id: work.id, size: 18, status: .working)
        runtime.registerLens(.init(id: "custom", pluginId: "fixture", slot: slot, advice: .replace) { _, _ in
            .stack(axis: .horizontal, children: [.defaultSlot, own, fixed])
        })
        let local = await VaporSessionSlotProjection.resolve(tasks: [work], hostId: nil, remote: false, runtime: runtime) { _, _, _ in nil }
        XCTAssertEqual(local.node(slot, task: waiting), .stack(axis: .horizontal, children: [avatar, own, fixed]))
    }

    // spec[verify session.grid.activity]
    func testContinuousHeadlinesCoalesceLocalReadsWithoutDelayingTheLastOneAgain() async {
        let publication = SessionSlotLoader.Publication()
        let start = ContinuousClock.now
        var pool = PoolState()
        var sent: [Int] = []
        var clock = start
        for index in 0..<72 {
            clock = start.advanced(by: .milliseconds(index * 10))
            let row = task("studio", headline: "Reading file \(index)")
            _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(row), nowSecs: UInt64(index + 10))
            let input = SessionSlotLoader.Input(pool: pool, mode: .local(.defaultLocal))
            let ticket = publication.start(publication.request(input, grants: 0)).ticket
            let ready = await publication.admitHostRead(ticket, now: { clock }) { deadline in
                // A newer headline cancels this task before the deadline.
                // After the burst the final read runs without another event.
                guard index == 71 else { throw CancellationError() }
                clock = deadline
            }
            if ready { sent.append(index) }
        }
        XCTAssertEqual(sent, [0, 10, 20, 30, 40, 50, 60, 70, 71])
        XCTAssertEqual(clock, start.advanced(by: .milliseconds(800)))
    }

    func testHostReadCannotSurviveRebindingAndFreshGrantsNeverWait() async {
        let publication = SessionSlotLoader.Publication()
        let now = ContinuousClock.now
        var pool = PoolState()
        var tick: UInt64 = 10
        func start(_ row: VaporTask, grants: Int = 0) -> UUID {
            tick += 1
            _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(row), nowSecs: tick)
            let input = SessionSlotLoader.Input(pool: pool, mode: .local(.defaultLocal))
            return publication.start(publication.request(input, grants: grants)).ticket
        }
        func immediate(_ ticket: UUID) async {
            let admitted = await publication.admitHostRead(ticket, now: { now }) { _ in
                XCTFail("A new scope must read immediately")
            }
            XCTAssertTrue(admitted)
        }
        let row = task("studio")
        await immediate(start(row))
        let replacement = task("studio", session: "second")
        let editing = task("studio", headline: "Editing")
        let superseded = await publication.admitHostRead(start(editing), now: { now }) { _ in
            await immediate(start(replacement))
        }
        XCTAssertFalse(superseded)
        await immediate(start(replacement, grants: 1))
        let completed = task("studio", session: "second", state: .idle)
        await immediate(start(completed, grants: 1))
        await immediate(start(task("other"), grants: 1))
    }

    func testPublishingAChangeOnlyInvalidatesTheControlThatReadsIt() async {
        let a = task("studio"), b = task("studio", id: "other")
        let request = SessionSlotLoader.Request(input: .init(records: [a, b], mode: nil, host: "studio"), grants: 0)
        let publication = SessionSlotLoader.Publication()
        let ticket = publication.begin(request)
        let stable = OSAllocatedUnfairLock(initialState: 0)
        let changed = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            let display = publication.presented(request)
            _ = display.node(.sessionRowLeadingVisual, task: a)
            _ = display.node(.sessionRowContextMenu, task: a)
            _ = display.node(.sessionRowBadges, task: b)
            _ = display.node(.composerTools, task: nil)
        } onChange: {
            stable.withLock { $0 += 1 }
        }
        let display = publication.presented(request)
        withObservationTracking {
            XCTAssertEqual(display.node(.sessionRowBadges, task: a), .defaultSlot)
        } onChange: {
            changed.withLock { $0 += 1 }
        }

        let reply = await read([a, b], host: "studio")
        publication.publish(reply, ticket: ticket)
        XCTAssertEqual(changed.withLock { $0 }, 1)
        XCTAssertEqual(display.node(.sessionRowBadges, task: a), .badgePill(text: "Second"))
        XCTAssertEqual(display.node(.composerChips, task: nil), .badgePill(text: "Second"))
        XCTAssertEqual(stable.withLock { $0 }, 0)

        // A repeated read can remove a control while keeping the row.
        let next = publication.begin(request)
        publication.publish(.init(), ticket: next)
        XCTAssertEqual(display.node(.sessionRowBadges, task: a), .defaultSlot)
        XCTAssertEqual(display.node(.composerChips, task: nil), .defaultSlot)
        XCTAssertEqual(stable.withLock { $0 }, 0)
    }

    func testLiveMenusCannotFollowAReplacementOrReturnAfterWithdrawal() async {
        let original = task("studio"), another = task("studio", session: "other")
        func request(_ row: VaporTask, grants: Int = 0) -> SessionSlotLoader.Request {
            .init(input: .init(records: [row], mode: nil, host: "studio"), grants: grants)
        }
        let publication = SessionSlotLoader.Publication()
        let first = request(original)
        let ticket = publication.begin(first)
        let menu = VaporSlotId.sessionRowContextMenu
        let reply = await VaporSessionSlotProjection.resolve(tasks: [original], hostId: "studio", remote: true,
                                                              runtime: VaporAppCoreBridge()) { _, _, _ in
            ["same": [menu.rawValue: .object(["kind": .string("badge_pill"), "label": .string("Review")])]]
        }
        publication.publish(reply, ticket: ticket)
        let held = publication.presented(first)
        XCTAssertEqual(held.node(menu, task: original), .badgePill(text: "Review"))
        XCTAssertEqual(held.node(menu, task: another), .defaultSlot)
        XCTAssertEqual(publication.presented(request(another)).node(menu, task: original), .defaultSlot)
        let revoked = request(original, grants: 1)
        XCTAssertEqual(publication.presented(revoked).node(menu, task: original), .defaultSlot)
        let next = publication.begin(revoked)
        publication.publish(reply, ticket: ticket)
        XCTAssertEqual(publication.presented(revoked).node(menu, task: original), .defaultSlot)
        publication.publish(reply, ticket: next)
        XCTAssertEqual(publication.presented(revoked).node(menu, task: original), .badgePill(text: "Review"))
        XCTAssertEqual(held.node(menu, task: original), .defaultSlot)
        _ = publication.begin(request(another, grants: 1))
        XCTAssertEqual(publication.presented(revoked).node(menu, task: original), .defaultSlot)
    }

    func testOnlyChangedOrWithdrawnControlsInvalidateAnObservedProjection() async {
        let current = task("studio")
        let value = await read([current], host: "studio")
        func request(_ row: VaporTask) -> SessionSlotLoader.Request {
            .init(input: .init(records: [row], mode: nil, host: "studio"), grants: 0)
        }
        let publication = SessionSlotLoader.Publication()
        let first = request(current)
        let changes = OSAllocatedUnfairLock(initialState: 0)
        func observe(_ request: SessionSlotLoader.Request) {
            withObservationTracking {
                _ = publication.visible(request)
            } onChange: {
                changes.withLock { $0 += 1 }
            }
        }

        observe(first)
        let start = publication.start(first)
        XCTAssertEqual(changes.withLock { $0 }, 0)
        publication.publish(value, ticket: start.ticket)
        XCTAssertEqual(changes.withLock { $0 }, 1)

        observe(first)
        let again = publication.start(first)
        publication.publish(value, ticket: again.ticket)
        XCTAssertEqual(changes.withLock { $0 }, 1)

        let replacement = request(task("studio", native: "another"))
        let next = publication.start(replacement)
        XCTAssertEqual(changes.withLock { $0 }, 2)
        observe(replacement)
        publication.publish(value, ticket: again.ticket)
        XCTAssertEqual(changes.withLock { $0 }, 2)
        publication.publish(await read(replacement.input.records, host: "studio"), ticket: next.ticket)
        XCTAssertEqual(changes.withLock { $0 }, 3)
    }

    func testASecondSpellingRetiresThePublishedControlBeforeTheNextRead() async throws {
        let original = task("studio", id: "café")
        let duplicate = task("studio", id: "cafe\u{301}")
        let sibling = task("studio")
        let initial = [original, sibling]
        let value = await read(initial, host: "studio")
        let cached = await VaporSessionSlotProjection.batch(tasks: initial, hostId: "studio", remote: true,
                                                           runtime: VaporAppCoreBridge(), previous: .init()) { _, _, _ in nil }
        let kept = try XCTUnwrap(cached.fallback.rows[sibling.hostIdentity])
        XCTAssertNotNil(cached.fallback.rows[original.hostIdentity])
        func request(_ rows: [VaporTask]) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: "studio"), grants: 0)
        }
        let publication = SessionSlotLoader.Publication()
        let first = request(initial)
        let ticket = publication.begin(first)
        publication.publish(value, ticket: ticket, fallback: cached.fallback)
        XCTAssertEqual(publication.visible(first).node(.sessionRowBadges, task: original), .badgePill(text: "Second"))
        let changed = request([original, duplicate, sibling])
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: original), .defaultSlot)
        let next = publication.start(changed)
        XCTAssertNil(next.previous.rows[original.hostIdentity])
        XCTAssertTrue(next.previous.rows[sibling.hostIdentity] === kept)
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: sibling), .badgePill(text: "Second"))
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: original), .defaultSlot)
        XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: duplicate), .defaultSlot)
        XCTAssertNil(publication.start(first).previous.rows[original.hostIdentity])
        XCTAssertEqual(publication.visible(first).node(.sessionRowBadges, task: original), .defaultSlot)
    }

    func testObserverRestartsOnAnExactHostOrSessionChange() {
        func input(_ host: String?, task: VaporTask) -> SessionSlotLoader.Input {
            .init(records: [task], mode: nil, host: host)
        }
        XCTAssertNotEqual(input("café", task: task(nil)), input("cafe\u{301}", task: task(nil)))
        XCTAssertNotEqual(input(nil, task: task("café")), input(nil, task: task("cafe\u{301}")))
        XCTAssertNotEqual(input(nil, task: task(nil, session: "café")), input(nil, task: task(nil, session: "cafe\u{301}")))
        XCTAssertNotEqual(input(nil, task: task(nil, native: "café")), input(nil, task: task(nil, native: "cafe\u{301}")))
        let hash = String(repeating: "a", count: 64)
        let first = VaporIconTileView.ImageRequest(hash: hash, mode: nil, host: "café")
        let second = VaporIconTileView.ImageRequest(hash: hash, mode: nil, host: "cafe\u{301}")
        XCTAssertEqual(Set([first, second]).count, 2)
    }

    func testImplicitHostCannotLendTheNextMacItsComposerActions() async {
        let first = task("café")
        let second = task("cafe\u{301}")
        func request(_ rows: [VaporTask]) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: nil), grants: 0)
        }
        let publication = SessionSlotLoader.Publication()
        let selected = request([first])
        let ticket = publication.begin(selected)
        publication.publish(await read([first], host: nil), ticket: ticket)
        XCTAssertEqual(publication.visible(selected).node(.composerChips, task: nil), .badgePill(text: "First"))
        for changed in [request([second]), request([first, second]), request([])] {
            XCTAssertEqual(publication.visible(changed).node(.composerChips, task: nil), .defaultSlot)
        }
        let duplicate = await read([first, task(nil)], host: nil)
        XCTAssertEqual(duplicate.node(.sessionRowBadges, task: task(nil)), .defaultSlot)
    }

    func testAClosedSurfaceSkipsLiveSlotReadsAndReopensWithCurrentRows() throws {
        let client = VaporClient(mode: .local(.defaultLocal))
        var rows = [task("studio")]
        var snapshots = 0
        func loader(visible: Bool, client: VaporClient?) -> SessionSlotLoader {
            SessionSlotLoader(client: client, hostId: "studio", visible: visible) {
                snapshots += 1
                return rows
            }
        }
        let hidden = loader(visible: false, client: client)
        XCTAssertNil(hidden.input)
        XCTAssertNil(hidden.client)
        XCTAssertEqual(snapshots, 0)

        rows = [task("studio", id: "next")]
        let reopened = try XCTUnwrap(loader(visible: true, client: client).input)
        XCTAssertEqual(reopened.records.map(\.id), ["next"])
        XCTAssertEqual(reopened.mode, client.mode)
        XCTAssertEqual(reopened.host, "studio")
        // Offline snapshots have no window visibility event or live client.
        XCTAssertNotNil(loader(visible: false, client: nil).input)
        XCTAssertEqual(snapshots, 2)
    }

    func testOneMacBatchesItsIDsAndOnlyTheFirstPageSuppliesDraftActions() async {
        let rows = (0..<129).map { task("studio", id: "s\($0)") }
        let result = await VaporSessionSlotProjection.resolve(
            tasks: rows, hostId: "studio", remote: false, runtime: VaporAppCoreBridge()
        ) { ids, _, host in
            XCTAssertEqual(host, "studio")
            let node = JSONValue.object(["kind": .string("badge_pill"), "label": .string("Batch \(ids.count)")])
            var reply = Dictionary(uniqueKeysWithValues: ids.map { ($0, ["session.row.badges": node]) })
            reply[""] = ["composer.chips": node]
            return reply
        }
        XCTAssertEqual(result.node(.sessionRowBadges, task: rows[0]), .badgePill(text: "Batch 128"))
        XCTAssertEqual(result.node(.sessionRowBadges, task: rows[128]), .badgePill(text: "Batch 1"))
        XCTAssertEqual(result.node(.composerChips, task: nil), .badgePill(text: "Batch 128"))
        let ambiguous = [task(nil, id: "café"), task(nil, id: "cafe\u{301}")]
        let unavailable = await read(ambiguous, host: nil)
        for row in ambiguous { XCTAssertEqual(unavailable.node(.sessionRowBadges, task: row), .defaultSlot) }
    }

    func testLateReplyCannotRestoreWithdrawnControlsEvenAfterTheOriginalHostReturns() async {
        let first = task("café")
        let value = await read([first], host: first.hostId)
        func request(_ rows: [VaporTask], host: String? = "café", grants: Int = 0) -> SessionSlotLoader.Request {
            .init(input: .init(records: rows, mode: nil, host: host), grants: grants)
        }
        let original = request([first])
        for changed in [request([], host: "cafe\u{301}"), request([task("café", native: nil)]),
                        request([]), request([first], grants: 1)] {
            let publication = SessionSlotLoader.Publication()
            let stale = publication.begin(original)
            publication.publish(value, ticket: stale)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .badgePill(text: "First"))
            let other = publication.begin(changed)
            publication.publish(value, ticket: stale)
            XCTAssertEqual(publication.visible(changed).node(.sessionRowBadges, task: first), .defaultSlot)
            let current = publication.begin(original)
            publication.publish(value, ticket: stale)
            publication.publish(value, ticket: other)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .defaultSlot)
            publication.publish(value, ticket: current)
            XCTAssertEqual(publication.visible(original).node(.sessionRowBadges, task: first), .badgePill(text: "First"))
        }
    }
}
