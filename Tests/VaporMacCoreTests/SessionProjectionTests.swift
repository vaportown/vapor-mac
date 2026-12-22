// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif
@testable import VaporMacCore

final class SessionProjectionTests: XCTestCase {
    private func row(_ text: String, id: String = "one") -> TaskRecord {
        TaskRecord(id: id, prompt: text, title: text, provider: .claude, cwd: "/w", project: text,
                   rexSession: "", state: .working, headline: text, createdAtSecs: 1, updatedAtSecs: 2,
                   facets: ["sample": .string(text)])
    }

    // spec[verify session.grid.activity]
    func testIdenticalEventCountsForReplayWhenAListReadFinishesLate() throws {
        var state = PoolState(), feed = SurfaceFeed()
        func receive(_ json: String) throws -> SurfaceUpdate {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(json.utf8))
            return feed.apply(frame, state: &state, now: 9)
        }
        func event(_ sequence: Int) throws -> SurfaceUpdate {
            try receive("""
            {"kind":"event","sequence":\(sequence),"body":{"type":"task_updated","host_id":"studio",
             "id":"one","prompt":"Read","title":"Read","provider":"codex","cwd":"/work","project":"app",
             "rex_session":"one","state":"working","headline":"Reading files","created_at_secs":1,"updated_at_secs":2}}
            """)
        }

        XCTAssertTrue(try event(1).confirmedTasks)
        let revision = state.sessionListRevision
        let current = try XCTUnwrap(state.tasks.first)
        XCTAssertTrue(try event(2).confirmedTasks)
        XCTAssertEqual(state.sessionListRevision, revision)

        // The second event landed while the empty list was in flight.
        XCTAssertTrue(try receive(#"{"kind":"http","sequence":3,"started_sequence":1,"status":200,"resource":"tasks","body":[]}"#).loadedSessionList)
        XCTAssertEqual(state.tasks, [current])
        XCTAssertNotEqual(state.sessionListRevision, revision)
        XCTAssertNil(state.changedSession(since: revision))
        XCTAssertTrue(try receive(#"{"kind":"http","sequence":4,"started_sequence":3,"status":200,"resource":"tasks","body":[]}"#).loadedSessionList)
        XCTAssertTrue(state.tasks.isEmpty)
    }

    // spec[verify session.grid.activity]
    func testFirstEditAfterAListReadOrRemovalKeepsTheOtherSessions() throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        let rows = [row("First", id: decomposed), row("Second", id: composed), row("Gone", id: "gone")]
        var state = PoolState()
        func edit(_ title: String) {
            let before = state.sessionListRevision
            let change = row(title, id: composed)
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(change), nowSecs: 10)
            XCTAssertEqual(state.changedSession(since: before)?.title, title)
            XCTAssertEqual(state.tasks.map(\.title), ["First", title])
            XCTAssertEqual(state.tasks.map { Array($0.id.utf8) }, [Array(decomposed.utf8), Array(composed.utf8)])
        }

        // A socket removal raced the list read. The baseline must be replaced,
        // but the first edit after replay has an identifiable predecessor.
        let body = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        var feed = SurfaceFeed()
        func receive(_ json: String) throws {
            let frame = try JSONDecoder().decode(SurfaceFrame.self, from: Data(json.utf8))
            _ = feed.apply(frame, state: &state, now: 9)
        }
        let fresh = state.sessionListRevision
        try receive(#"{"kind":"event","sequence":2,"body":{"type":"task_removed","task_id":"gone"}}"#)
        try receive(#"{"kind":"http","sequence":3,"started_sequence":1,"status":200,"resource":"tasks","body":\#(body)}"#)
        XCTAssertNotEqual(fresh, state.sessionListRevision)
        XCTAssertNil(state.changedSession(since: fresh))
        edit("After replay")

        PoolReducer.setTasks(state: &state, tasks: Array(rows.prefix(2)))
        edit("After refresh")
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(rows[2]), nowSecs: 11)
        let beforeRemoval = state.sessionListRevision
        PoolReducer.removeDismissedTask(state: &state, taskId: "gone", hostId: nil)
        XCTAssertNil(state.changedSession(since: beforeRemoval))
        edit("After removal")

        // Removing a row cannot establish order for a direct, unsorted write.
        state.tasks = rows.reversed()
        PoolReducer.removeDismissedTask(state: &state, taskId: "gone", hostId: nil)
        let unproven = state.sessionListRevision
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(rows[1]), nowSecs: 12)
        XCTAssertNil(state.changedSession(since: unproven))
        XCTAssertEqual(state.tasks.map(\.title), ["First", "Second"])
    }

    /// spec[verify sync.compat.released-apps+2]
    func testEquivalentSpellingDoesNotReturnThePreviousPromptOrFacet() throws {
        let bridge = VaporAppCoreBridge(explicitLibraryPath: "/fixture/absent")
        let first = row("café"), second = row("cafe\u{301}")
        _ = bridge.sessionGroups([first], query: "")
        let current = try XCTUnwrap(bridge.sessionGroups([second], query: "").working.first)
        XCTAssertEqual(Array(current.prompt.utf8), Array(second.prompt.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(current.facets["sample"]?.stringValue).utf8), Array(second.prompt.utf8))
    }

    // spec[verify session.grid.stable-order]
    func testOneKnownReplacementSurvivesSortingButNeverANestedEditOrSecondEvent() {
        var state = PoolState(tasks: [row("start"), row("other", id: "two")])
        func send(_ value: String) {
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row(value)), nowSecs: 5)
        }
        let unsorted = state.sessionListRevision
        send("first")
        XCTAssertNil(state.changedSession(since: unsorted))
        let first = state.sessionListRevision
        send("second")
        let second = state.sessionListRevision
        XCTAssertEqual(state.changedSession(since: first)?.prompt, "second")
        XCTAssertNil(state.changedSession(since: second))
        let branch = state
        send("third")
        XCTAssertNil(state.changedSession(since: first))
        XCTAssertEqual(state.changedSession(since: second)?.prompt, "third")
        XCTAssertEqual(branch.changedSession(since: first)?.prompt, "second")
        state.tasks[0].facets["edited"] = .string("new")
        XCTAssertNil(state.changedSession(since: second))
        let edited = state.sessionListRevision
        send("fourth")
        XCTAssertNil(state.changedSession(since: edited))
        let beforeAddition = state.sessionListRevision
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(row("new", id: "added")), nowSecs: 6)
        XCTAssertNil(state.changedSession(since: beforeAddition))
    }

    func testSDKListRevisionTracksNestedWritesButPreservesPoolValueSemantics() {
        var state = PoolState(tasks: [row("sample")])
        let original = state
        XCTAssertEqual(original.sessionListRevision, state.sessionListRevision)
        state.accounts = []
        XCTAssertEqual(original.sessionListRevision, state.sessionListRevision)
        state.tasks[0].facets["nested"] = .string("a")
        let edited = state.sessionListRevision
        XCTAssertNotEqual(original.sessionListRevision, edited)
        XCTAssertNil(original.tasks.first?.facets["nested"])
        state.tasks[0].facets.removeValue(forKey: "nested")
        XCTAssertNotEqual(edited, state.sessionListRevision)
        XCTAssertEqual(original, state)
        state.tasks[0].hostId = "café"
        let hosted = state.sessionListRevision
        state.tasks[0].hostId = "cafe\u{301}"
        XCTAssertNotEqual(hosted, state.sessionListRevision)
        state.selectedHostId = "café"
        XCTAssertTrue(state.visibleSessionGroups(query: "").working.isEmpty)
        state.selectedHostId = "cafe\u{301}"
        XCTAssertEqual(state.visibleSessionGroups(query: "").working.count, 1)
        state.tasks.removeAll()
        XCTAssertTrue(state.visibleSessionGroups(query: "").working.isEmpty)
    }

    // spec[verify ui.chip.project-label]
    func testProjectLabelsKeepTheSessionRevisionOnlyForTheWholeList() {
        var east = row("East")
        east.hostId = "café"
        var west = row("West")
        west.hostId = "cafe\u{301}"
        var state = PoolState(tasks: [east, west])
        var marks = SessionMarks()
        func input(_ archived: Bool = false) -> (rows: [TaskRecord], revision: SessionListRevision?) {
            VaporAppCoreBridge.projectLabelInput(state, marks: .init(marks), archived: archived)
        }
        let original = input()
        XCTAssertEqual(original.rows, state.tasks)
        XCTAssertEqual(original.revision, state.sessionListRevision)
        for task in [east, west] {
            state.selectedHostId = task.hostId
            XCTAssertEqual(input().rows, [task])
            XCTAssertNil(input().revision)
        }
        state.selectedHostId = nil
        marks.update(east, nowMs: 1) { $0.archivedAtMs = 1 }
        XCTAssertEqual(input().rows, [west])
        XCTAssertEqual(input(true).rows, [east])
        XCTAssertNil(input().revision)
        XCTAssertNil(input(true).revision)
        state.tasks = [east]
        XCTAssertEqual(input(true).revision, state.sessionListRevision)
        XCTAssertNotEqual(input(true).revision, original.revision)
    }

    func testSDKRejectsRepeatedRowsAndBuckets() {
        for string in [
            #"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}},{"task":{"id":"one"}}]}]}"#,
            #"{"sections":[{"bucket":"working","rows":[]},{"bucket":"working","rows":[]}]}"#,
            #"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]},{"bucket":"ready","rows":[{"task":{"id":"one"}}]}]}"#,
        ] {
            var cache = SessionProjectionCache()
            XCTAssertNil(cache.groups([row("sample")], query: "", width: 800) { _, _ in Data(string.utf8) })
        }
    }

    func testSDKInputChangesOnlyWhenRowsChangeAcrossGridMenuAndSearch() {
        var cache = SessionProjectionCache()
        var updates: [Bool] = []
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]}]}"#.utf8)
        func read(_ task: TaskRecord, _ query: String, _ width: Float) -> TaskGroups? {
            cache.groups([task], query: query, width: width) { _, changed in
                updates.append(changed)
                return result
            }
        }

        let task = row("café")
        for _ in 0..<3 {
            XCTAssertEqual(read(task, "", 800)?.working, [task])
            XCTAssertEqual(read(task, "", 360)?.working, [task])
            XCTAssertEqual(read(task, "café", 800)?.working, [task])
        }
        XCTAssertEqual(updates, [true, false, false])
        _ = read(task, "cafe\u{301}", 800)
        _ = read(task, "café", 800)
        XCTAssertEqual(updates, [true, false, false, false, false], "Only the latest search stays cached per viewport.")
        let changed = row("cafe\u{301}")
        XCTAssertEqual(read(changed, "", 800)?.working.first.map { Data($0.prompt.utf8) }, Data(changed.prompt.utf8))
        XCTAssertEqual(updates.last, true)
        _ = read(task, "", 360)
        XCTAssertEqual(updates.suffix(2), [true, true])
    }

    func testSDKCacheKeepsTheCallersFacetsAndRejectsAmbiguousOrMalformedInput() {
        var cache = SessionProjectionCache()
        var first = row("sample")
        first.facets = ["key": .int(1)]
        var next = first
        next.facets = ["key": .double(1)]
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]}]}"#.utf8)
        _ = cache.groups([first], query: "", width: 800) { _, _ in result }
        let group = cache.groups([next], query: "", width: 800) { _, _ in result }
        XCTAssertEqual(group?.working.first?.facets, next.facets)
        XCTAssertNil(cache.groups([first, first], query: "", width: 800) { _, _ in result })
        let malformed = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one","host_id":1}}]}]}"#.utf8)
        XCTAssertNil(cache.groups([first], query: "", width: 800) { _, _ in malformed })
        XCTAssertNil(cache.groups([first], query: "", width: 800) { _, _ in nil })
        XCTAssertEqual(cache.groups([first], query: "", width: 800) { _, changed in
            XCTAssertTrue(changed, "A failed projection must retry with a complete input.")
            return result
        }?.working, [first])
    }

    func testSDKMissingOrUnknownLabelKeepsAValidOrder() {
        var cache = SessionProjectionCache()
        let first = row("sample")
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"},"project_label":123}]}]}"#.utf8)
        let groups = cache.groups([first], query: "", width: 360) { _, _ in result }
        XCTAssertEqual(groups?.working, [first])
        XCTAssertEqual(groups?.projectLabels, [:])
    }

    func testSDKCacheSkipsUnboundedResultsAndNonFiniteInput() {
        var cache = SessionProjectionCache()
        let task = row("fixture")
        let result = Data(#"{"sections":[]}"#.utf8)
        var calls = 0
        for _ in 0..<2 {
            _ = cache.groups([task], query: String(repeating: "x", count: 4097), width: 360) { _, _ in
                calls += 1
                return result
            }
        }
        XCTAssertEqual(calls, 2)
        var invalid = task
        invalid.facets["value"] = .double(.nan)
        XCTAssertNil(cache.groups([invalid], query: "", width: 360) { _, _ in
            XCTFail("Non-JSON facets must not reach the SDK.")
            return result
        })
    }

    #if canImport(VaporCoreBindings)
    // spec[verify ui.chip.project-label]
    func testProjectLabelsRestoreTheFullListAfterAnArchiveFilterAndResize() {
        let bridge = VaporAppCoreBridge()
        let east = row("East", id: "east")
        let state = PoolState(tasks: [east, row("West", id: "west")])
        var marks = SessionMarks()
        func projects(_ width: Float) -> [String] {
            bridge.labels(for: state, marks: .init(marks), archived: false, width: width).keys.sorted()
        }
        XCTAssertEqual(projects(800), ["East", "West"])
        marks.update(east, nowMs: 1) { $0.archivedAtMs = 1 }
        XCTAssertEqual(projects(800), ["West"])
        marks.update(east, nowMs: 2) { $0.archivedAtMs = nil }
        XCTAssertEqual(projects(360), ["East", "West"])
    }

    // spec[verify session.grid.identity] spec[verify ui.app.shared-contracts]
    func testCompactRefreshReleasesThePreviousFullInputAfterZeroWidthLayout() throws {
        let core = try SurfaceCore.open(deviceId: "test", path: nil)
        var cache = SessionProjectionCache()
        let first = SessionProjectionSource(rows: [row("first prompt")])
        XCTAssertNil(cache.compactGroups(first.rows, query: "", width: 0, revision: first.revision) {
            try $0.project(core, query: "", width: 0)
        })
        let fallback = cache.groups(first.rows, query: "", width: 0, revision: first.revision) { bytes, _ in
            try core.updateTasks(json: String(decoding: bytes, as: UTF8.self))
            return try Data(core.sessions(width: 0).utf8)
        }
        XCTAssertEqual(fallback?.working, first.rows)
        XCTAssertTrue(cache.retainsInput)

        let second = SessionProjectionSource(rows: [row("next prompt", id: "two")])
        let refreshed = cache.compactGroups(second.rows, query: "", width: 800, revision: second.revision) {
            try $0.project(core, query: "", width: 800)
        }
        XCTAssertEqual(refreshed?.working, second.rows)
        XCTAssertFalse(cache.contains(first.rows[0].hostIdentity))
        XCTAssertFalse(cache.retainsInput)
    }

    // spec[verify session.grid.identity] spec[verify ui.app.shared-contracts]
    func testCompactProjectionSendsOnlyChangedRecordsAndRecoversFromALostBase() throws {
        let core = try SurfaceCore.open(deviceId: "test", path: nil)
        var cache = SessionProjectionCache()
        var calls: [(base: UInt64?, records: Int, identities: Int)] = []
        var tasks = (0..<PoolState.maxTrackedTasks).map { row("fixture", id: String($0)) }
        func groups(_ query: String = "", width: Float = 800) throws -> TaskGroups {
            let answer = cache.compactGroups(tasks, query: query, width: width, revision: nil) { request in
                switch request {
                case .update(let base, let rows): calls.append((base, rows.filter { $0.recordJson != nil }.count, rows.count))
                case .filter(let base): calls.append((base, 0, 0))
                }
                return try request.project(core, query: query, width: width)
            }
            let fresh = try SurfaceCore.open(deviceId: "full", path: nil)
            try fresh.updateTasks(json: String(decoding: JSONEncoder().encode(tasks), as: UTF8.self))
            fresh.search(query: query)
            let expected = try JSONDecoder().decode(SessionProjection.self, from: Data(fresh.sessions(width: width).utf8))
            let order = try XCTUnwrap(expected.order(tasks))
            XCTAssertEqual(answer, TaskPresentation.rehomeLanding(order.groups(tasks)))
            return try XCTUnwrap(answer)
        }
        XCTAssertEqual(try groups().working.count, tasks.count)
        _ = try groups()
        XCTAssertEqual(calls.map(\.records), [tasks.count])
        tasks[4] = row("café", id: "4")
        _ = try groups()
        XCTAssertEqual(calls.last?.records, 1)
        tasks[4] = row("cafe\u{301}", id: "4")
        let edited = try groups()
        XCTAssertEqual(calls.last?.records, 1)
        XCTAssertEqual(Array(try XCTUnwrap(edited.working.first { $0.id == "4" }).title.utf8), Array("cafe\u{301}".utf8))
        _ = try groups("fixture", width: 360)
        XCTAssertEqual(calls.last?.records, 0)
        XCTAssertEqual(calls.last?.identities, 0)
        tasks.reverse()
        _ = try groups()
        XCTAssertEqual(calls.last?.records, 0)
        XCTAssertEqual(calls.last?.identities, tasks.count)
        try core.updateTasks(json: "[]")
        tasks[0] = row("changed", id: tasks[0].id)
        _ = try groups()
        XCTAssertEqual(calls.suffix(2).map(\.records), [1, tasks.count])
        XCTAssertNil(calls.last?.base)
        tasks[1].hostId = "remote"
        _ = try groups()
        XCTAssertEqual(calls.last?.records, tasks.count)
        XCTAssertNil(calls.last?.base)
    }

    // spec[verify session.grid.identity]
    func testCompactProjectionFollowsAcceptedEventsIncludingHostAndEviction() throws {
        let bridge = VaporAppCoreBridge()
        let core = try XCTUnwrap(bridge.surface)
        func hosted(_ host: String, _ title: String, at time: UInt64) -> TaskRecord {
            var task = TaskRecord(id: "same", prompt: title, title: title, provider: .claude, cwd: "/w",
                                  project: "desk", rexSession: "", state: .working, headline: title,
                                  createdAtSecs: 1, updatedAtSecs: time)
            task.hostId = host
            return task
        }
        let first = hosted("café", "first", at: 10)
        let second = hosted("cafe\u{301}", "second", at: 10)
        var pool = PoolState(tasks: [first, second])
        func read() throws -> [TaskRecord] {
            let result = bridge.sessionGroups(pool.tasks, query: "").working
            let projection = try JSONDecoder().decode(SessionProjection.self, from: Data(core.sessions(width: 800).utf8))
            XCTAssertEqual(projection.order(pool.tasks)?.groups(pool.tasks).working, result)
            return result
        }
        let original = try read()
        _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(hosted("café", "late", at: 2)), nowSecs: 11)
        _ = PoolReducer.reduce(state: &pool, event: .taskRemoved(taskId: "same"), nowSecs: 11)
        XCTAssertEqual(try read(), original)
        _ = PoolReducer.reduce(state: &pool, event: .taskRemoved(taskId: "same"), nowSecs: 11, hostId: "café")
        XCTAssertEqual(try read().map(\.hostIdentity), [second.hostIdentity])
        pool.tasks = (0..<PoolState.maxTrackedTasks).map { row("live", id: String($0)) }
        _ = try read()
        _ = PoolReducer.reduce(state: &pool, event: .taskUpdated(hosted("desk", "new", at: 30)), nowSecs: 30)
        let after = try read()
        XCTAssertEqual(after.count, PoolState.maxTrackedTasks)
        XCTAssertEqual(after.first?.title, "new")
    }

    // spec[verify session.grid.identity]
    func testSessionCacheReusesKnownEditsAndForgetsRowsAtConnectionAndMembershipBoundaries() throws {
        let bridge = VaporAppCoreBridge()
        let core = try XCTUnwrap(bridge.surface)
        var task = row("sample")
        task.hostId = "desk"
        var event = SurfaceUpdate()
        event.confirmedTasks = true
        let edit = SurfaceFrame.Change.event(.taskUpdated(row("edited")), host: "desk")
        _ = bridge.sessionGroups([task], query: "sample")
        bridge.reconcileSessionProjections(edit, update: event)
        XCTAssertTrue(try core.sessions(width: 360).contains("sample"))
        for change in [SurfaceFrame.Change.reconnecting(1, 0), .stopped,
                       .event(.taskRemoved(taskId: "one"), host: "desk"),
                       .event(.taskUpdated(row("edited")), host: "other"),
                       .event(.taskUpdated(row("new", id: "two")), host: "desk")] {
            _ = bridge.sessionGroups([task], query: "sample")
            bridge.reconcileSessionProjections(change, update: event)
            XCTAssertFalse(try core.sessions(width: 360).contains("sample"))
        }
        _ = bridge.sessionGroups([task], query: "sample")
        event.needsBaseline = true
        bridge.reconcileSessionProjections(edit, update: event)
        XCTAssertFalse(try core.sessions(width: 360).contains("sample"))
    }

    // spec[verify session.grid.stable-order] spec[verify session.grid.identity]
    func testCompactProjectionMatchesFullListAcrossHiddenUpdatesAndQuestionChanges() throws {
        let core = try SurfaceCore.open(deviceId: "compact", path: nil)
        let control = try SurfaceCore.open(deviceId: "full", path: nil)
        var cache = SessionProjectionCache()
        func fixture(_ host: String, _ label: String, _ state: TaskState, _ time: UInt64,
                     ask: Bool = false) -> TaskRecord {
            TaskRecord(id: "same", prompt: label, title: label, provider: .codex, cwd: "/w",
                       project: "/work/\(host)/shared-project", rexSession: "", state: state,
                       headline: label, createdAtSecs: 1, updatedAtSecs: time, hostId: host,
                       attention: ask ? TaskAttention(kind: .question, message: "Which build?", sinceSecs: time) : nil)
        }
        var source = SessionProjectionSource(rows: [fixture("east", "visible", .working, 1),
                                                    fixture("west", "hidden", .working, 2)])
        func compare(_ query: String, _ width: Float) throws -> TaskGroups {
            let actual = cache.compactGroups(source.rows, query: query, width: width, revision: source.revision) {
                try $0.project(core, query: query, width: width)
            }
            try control.updateTasks(json: String(decoding: JSONEncoder().encode(source.rows), as: UTF8.self))
            control.search(query: query)
            let full = try JSONDecoder().decode(SessionProjection.self, from: Data(control.sessions(width: width).utf8))
            let expected = try XCTUnwrap(full.order(source.rows)).groups(source.rows)
            XCTAssertEqual(actual, TaskPresentation.rehomeLanding(expected))
            return try XCTUnwrap(actual)
        }
        XCTAssertEqual(try compare("", 1240).working.count, 2)
        XCTAssertEqual(try compare("visible", 480).working.map(\.hostId), ["east"])
        source.rows[1] = fixture("west", "hidden", .waiting, 3, ask: true)
        XCTAssertTrue(try compare("visible", 480).needsYou.isEmpty)
        XCTAssertEqual(try compare("", 1240).needsYou.map(\.hostId), ["west"])
        source.rows[1] = fixture("west", "visible", .idle, 4)
        source.rows[0] = fixture("east", "visible", .exited, 5)
        let finished = try compare("visible", 480)
        XCTAssertEqual(finished.ready.map(\.hostId), ["west"])
        XCTAssertEqual(finished.done.map(\.hostId), ["east"])
        XCTAssertTrue(try compare("absent", 480).done.isEmpty)
        source.rows.remove(at: 0)
        XCTAssertEqual(try compare("", 1240).ready.map(\.hostId), ["west"])
    }

    func testCompactProjectionRejectsAMissingRepeatedOrUnknownRowAndRetriesOnlyOnce() throws {
        let core = try SurfaceCore.open(deviceId: "test", path: nil)
        let source = SessionProjectionSource(rows: [row("one"), row("two", id: "two")])
        for malformed in 0...2 {
            var cache = SessionProjectionCache()
            let invalid = cache.compactGroups(source.rows, query: "", width: 800, revision: source.revision) { request in
                var view = try request.project(core, query: "", width: 800)
                switch malformed {
                case 0: view.rows.removeLast()
                case 1: view.rows[1] = view.rows[0]
                default: view.rows[0].key.id = "absent"
                }
                return view
            }
            XCTAssertNil(invalid)
        }
        var cache = SessionProjectionCache()
        let first = cache.compactGroups(source.rows, query: "", width: 800, revision: source.revision) {
            try $0.project(core, query: "", width: 800)
        }
        XCTAssertEqual(first?.working.count, 2)
        var calls = 0
        let interrupted = cache.compactGroups(source.rows, query: "one", width: 800, revision: source.revision) { request in
            calls += 1
            switch request {
            case .filter: XCTAssertEqual(calls, 1)
            case .update(let base, let rows):
                XCTAssertEqual(calls, 2)
                XCTAssertNil(base)
                XCTAssertEqual(rows.compactMap(\.recordJson).count, 2)
            }
            throw CocoaError(.fileReadCorruptFile)
        }
        XCTAssertNil(interrupted)
        XCTAssertEqual(calls, 2)
    }

    func testSDKDiscardClearsRowsSearchAndLabelsBeforeAnotherConnection() throws {
        let bridge = VaporAppCoreBridge()
        let surface = try XCTUnwrap(bridge.surface)
        let task = row("sample")
        XCTAssertEqual(bridge.sessionGroups([task], query: "sample").working, [task])
        XCTAssertFalse(bridge.labels(for: [task], width: 360).isEmpty)
        XCTAssertTrue(try surface.sessions(width: 360).contains("sample"))
        bridge.discardSessionProjections()
        let unloaded = try surface.sessions(width: 360)
        XCTAssertFalse(unloaded.contains("sample"))
        XCTAssertFalse(unloaded.contains("one"))
        XCTAssertEqual(bridge.sessionGroups([task], query: "sample").working, [task])
        XCTAssertTrue(try surface.sessions(width: 360).contains("sample"))
        _ = bridge.sessionGroups([], query: "")
        XCTAssertFalse(try surface.sessions(width: 360).contains("sample"))
        _ = bridge.sessionGroups([task], query: String(repeating: "s", count: 4097))
        let oversized = try surface.sessions(width: 360)
        XCTAssertFalse(oversized.contains("ssss"))
        XCTAssertFalse(oversized.contains("sample"))
    }
    #endif
}
