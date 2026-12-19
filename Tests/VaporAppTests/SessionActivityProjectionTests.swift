// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionActivityProjectionTests: XCTestCase {
    private let now: UInt64 = 1_765_000_600

    private func row(_ id: String, host: String? = nil, state: TaskState = .working,
                     created: UInt64 = 100, updated: UInt64 = 200, headline: String = "Working",
                     wrapper: String? = nil, attention: TaskAttention? = nil, block: String? = nil,
                     origin: TaskOrigin? = nil, project: String = "vapor") -> TaskRecord {
        TaskRecord(id: id, prompt: "Build the project", title: "", provider: .codex, cwd: "/w",
                   project: project, rexSession: "", rexBlock: block, sessionId: wrapper, state: state, headline: headline,
                   createdAtSecs: created, updatedAtSecs: updated, hostId: host, attention: attention, origin: origin)
    }

    /// Force the next layout through the shipped presenter and a new grid sort.
    private func fresh(_ model: MainWindowModel, _ store: PoolStore) -> SessionGridLayout {
        store.sessionArrangement = nil
        VaporAppCoreBridge.shared.discardSessionProjections()
        return model.layout(store)
    }

    #if DEBUG
    // spec[verify session.grid.scale] spec[verify mission.grid.section]
    func testOpenSessionEventsCheckOnlyTheEditedOwnerAndProject() {
        let rows = (0..<PoolState.maxTrackedTasks).map { row("row-\($0)", host: "studio", origin: .terminal) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: rows)
        PoolReducer.setTasks(state: &store.state, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        let grid = model.gridDocument(store)
        let previous = SessionGridMeasurement.active
        let work = SessionGridMeasurement()
        SessionGridMeasurement.active = work
        defer { SessionGridMeasurement.active = previous }

        nonisolated(unsafe) var changes = 0
        func observe() {
            withObservationTracking { _ = store.gridPresentation } onChange: { changes += 1 }
        }
        func deliver(_ task: TaskRecord) {
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(task), nowSecs: now)
        }
        observe()
        for next in rows.suffix(4) {
            let edit = row(next.id, host: "studio", updated: 201, headline: "Reading files", origin: .terminal)
            deliver(edit)
            deliver(edit)
            XCTAssertEqual(grid[edit.hostIdentity], edit)
        }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(work.membershipScans, 0)

        let list = store.state.tasks
        PoolReducer.setTasks(state: &store.state, tasks: list)
        XCTAssertEqual(work.membershipScans, 1)
        XCTAssertEqual(changes, 0)
        var owner = list[0]
        owner.facets["vapor.mission"] = .object(["mission_id": .string("m"), "run_id": .string("café")])
        deliver(owner)
        XCTAssertEqual(changes, 1)
        observe()
        owner.facets["vapor.mission"] = .object(["mission_id": .string("m"), "run_id": .string("cafe\u{301}")])
        deliver(owner)
        XCTAssertEqual(changes, 2)
        observe()
        deliver(row(list[1].id, host: "studio", updated: 202, origin: .terminal, project: "another"))
        XCTAssertEqual(changes, 3)
        XCTAssertEqual(model.layout(store), fresh(model, store))
    }
    #endif

    // spec[verify session.grid.activity] spec[verify session.summary.one]
    func testAnotherSessionDoesNotInvalidateChapterAccess() {
        // Use the managed endpoint's display path without opening a surface,
        // starting the client or reading chapters.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: [
            "VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString, "VAPOR_MAC_LOG_PATH": "/dev/null",
        ], locateRex: { nil })
        let first = row("first")
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [first, row("second")])
        store.sessionsLoaded = true

        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = store.display(first) } onChange: { changes += 1 }
        store.state.tasks[1] = row("second", updated: 201, headline: "Reading files")
        XCTAssertEqual(changes, 0)
        store.state.subscriptionRequired = true
        XCTAssertEqual(changes, 1)

        store.state.subscriptionRequired = false
        store.state.selectedHostId = "café"
        XCTAssertTrue(store.summaries.accessScope.allows("café"))
        XCTAssertFalse(store.summaries.accessScope.allows("cafe\u{301}"))
        withObservationTracking { _ = store.display(first) } onChange: { changes += 1 }
        store.state.selectedHostId = "cafe\u{301}"
        XCTAssertEqual(changes, 2)

        withObservationTracking { _ = store.display(first) } onChange: { changes += 1 }
        store.state.connection = .disconnected
        XCTAssertEqual(changes, 3)
        XCTAssertFalse(store.summaries.accessScope.allows("cafe\u{301}"))
        XCTAssertNil(store.summaries.refresh)
    }

    // spec[verify session.grid.scale] spec[verify session.grid.stable-order]
    func testActivityWithPinnedAndRecentCellsInvalidatesOnlyTheChangedRow() {
        let pinned = row("pin", created: 120, project: "mac")
        let open = row("open", project: "core")
        let recent = (0..<98).map { row("recent-\($0)", state: .exited, updated: 190 - UInt64($0)) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [pinned, open] + recent)
        let model = MainWindowModel(defaults: nil)
        model.togglePin(pinned, store: store)
        let rows = model.gridDocument(store)
        XCTAssertEqual(rows.layout.pinned, [pinned])
        XCTAssertEqual(rows.layout.recent, recent)
        nonisolated(unsafe) var document = 0, changed = 0, unrelated = 0
        withObservationTracking { _ = model.selectionMembership(store) } onChange: { document += 1 }
        withObservationTracking { _ = rows[open.hostIdentity] } onChange: { changed += 1 }
        withObservationTracking {
            _ = rows[pinned.hostIdentity]
            _ = rows[recent[0].hostIdentity]
        } onChange: { unrelated += 1 }
        let question = TaskAttention(kind: .question, message: "Which build?", sinceSecs: 501)
        let next = row(open.id, state: .waiting, updated: 501, attention: question, project: open.project)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(next), nowSecs: now)
        XCTAssertEqual(document, 0)
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(unrelated, 0)
        XCTAssertTrue(rows === model.gridDocument(store))
        XCTAssertEqual(rows[open.hostIdentity], next)
        let moved = row(recent[3].id, state: .exited, updated: 500)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(moved), nowSecs: now)
        XCTAssertEqual(document, 1)
        XCTAssertEqual(model.gridDocument(store).layout.recent.first, moved)
        XCTAssertEqual(model.layout(store), fresh(model, store))
    }

    // spec[verify mission.grid.section]
    func testChangedMissionClaimsInvalidateTheGridEvenWhenEverySessionIsOpen() {
        let first = row("first")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, row("other")])
        let model = MainWindowModel(defaults: nil)
        func updates(_ next: TaskRecord, expected: Int, file: StaticString = #filePath, line: UInt = #line) {
            nonisolated(unsafe) var document = 0
            withObservationTracking { _ = model.selectionMembership(store) } onChange: { document += 1 }
            store.state.tasks[0] = next
            XCTAssertEqual(document, expected, file: file, line: line)
        }
        var bound = first
        bound.facets["vapor.mission"] = .object(["mission_id": .string("café"), "run_id": .string(first.id)])
        updates(bound, expected: 1)
        bound.facets["unrelated"] = .int(7)
        updates(bound, expected: 0)
        bound.facets["vapor.mission"] = .object(["mission_id": .string("cafe\u{301}"), "run_id": .string(first.id)])
        updates(bound, expected: 1)
        bound.facets["vapor.mission"] = .object(["mission_id": .string("cafe\u{301}"), "run_id": .string("other")])
        updates(bound, expected: 1)
        bound.facets["vapor.mission"] = .null
        updates(bound, expected: 1)
        updates(first, expected: 1)
        updates(row(first.id, origin: .terminal), expected: 1)
        updates(row(first.id, origin: .terminal, project: "café"), expected: 1)
        updates(row(first.id, origin: .terminal, project: "cafe\u{301}"), expected: 1)
    }

    // spec[verify session.grid.activity] spec[verify session.grid.stable-order]
    func testWorkspaceFollowsTheHostWhileCellsFollowActivity() {
        let first = row("first", created: 110)
        let second = row("second")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, second])
        let model = MainWindowModel(defaults: nil)
        let rows = model.arrangement(store)
        nonisolated(unsafe) var window = 0, cell = 0
        func observe() {
            withObservationTracking {
                _ = MissionGridScope(store)
                _ = model.workspaceConnected(store)
                _ = store.promptRoute
                _ = store.visiblePendingDispatches
            } onChange: { window += 1 }
        }

        observe()
        withObservationTracking { _ = rows[second.hostIdentity] } onChange: { cell += 1 }
        store.state.tasks[1] = row(second.id, headline: "Checking")
        XCTAssertEqual(window, 0)
        XCTAssertEqual(cell, 1)
        let question = TaskAttention(kind: .question, message: "Which build?", sinceSecs: 501)
        let waiting = row(second.id, state: .waiting, updated: 501, attention: question)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(waiting), nowSecs: now)
        XCTAssertEqual(window, 0)
        XCTAssertEqual(store.state.tasks.first, waiting)
        XCTAssertEqual(rows[second.hostIdentity], waiting)
        XCTAssertEqual(model.layout(store).sessions, [first, waiting])

        store.state.connection = .disconnected
        XCTAssertEqual(window, 1)
        XCTAssertFalse(model.workspaceConnected(store))
        observe()
        store.state.connection = .connected(hasInitialSnapshot: true)
        XCTAssertEqual(window, 2)
        observe()
        store.state.accounts.removeAll()
        XCTAssertEqual(window, 3)
        observe()
        store.state.tasks = [first, first]
        XCTAssertEqual(window, 4)
        XCTAssertNil(store.sessionArrangement)
    }

    // spec[verify session.grid.activity] spec[verify session.grid.stable-order]
    func testGridObserversFollowOnlyTheirOwnHostAndRow() throws {
        let first = row("shared", host: "café")
        let second = row("shared", host: "cafe\u{301}", wrapper: "café")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, second])
        let model = MainWindowModel(defaults: nil)
        let table = model.arrangement(store)
        nonisolated(unsafe) var firstChanges = 0, secondChanges = 0
        withObservationTracking { _ = table[first.hostIdentity] } onChange: { firstChanges += 1 }
        withObservationTracking { _ = table[second.hostIdentity] } onChange: { secondChanges += 1 }

        let update = row(second.id, host: second.hostId, updated: 220, headline: "Testing", wrapper: second.sessionId)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(update), nowSecs: now)
        XCTAssertTrue(table === model.arrangement(store))
        XCTAssertEqual(firstChanges, 0)
        XCTAssertEqual(secondChanges, 1)
        XCTAssertEqual(table[first.hostIdentity], first)
        XCTAssertEqual(table[second.hostIdentity], update)

        // A byte-only change of wrapper must not preserve an old menu target.
        withObservationTracking { _ = table[second.hostIdentity] } onChange: { secondChanges += 1 }
        let replacement = row(second.id, host: second.hostId, updated: 220, headline: "Testing", wrapper: "cafe\u{301}")
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(replacement), nowSecs: now)
        XCTAssertEqual(secondChanges, 2)
        XCTAssertEqual(firstChanges, 0)
        let current = try XCTUnwrap(table[second.hostIdentity])
        XCTAssertTrue(SessionIdentity.same(current.sessionId, replacement.sessionId))
        XCTAssertFalse(GridMenu.isCurrent(update, store: store, model: model))
        XCTAssertTrue(GridMenu.isCurrent(current, store: store, model: model))

        model.filter = "Testing"
        let filtered = model.arrangement(store)
        XCTAssertFalse(table === filtered)
        XCTAssertNil(filtered[first.hostIdentity])
        XCTAssertEqual(filtered[second.hostIdentity], replacement)
        store.state.tasks.removeAll()
        XCTAssertNil(model.arrangement(store)[second.hostIdentity])
    }

    // spec[verify session.grid.activity]
    func testTheNextMountReceivesTheLatestUpdateEvenWhenSeveralArriveBetweenReads() {
        let original = row("elsewhere")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [original])
        let model = MainWindowModel(defaults: nil)
        let table = model.arrangement(store)
        for start in [1, 4] {
            for step in start..<(start + 3) {
                store.state.tasks[0] = row(original.id, headline: "Checking \(step)")
            }
            XCTAssertTrue(table === model.arrangement(store))
            XCTAssertEqual(table[original.hostIdentity]?.headline, "Checking \(start + 2)")
        }
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.activity]
    func testVisibleHeadlinesKeepTheGridWarmForEveryUpdate() throws {
        XCTAssertTrue(VaporAppCoreBridge.shared.isNativeRustCoreLoaded)
        let tasks = (0..<100).map { row("t\($0)", created: now - 1200 - UInt64($0), updated: now - UInt64($0)) }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        XCTAssertEqual(model.layout(store).sessions.count, tasks.count)
        for tick in 0..<16 {
            let index = tick * 6
            let old = tasks[index]
            let next = row(old.id, created: old.createdAtSecs, updated: old.updatedAtSecs, headline: "Checking \(tick)")
            store.state.tasks[index] = next
            // Before the first body read, the layout is already valid for this source revision.
            let hit = try XCTUnwrap(store.sessionArrangement)
            XCTAssertEqual(hit.inputs.revision, store.state.sessionListRevision)
            XCTAssertEqual(model.layout(store).sessions[index], next)
            let sharesRecords = store.state.tasks.withUnsafeBufferPointer { source in
                hit.layout.sessions.withUnsafeBufferPointer { source.baseAddress == $0.baseAddress }
            }
            XCTAssertTrue(sharesRecords)
        }
        let warm = model.layout(store)
        XCTAssertEqual(warm, fresh(model, store))
    }

    func testComposerTracksDestinationAndConnectionWithoutSubscribingToGridActivity() {
        let task = row("one")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [task])
        let desk = HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: 0,
                               projectCount: 0, activeTasks: 1)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [task], hosts: [desk])
        nonisolated(unsafe) var changes = 0
        func observe() -> PoolStore.PromptRoute {
            withObservationTracking {
                let route = store.promptRoute
                _ = store.destinationProblem(for: route)
                _ = store.attachmentTarget(for: route)
                return route
            } onChange: { changes += 1 }
        }
        XCTAssertEqual(observe().host, Data("desk".utf8))
        store.state.tasks[0] = row("one", headline: "Reading files")
        store.state.tasks.append(row("new"))
        XCTAssertEqual(changes, 0)
        store.state.hosts.append(.init(hostId: "other", name: "Other", online: true, lastSeenSecs: 0,
                                       projectCount: 0, activeTasks: 0))
        XCTAssertEqual(changes, 1)
        XCTAssertNil(observe().host)
        store.state.selectedHostId = "other"
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(observe().host, Data("other".utf8))
        store.state.connection = .disconnected
        XCTAssertEqual(changes, 3)
        XCTAssertFalse(store.promptRoute.connected)
    }

    func testMenuPublishesANewQuestionEvenDuringAnUnphasedScroll() {
        let request = TaskAttention(kind: .question, message: "Read https://example.invalid/build", sinceSecs: 200)
        let a = row("one", state: .waiting, attention: request)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a])
        let scroll = SessionScrollActivity()
        scroll.observe(menu: store, grid: nil)
        scroll.begin()
        defer { scroll.finish() }
        nonisolated(unsafe) var documents = 0
        withObservationTracking { _ = MenuSessionsView.sections(in: store) } onChange: { documents += 1 }
        let update = row(a.id, state: .waiting, updated: 201, headline: "Working", attention: request)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(update), nowSecs: now)
        XCTAssertEqual(documents, 0)
        XCTAssertEqual(store.menuRow(a), update)
        let next = row(a.id, state: .waiting, updated: 202,
                       attention: TaskAttention(kind: .question, message: "Allow?", sinceSecs: 202))
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(next), nowSecs: now)
        XCTAssertEqual(documents, 1)
        let first = MenuSessionsView.sections(in: store).active.first?.items.first
        XCTAssertEqual(first, .task(next, key: a.hostIdentity))
    }

    func testMenuRefreshesKeyboardTargetsWhenTheSameWrapperAttaches() throws {
        let task = row("one", wrapper: "wrapper")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [task])
        nonisolated(unsafe) var documents = 0
        let before = withObservationTracking {
            MenuSessionTarget.visible(MenuSessionsView.sections(in: store).active, recentLimit: 0)
        } onChange: { documents += 1 }
        var attached = task
        attached.facets["vapor.native_session"] = .object(["id": .string("document")])
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(attached), nowSecs: now)
        XCTAssertEqual(documents, 1)
        let after = MenuSessionTarget.visible(MenuSessionsView.sections(in: store).active, recentLimit: 0)
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(MenuSessionTarget.move(.downArrow, from: nil, in: after), .task(.init(task: attached)))
    }

    func testMenuUpdatesOneWorkingRowWithoutMovingTheOthers() throws {
        let first = row("active", host: "café", updated: 241)
        let second = row("active", host: "cafe\u{301}", updated: 200)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, second, row("closed", state: .exited)])
        func menu() -> MenuSessionsView.Sections { MenuSessionsView.sections(in: store) }
        func working() -> [SessionListItem] {
            menu().active.first(where: { $0.section == .working })?.items ?? []
        }
        let firstItem = SessionListItem.task(first, key: first.hostIdentity)
        XCTAssertEqual(working(), [firstItem, .task(second, key: second.hostIdentity)])
        nonisolated(unsafe) var documents = 0
        withObservationTracking { _ = menu() } onChange: { documents += 1 }
        let changed = row("active", host: second.hostId, updated: 350, headline: "Running the build")
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(changed), nowSecs: now)
        XCTAssertEqual(documents, 0)
        XCTAssertEqual(working(), [firstItem, .task(changed, key: second.hostIdentity)])
        XCTAssertEqual(menu().closed.first?.items.count, 1)
        let question = row("active", host: changed.hostId, state: .waiting, updated: 390,
                           attention: .init(kind: .question, message: "Ready?", sinceSecs: 385))
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(question), nowSecs: now)
        XCTAssertEqual(documents, 1)
        XCTAssertEqual(working(), [firstItem])
        XCTAssertEqual(menu().active.first?.items, [.task(question, key: second.hostIdentity)])
    }

    func testMenuCoalescesProgressAcrossRefreshesButPresentsRequestsImmediately() throws {
        let a = row("one", updated: 200)
        let b = row("two", updated: 140)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a, b])
        func active() -> [String] {
            MenuSessionsView.sections(in: store).active.flatMap { $0.items.map(\.id) }
        }
        XCTAssertEqual(active(), [a.hostIdentity, b.hostIdentity])
        let menu = SessionScrollActivity()
        menu.observe(menu: store, grid: nil)
        menu.begin()
        nonisolated(unsafe) var painted = 0, documents = 0, unrelated = 0
        withObservationTracking { _ = store.menuRow(b) } onChange: { painted += 1 }
        withObservationTracking { _ = store.menuRow(a) } onChange: { unrelated += 1 }
        withObservationTracking { _ = active() } onChange: { documents += 1 }
        for n in 201...212 {
            let progress = row(b.id, updated: UInt64(n), headline: "Build \(n)")
            store.state.tasks = [progress, a]
            XCTAssertEqual(store.menuRow(b), progress)
            XCTAssertEqual(active(), [a.hostIdentity, b.hostIdentity])
        }
        XCTAssertEqual(painted, 0)
        SessionScrollActivity().finish()
        XCTAssertEqual(painted, 0)
        menu.finish()
        XCTAssertEqual(painted, 1)
        XCTAssertEqual(unrelated, 0)
        XCTAssertEqual(documents, 0)
        let new = row("new", updated: 400)
        store.state.tasks.insert(new, at: 0)
        XCTAssertEqual(active(), [a.hostIdentity, b.hostIdentity, new.hostIdentity])
        XCTAssertEqual(documents, 1)
        menu.begin()
        withObservationTracking { _ = active() } onChange: { documents += 1 }
        store.state.tasks[1] = row(b.id, state: .waiting, updated: 430,
                                  attention: .init(kind: .question, message: "Proceed?", sinceSecs: 430))
        XCTAssertEqual(documents, 2)
        XCTAssertEqual(active(), [b.hostIdentity, a.hostIdentity, new.hostIdentity])
        menu.finish(cancelled: true)
    }

    // spec[verify session.archive.still-notifies+2]
    func testMenuReusesSectionsUntilARecordHostMarkOrDispatchChanges() throws {
        let a = row("shared", host: "café")
        let b = row("shared", host: "cafe\u{301}")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [a, b, row("ended", state: .exited)])
        let first = MenuSessionsView.sections(in: store)
        store.state.metadata["test"] = "another reading"
        let second = MenuSessionsView.sections(in: store)
        func sharesRows(_ lhs: [SessionListSection], _ rhs: [SessionListSection]) -> Bool {
            !lhs.isEmpty && lhs.withUnsafeBufferPointer { left in
                rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
            }
        }
        XCTAssertTrue(sharesRows(first.active, second.active))
        XCTAssertTrue(sharesRows(first.closed, second.closed))
        func items() -> [SessionListItem] { MenuSessionsView.sections(in: store).active.flatMap(\.items) }
        for task in [a, b] {
            store.state.selectedHostId = task.hostId
            XCTAssertEqual(items().map(\.id), [task.hostIdentity])
            XCTAssertTrue(MenuSessionsView.sections(in: store).closed.isEmpty)
        }
        nonisolated(unsafe) var changes = 0
        withObservationTracking { _ = items() } onChange: { changes += 1 }
        store.marks.archive(b)
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(items().isEmpty)
        let attention = TaskAttention(kind: .question, message: "Which build?", sinceSecs: 201)
        let waiting = row(b.id, host: b.hostId, state: .waiting, attention: attention)
        store.state.tasks[1] = waiting
        XCTAssertEqual(items(), [.task(waiting, key: b.hostIdentity)])
        let pending = PendingDispatch(prompt: "Next", composerText: "Next", project: nil, provider: .codex,
                                      hostId: b.hostId, connection: store.connectionMode.connectionKey, createdAtSecs: now)
        withObservationTracking { _ = items() } onChange: { changes += 1 }
        store.pendingDispatches.enqueue(pending)
        XCTAssertEqual(changes, 2)
        XCTAssertEqual(items().map(\.id), [b.hostIdentity, pending.id])
        XCTAssertNil(store.menuSections)
        store.pendingDispatches.resolve(pending.id, with: waiting)
        let linked = MenuSessionsView.sections(in: store).active
        XCTAssertEqual(linked.flatMap(\.items), [.task(waiting, key: pending.id)])
        store.state.metadata["test"] = "new quota"
        XCTAssertTrue(sharesRows(linked, MenuSessionsView.sections(in: store).active))
        store.pendingDispatches = PendingDispatchLedger()
        XCTAssertEqual(items().map(\.id), [b.hostIdentity])
        let elsewhere = PendingDispatch(prompt: "Elsewhere", composerText: "Elsewhere", project: nil, provider: .codex,
                                        hostId: nil, connection: "other", createdAtSecs: now)
        store.pendingDispatches.enqueue(elsewhere)
        let local = MenuSessionsView.sections(in: store).active
        XCTAssertEqual(items().map(\.id), [b.hostIdentity])
        XCTAssertTrue(sharesRows(local, MenuSessionsView.sections(in: store).active))
        store.state.subscriptionRequired = true
        XCTAssertNil(store.menuSections)
        _ = items()
        XCTAssertNil(store.menuSections)
        store.state.subscriptionRequired = false
        XCTAssertEqual(items().map(\.id), [b.hostIdentity])
        store.state.tasks.removeAll()
        XCTAssertNil(store.menuSections)
        XCTAssertTrue(items().isEmpty)
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.pin]
    func testRelayEventReordersTheFeedButKeepsMovedPinnedAndTiedCellsInPlace() throws {
        let a = row("shared", host: "café", updated: 241)
        let b = row("shared", host: "cafe\u{301}", wrapper: "old")
        let waiting = row("ask", state: .waiting, attention: .init(kind: .question, message: "Ready?", sinceSecs: 170))
        let done = row("done", state: .exited)
        let tasks = [a, b, waiting, done, row("ready", state: .idle), row("hidden"), row("recent", state: .failed)]
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        store.marks.archive(tasks[5])
        model.togglePin(waiting, store: store)
        model.togglePin(done, store: store)
        model.move(tasks[4], to: .sessions, index: 0, store: store)
        let before = model.layout(store)
        XCTAssertEqual(before.pinnedEnded, [done.hostIdentity])
        XCTAssertEqual(before.sessions.first?.id, "ready")
        XCTAssertEqual(store.state.visibleSessionGroups(query: "").working.first?.hostIdentity, a.hostIdentity)
        var update = row(b.id, host: b.hostId, updated: 350, headline: "Testing", wrapper: "new")
        update.facets["extra"] = .int(7)
        _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(update), nowSecs: now)
        let hit = try XCTUnwrap(store.sessionArrangement)
        XCTAssertEqual(hit.inputs.revision, store.state.sessionListRevision)
        XCTAssertEqual(hit.layout.sessions.map(\.hostIdentity), before.sessions.map(\.hostIdentity))
        XCTAssertEqual(hit.layout.sessions.first { $0.hostIdentity == b.hostIdentity }, update)
        XCTAssertEqual(hit.layout.sessions.first { $0.hostIdentity == a.hostIdentity }, a)
        XCTAssertEqual(store.state.visibleSessionGroups(query: "").working.first?.hostIdentity, b.hostIdentity)
        XCTAssertEqual(hit.layout, fresh(model, store))
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.pin]
    func testOnlyTransitionsWithinOpenSessionsKeepTheGridArrangement() {
        let active: [TaskState] = [.launching, .working, .waiting, .idle]
        let states = active + [.exited, .failed, .unknown("future")]
        let tasks = [row("moving"), row("pinned"), row("other"), row("ended", state: .exited)]
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
        let model = MainWindowModel(defaults: nil)
        model.togglePin(tasks[1], store: store)
        for from in states {
            for to in states {
                let before = [row("moving", state: from), row("pinned", state: from)]
                store.state.tasks = before + tasks.suffix(2)
                let table = model.arrangement(store)
                let after = [row("moving", state: to), row("pinned", state: to)]
                store.state.tasks = tasks.suffix(2) + after.reversed()
                let reusable = from == to || (active.contains(from) && active.contains(to))
                XCTAssertEqual(store.sessionArrangement === table, reusable, "\(from) to \(to)")
                let layout = model.layout(store)
                XCTAssertEqual(layout, fresh(model, store))
            }
        }
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.activity]
    func testLiveQuestionsChangeMenuAndControlsWithoutReplacingTheGrid() {
        let host = "café"
        let other = row("shared", host: "cafe\u{301}")
        let start = row("shared", host: host, block: "pane")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [start, other])
        let model = MainWindowModel(defaults: nil)
        model.togglePin(start, store: store)
        let table = model.arrangement(store)
        let question = TaskAttention(kind: .question, message: "Which build?", sinceSecs: 201)
        let waiting = row(start.id, host: host, state: .waiting, updated: 201, attention: question, block: "pane")
        let resumed = row(start.id, host: host, updated: 202, block: "pane")
        nonisolated(unsafe) var otherChanges = 0
        withObservationTracking { _ = table[other.hostIdentity] } onChange: { otherChanges += 1 }
        for (before, next) in [(start, waiting), (waiting, resumed)] {
            nonisolated(unsafe) var changes = 0
            withObservationTracking { _ = table[start.hostIdentity] } onChange: { changes += 1 }
            _ = PoolReducer.reduce(state: &store.state, event: .taskUpdated(next), nowSecs: now)
            XCTAssertTrue(table === model.arrangement(store))
            XCTAssertEqual(changes, 1)
            XCTAssertEqual(otherChanges, 0)
            XCTAssertEqual(table[start.hostIdentity], next)
            XCTAssertEqual(table[other.hostIdentity], other)
            XCTAssertFalse(GridMenu.isCurrent(before, store: store, model: model))
            XCTAssertTrue(GridMenu.isCurrent(next, store: store, model: model))
            let menu = VaporAppCoreBridge.shared.sessionGroups(store.state.filteredTasks, query: "", width: 360)
            XCTAssertEqual(menu.needsYou, next.needsYou ? [waiting] : [])
            XCTAssertEqual(menu.working, next.needsYou ? [other] : [resumed, other])
            XCTAssertEqual(store.state.statusBadge, next.needsYou ? .needsYou(count: 1) : .healthy)
        }
        XCTAssertEqual(table.layout, fresh(model, store))
    }

    // spec[verify session.grid.scale] spec[verify session.grid.stable-order]
    func testSearchRefreshesAnEditedCardAndRechecksHiddenMatches() {
        let first = row("shared", host: "studio", headline: "Verify the build")
        let other = row("shared", host: "laptop", headline: "Writing")
        let rows = [first, other] + (0..<98).map { row("session-\($0)", headline: "Verify the build") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        model.filter = "  VERIFY  build "
        let grid = model.gridDocument(store)
        XCTAssertEqual(grid.layout.sessions.count, 99)
        XCTAssertNil(grid[other.hostIdentity])
        nonisolated(unsafe) var document = 0, card = 0
        withObservationTracking { _ = model.selectionMembership(store) } onChange: { document += 1 }
        withObservationTracking { _ = grid[first.hostIdentity] } onChange: { card += 1 }
        let edit = row(first.id, host: first.hostId, updated: 222, headline: "Verify a different build")
        store.state.tasks = [other, edit] + rows.dropFirst(2)
        XCTAssertEqual(document, 0)
        XCTAssertEqual(card, 1)
        XCTAssertTrue(grid === model.gridDocument(store))
        XCTAssertEqual(grid[first.hostIdentity], edit)
        store.state.tasks[0] = row(other.id, host: other.hostId, headline: "Still writing")
        XCTAssertTrue(grid === model.gridDocument(store))
        XCTAssertNil(grid[other.hostIdentity])

        let match = row(other.id, host: other.hostId, headline: "Verify a build")
        store.state.tasks[0] = match
        XCTAssertNil(store.sessionArrangement)
        XCTAssertEqual(model.gridDocument(store)[other.hostIdentity], match)
        store.state.tasks[1] = row(first.id, host: first.hostId, headline: "Finished")
        XCTAssertNil(store.sessionArrangement)
        XCTAssertNil(model.gridDocument(store)[first.hostIdentity])
        XCTAssertEqual(model.layout(store), fresh(model, store))
    }

    // spec[verify session.grid.scale] spec[verify session.grid.stable-order]
    func testVisibleActivityWithArchivedOrOtherHostRowsUpdatesJustTheCell() {
        for selectedHost in [false, true] {
            let first = row("visible", host: "desk")
            let outside = row("other", host: selectedHost ? "away" : "desk")
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [outside, first])
            if selectedHost {
                store.state.selectedHostId = "desk"
            } else {
                store.marks.archive(outside)
            }
            let model = MainWindowModel(defaults: nil)
            let rows = model.gridDocument(store)
            XCTAssertEqual(rows.layout.sessions, [first])
            nonisolated(unsafe) var documents = 0
            nonisolated(unsafe) var cells = 0
            withObservationTracking { _ = store.gridPresentation } onChange: { documents += 1 }
            withObservationTracking { _ = rows[first.hostIdentity] } onChange: { cells += 1 }
            let edit = row("visible", host: "desk", updated: 250, headline: "Reading files")
            store.state.tasks = [edit, outside]
            XCTAssertTrue(rows === model.gridDocument(store))
            XCTAssertEqual(rows[first.hostIdentity], edit)
            XCTAssertEqual(documents, 0)
            XCTAssertEqual(cells, 1)
            store.state.tasks[1] = row("other", host: outside.hostId, headline: "Confirm")
            XCTAssertEqual(documents, 0)
            XCTAssertTrue(rows === model.gridDocument(store))
            store.state.tasks[1] = row("other", host: outside.hostId, project: "another")
            XCTAssertEqual(documents, 1)
            XCTAssertEqual(rows.layout, fresh(model, store))
        }
    }

    // spec[verify mission.grid.section] spec[verify session.grid.scale]
    func testOtherMacActivityCanReorderButLocalMissionOwnersRemainObservable() {
        let visible = row("visible", host: "desk")
        let remote = row("active", host: "away")
        let second = row("next", host: "away")
        let local = row("active")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [visible, remote, second, local])
        store.state.selectedHostId = "desk"
        let model = MainWindowModel(defaults: nil)
        let rows = model.gridDocument(store)
        XCTAssertEqual(rows.layout.sessions, [visible])
        nonisolated(unsafe) var documents = 0
        func observe() {
            withObservationTracking { _ = store.gridPresentation } onChange: { documents += 1 }
        }
        observe()
        store.state.tasks = [row("next", host: "away", updated: 275), visible, remote, local]
        XCTAssertEqual(documents, 0)
        store.state.tasks[3] = row("active", headline: "Confirm the next step")
        XCTAssertEqual(documents, 1)
        observe()
        store.state.tasks = [visible, remote, remote]
        XCTAssertEqual(documents, 2)
        observe()
        store.state.tasks = [visible]
        XCTAssertEqual(documents, 3)
        XCTAssertEqual(rows.layout, fresh(model, store))
    }

    // spec[verify mission.grid.section]
    func testHiddenHostChangesResetTheBaselineEvenBetweenReads() {
        let first = row("shared", host: "desk")
        let other = row("shared", host: "away", wrapper: "café")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, other])
        store.state.selectedHostId = "desk"
        let model = MainWindowModel(defaults: nil)
        let rows = model.gridDocument(store)
        nonisolated(unsafe) var documents = 0
        func observe() {
            withObservationTracking { _ = store.gridPresentation } onChange: { documents += 1 }
        }
        observe()
        store.state.tasks[1] = row("shared", host: "away", wrapper: "cafe\u{301}")
        XCTAssertEqual(documents, 1)
        store.state.tasks[1] = other
        observe()
        store.state.tasks[0] = row("shared", host: "desk", updated: 210)
        XCTAssertTrue(rows === model.gridDocument(store))
        XCTAssertEqual(documents, 1)
        store.state.tasks.removeLast()
        XCTAssertEqual(documents, 2)
        observe()
        store.state.tasks.append(other)
        XCTAssertEqual(documents, 3)
        observe()
        store.state.selectedHostId = "away"
        XCTAssertEqual(documents, 4)
        XCTAssertEqual(model.gridDocument(store).layout.sessions, [other])
    }

    func testFilteringKeepsHiddenMissionChangesAndStructuralEditsObservable() {
        let visible = row("visible", headline: "View")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [visible, row("hidden")])
        let model = MainWindowModel(defaults: nil)
        model.filter = "view"
        let grid = model.gridDocument(store)
        nonisolated(unsafe) var updates = 0
        withObservationTracking { _ = store.gridPresentation } onChange: { updates += 1 }
        store.state.tasks[1] = row("hidden", headline: "Reading")
        XCTAssertEqual(updates, 1, "A hidden row can own the visible Mission")
        XCTAssertTrue(grid === model.gridDocument(store))
        for edit in [row("hidden", project: "other"),
                     row("hidden", state: .exited, project: "other"),
                     row("hidden", state: .exited, created: 120, project: "other")] {
            store.state.tasks[1] = edit
            XCTAssertNil(store.sessionArrangement)
            XCTAssertEqual(model.layout(store), fresh(model, store))
        }
    }

    func testFilteredActivityMatchesFreshSearchAcrossChangesInOrderAndBinding() {
        let hosts = ["café", "cafe\u{301}"]
        let initial = hosts.map { row("shared", host: $0, wrapper: "first") }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: initial)
        let model = MainWindowModel(defaults: nil)
        model.filter = "vapor"
        let before = model.gridDocument(store)
        let changed = row("shared", host: hosts[1], updated: 221, headline: "Review", wrapper: "second")
        store.state.tasks[1] = changed
        XCTAssertEqual(model.gridDocument(store)[changed.hostIdentity], changed)
        XCTAssertEqual(before[initial[0].hostIdentity], initial[0])
        let edits = [
            [changed, initial[0]],
            [initial[0], row("another", state: .exited)],
            [row("another", state: .exited, updated: 237), initial[0]],
            [row("another", state: .waiting, updated: 239), initial[0]],
            [row("another", project: "unrelated")],
            [row("another", updated: 300, project: "unrelated")],
            [row("another", updated: 301)],
        ]
        for edit in edits {
            store.state.tasks = edit
            let updated = model.layout(store)
            XCTAssertEqual(updated, fresh(model, store))
        }
    }

    // spec[verify session.grid.scale] spec[verify session.grid.stable-order]
    func testSearchMatchesAColdGridAcrossSuccessiveMixedEdits() {
        let hosts = ["café", "cafe\u{301}", "studio"]
        var rows = (0..<30).map { i in
            row("id-\(i / 3)", host: hosts[i % 3], state: i % 7 == 0 ? .exited : .working,
                headline: i % 2 == 0 ? "Read files" : "Run checks")
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: rows)
        let model = MainWindowModel(defaults: nil)
        model.togglePin(rows[1], store: store)
        store.marks.archive(rows[6])
        var seed: UInt64 = 31
        func pick(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % limit
        }
        for filter in [" READ  files ", "café", "vapor", "no result", "run"] {
            model.filter = filter
            _ = model.gridDocument(store)
            for step in 0..<16 {
                for _ in 0...pick(4) {
                    let i = pick(rows.count)
                    let old = rows[i]
                    rows[i] = row(old.id, host: old.hostId, state: pick(4) == 0 ? .exited : .working,
                                  updated: 300 + UInt64(step), headline: pick(2) == 0 ? "Read files" : "Run checks",
                                  project: pick(4) == 0 ? "swift" : "vapor")
                }
                rows.swapAt(pick(rows.count), pick(rows.count))
                store.state.tasks = rows
                let grid = model.gridDocument(store)
                let updated = model.layout(store)
                XCTAssertEqual(updated, fresh(model, store), "filter \(filter), update \(step)")
                store.sessionArrangement = grid
            }
        }
    }

    // spec[verify session.grid.scale] spec[verify session.archive.list]
    func testArchiveKeepsItsOrderWhileHiddenAndDisplayedRowsMoveInTheFeed() {
        let first = row("same", host: "café")
        let second = row("other", host: "desk", state: .exited)
        let open = row("same", host: "cafe\u{301}")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, second, open])
        store.marks.archive(first)
        store.marks.archive(second)
        let model = MainWindowModel(defaults: nil)
        model.showsArchive = true
        let rows = model.gridDocument(store)
        let members = model.selectionMembership(store)
        XCTAssertEqual(members, [first.hostIdentity, second.hostIdentity])

        nonisolated(unsafe) var documents = 0, changed = 0, unchanged = 0
        withObservationTracking { _ = model.selectionMembership(store) } onChange: { documents += 1 }
        withObservationTracking { _ = rows[second.hostIdentity] } onChange: { changed += 1 }
        withObservationTracking { _ = rows[first.hostIdentity] } onChange: { unchanged += 1 }
        let hidden = row(open.id, host: open.hostId, updated: 270, headline: "Reading files")
        store.state.tasks = [hidden, first, second]
        XCTAssertEqual(documents, 0)
        XCTAssertEqual(changed, 0)
        let edit = row(second.id, host: second.hostId, state: .exited, updated: 280, headline: "Build finished")
        store.state.tasks = [edit, hidden, first]
        XCTAssertEqual(documents, 0)
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(unchanged, 0)
        XCTAssertTrue(rows === model.gridDocument(store))
        XCTAssertEqual(rows[edit.hostIdentity], edit)
        XCTAssertEqual(model.selectionMembership(store), members)
        XCTAssertEqual(rows.layout, fresh(model, store))
    }

    // spec[verify session.archive.list]
    func testOlderSessionReaderFollowsHostChangesWithoutFollowingHeadlines() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let store = PoolStore(session: session, environment: [
            "VAPOR_DAEMON_URL": "http://127.0.0.1:9", "VAPOR_MAC_LOG_PATH": "/dev/null",
        ], locateRex: { nil })
        let host = HostSummary(hostId: "desk", name: "Desk", online: true, lastSeenSecs: 0,
                               projectCount: 0, activeTasks: 0)
        store.state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [row("one")], hosts: [host])
        store.sessionsLoaded = true
        let model = MainWindowModel(defaults: nil)
        model.showsArchive = true
        nonisolated(unsafe) var changes = 0
        let readers = withObservationTracking {
            OlderSessionSource.targets(store, model: model)
        } onChange: { changes += 1 }
        XCTAssertEqual(readers.map(\.host), ["desk"])
        store.state.tasks[0] = row("one", headline: "Reading files")
        XCTAssertEqual(changes, 0)
        store.state.connection = .disconnected
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(OlderSessionSource.targets(store, model: model).isEmpty)
    }

    // spec[verify session.archive.list] spec[verify session.grid.stable-order]
    func testArchiveRechecksMembershipAndOlderSessionExclusions() {
        let first = row("old", host: "desk")
        let second = row("returning", host: "desk")
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: [first, row("open")])
        store.marks.archive(first)
        store.marks.archive(second)
        let model = MainWindowModel(defaults: nil)
        model.showsArchive = true
        nonisolated(unsafe) var documents = 0
        withObservationTracking { _ = model.gridDocument(store) } onChange: { documents += 1 }
        store.state.tasks[1] = row("replacement")
        XCTAssertEqual(documents, 1)
        _ = model.gridDocument(store)
        store.state.tasks[1] = second
        XCTAssertNil(store.sessionArrangement)
        XCTAssertEqual(model.gridDocument(store).layout.archived.count, 2)
        store.state.tasks[0] = row(first.id, host: "away")
        XCTAssertNil(store.sessionArrangement)
        XCTAssertEqual(model.gridDocument(store).layout.archived, [second])
        store.state.tasks = [second, second]
        XCTAssertNil(store.sessionArrangement)
        store.state.tasks = [first, second]
        store.marks.unarchive(second)
        XCTAssertEqual(model.gridDocument(store).layout.archived, [first])

        model.filter = "Running tests"
        XCTAssertTrue(model.gridDocument(store).layout.isEmpty)
        store.state.tasks[0] = row(first.id, host: first.hostId, headline: "Running tests")
        XCTAssertNil(store.sessionArrangement)
        XCTAssertEqual(model.gridDocument(store).layout.archived.map(\.id), [first.id])
    }

    // spec[verify session.grid.stable-order] spec[verify session.archive.list]
    func testOrderMembershipAndSearchChangesGoThroughThePresenter() {
        let original = [row("one"), row("two", state: .exited), row("three", state: .exited, updated: 220)]
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: original)
        let model = MainWindowModel(defaults: nil)
        let changes = [(0, row("one", state: .exited)), (0, row("one", created: 99)), (0, row("one", host: "")),
                       (0, row("other")), (0, original[1]), (1, row("two", state: .exited, updated: 300))]
        for (index, change) in changes {
            store.state.tasks = original
            _ = model.layout(store)
            store.state.tasks[index] = change
            XCTAssertNil(store.sessionArrangement)
        }
        store.state.tasks = original
        model.filter = "Checking"
        XCTAssertTrue(model.layout(store).isEmpty)
        store.state.tasks[0] = row("one", headline: "Checking")
        XCTAssertNil(store.sessionArrangement)
        XCTAssertEqual(model.layout(store).sessions.map(\.id), ["one"])
        model.filter = ""
        _ = model.layout(store)
        store.marks.archive(original[0])
        store.state.tasks[0] = original[0]
        XCTAssertNil(store.sessionArrangement)
        XCTAssertTrue(model.layout(store).sessions.isEmpty)
        model.request(.archive, store: store)
        let archive = model.gridDocument(store)
        store.state.tasks[0] = row("one", headline: "Hidden")
        XCTAssertTrue(archive === model.gridDocument(store))
        XCTAssertEqual(model.layout(store).archived.first?.headline, "Hidden")
    }
}
