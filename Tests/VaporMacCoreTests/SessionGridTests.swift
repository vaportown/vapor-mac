// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

private func task(_ id: String, created: UInt64 = 100, updated: UInt64? = nil, project: String = "vapor",
                  state: TaskState = .working, host: String? = nil) -> TaskRecord {
    var record = TaskRecord(id: id, prompt: "", title: id, provider: .claude, cwd: "/w", project: project,
                            rexSession: "", state: state, headline: "", createdAtSecs: created,
                            updatedAtSecs: updated ?? created)
    record.hostId = host
    return record
}

final class SessionRowMenuTests: XCTestCase {
    func testRowMenuSwipeLeavesBackAndVerticalScrollingAlone() {
        XCTAssertTrue(SessionRowGesture.opensActions(startX: 160, horizontal: -70, vertical: 11))
        XCTAssertFalse(SessionRowGesture.opensActions(startX: 10, horizontal: -80, vertical: 0))
        XCTAssertFalse(SessionRowGesture.opensActions(startX: 160, horizontal: 76, vertical: 0))
        XCTAssertFalse(SessionRowGesture.opensActions(startX: 160, horizontal: -50, vertical: 61))
        XCTAssertFalse(SessionRowGesture.opensActions(startX: 160, horizontal: -19, vertical: 1))
    }

    func testRowMenuFollowsOnlyTheSameSessionOnTheSameConnection() {
        let relay = URL(string: "https://relay.example")!
        let mode = RelayConnectionMode.cloudRelay(baseURL: relay, token: "account-a")
        let east = task("s", host: "east")
        let target = SessionRowMenuTarget(east, mode: mode)
        let updated = task("s", updated: 210, state: .idle, host: "east")
        XCTAssertEqual(target.record(in: [task("s", host: "west"), updated], mode: mode), updated)
        XCTAssertNil(target.record(in: [task("s", created: 300, host: "east")], mode: mode))
        XCTAssertNil(target.record(in: [east], mode: .cloudRelay(baseURL: relay, token: "account-b")))
        XCTAssertNil(target.record(in: [], mode: mode))
    }
}

final class SessionGridKeyTests: XCTestCase {
    func testKeysSortBetweenTheirNeighboursAndStayValid() {
        var rng = SplitMix(seed: 0x5EED)
        for _ in 0..<200 {
            var keys = [FractionalKey.between(nil, nil)]
            for _ in 0..<12 {
                let i = Int(rng.next() % UInt64(keys.count + 1))
                let key = FractionalKey.between(i > 0 ? keys[i - 1] : nil, i < keys.count ? keys[i] : nil)
                XCTAssertTrue(FractionalKey.isValid(key), key)
                keys.insert(key, at: i)
            }
            XCTAssertEqual(keys, keys.sorted { FractionalKey.precedes($0, $1) })
            XCTAssertEqual(Set(keys).count, keys.count)
        }
    }

    func testRepeatedMovesIntoOneGapGrowSlowly() {
        var low = FractionalKey.between(nil, nil)
        let high = FractionalKey.between(low, nil)
        for _ in 0..<100 { low = FractionalKey.between(low, high) }
        XCTAssertLessThan(low.count, 25)
        XCTAssertTrue(FractionalKey.precedes(low, high))
    }

    func testSpreadIsAscendingAndShort() {
        let keys = FractionalKey.spread(200, after: nil, before: "V")
        XCTAssertEqual(keys.count, 200)
        XCTAssertEqual(keys, keys.sorted { FractionalKey.precedes($0, $1) })
        XCTAssertTrue(FractionalKey.precedes(keys.last!, "V"))
        XCTAssertLessThanOrEqual(keys.map(\.count).max()!, 4)
    }

    func testAnEqualUpperBoundIsIgnored() {
        XCTAssertTrue(FractionalKey.precedes("V", FractionalKey.between("V", "V")))
        XCTAssertFalse(FractionalKey.isValid("V0"))
        XCTAssertFalse(FractionalKey.isValid(""))
        XCTAssertFalse(FractionalKey.isValid("a-b"))
    }
}

final class SessionGridTests: XCTestCase {
    // spec[verify session.archive.reversible+2]
    func testSectionsPinnedThenOpenThenRecentAndArchiveHidesFromTheLiveGrid() {
        let open = [task("a", created: 10), task("b", created: 30), task("c", created: 20)]
        let ended = [task("d", created: 1, updated: 50, state: .exited), task("e", created: 2, updated: 60, state: .exited)]
        var marks = SessionMarks()
        marks.update(open[2], nowMs: 1) { $0.pinned = true }
        marks.update(ended[0], nowMs: 2) { $0.pinned = true }
        marks.update(open[0], nowMs: 3) { $0.archivedAtMs = 3 }
        marks.update(ended[1], nowMs: 4) { $0.archivedAtMs = 9 }

        let live = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        XCTAssertEqual(live.pinned.map(\.id), ["c", "d"])
        XCTAssertEqual(live.sessions.map(\.id), ["b"])
        XCTAssertEqual(live.recent.map(\.id), [])
        XCTAssertNil(live.section(of: "a"))

        let archive = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: true)
        XCTAssertEqual(archive.archived.map(\.id), ["e", "a"], "newest archive first")
    }

    func testArchiveBreaksTimeTiesByHostIdentityAcrossOpenAndEndedSessions() {
        let a = task("same", host: "a"), b = task("same", state: .exited, host: "b")
        let c = task("c:local"), d = task("d", host: "d"), unmarked = task("same", host: "other")
        var marks = SessionMarks()
        for row in [a, b, c, d] {
            marks.update(row, nowMs: 5) { $0.archivedAtMs = row.id == "d" ? 6 : 5 }
        }
        let grid = SessionGrid.arrange(open: [a, d, unmarked, c], ended: [b], marks: marks, archived: true)
        XCTAssertEqual(grid.archived.map(\.hostIdentity), [d, c, a, b].map(\.hostIdentity))
    }

    // spec[verify session.grid.stable-order]
    func testNewSessionsEnterFirstAndMovedCellsKeepTheirPlaces() {
        let tasks = [task("old", created: 1), task("mid", created: 2), task("new", created: 3)]
        var marks = SessionMarks()
        XCTAssertEqual(SessionGrid.personOrder(tasks, marks: marks).map(\.id), ["new", "mid", "old"])

        // Move "new" to the end: the cells before it receive keys once.
        let order = ["new", "mid", "old"]
        let changed = SessionGrid.keysForMove(subject: "new", to: 2, order: order, keys: [:])
        XCTAssertEqual(Set(changed.keys), ["new", "mid", "old"])
        for t in tasks { marks.update(t, nowMs: 1) { $0.gridKey = changed[t.id] } }
        XCTAssertEqual(SessionGrid.personOrder(tasks, marks: marks).map(\.id), ["mid", "old", "new"])

        // A later move writes only the moved cell, and a state change moves nothing.
        let keys = marks.sessions.compactMapValues(\.gridKey)
        let second = SessionGrid.keysForMove(subject: "old", to: 0, order: ["mid", "old", "new"], keys: keys)
        XCTAssertEqual(Array(second.keys), ["old"])
        marks.update(tasks[0], nowMs: 2) { $0.gridKey = second["old"] }
        let ready = [task("old", created: 1, state: .idle), tasks[1], tasks[2], task("newest", created: 9)]
        XCTAssertEqual(SessionGrid.personOrder(ready, marks: marks).map(\.id), ["newest", "old", "mid", "new"])
    }

    func testEqualKeysFromTwoDevicesDrawTheSameOrderAndAMoveRepairsThem() {
        let tasks = [task("x"), task("y"), task("z")]
        var marks = SessionMarks()
        for t in tasks { marks.update(t, nowMs: 1) { $0.gridKey = "V" } }
        let first = SessionGrid.personOrder(tasks, marks: marks).map(\.id)
        XCTAssertEqual(first, SessionGrid.personOrder(tasks.reversed(), marks: marks).map(\.id))
        XCTAssertEqual(first, ["x", "y", "z"])

        let changed = SessionGrid.keysForMove(subject: "z", to: 1, order: first, keys: ["x": "V", "y": "V", "z": "V"])
        for t in tasks { if let k = changed[t.id] { marks.update(t, nowMs: 2) { $0.gridKey = k } } }
        XCTAssertEqual(SessionGrid.personOrder(tasks, marks: marks).map(\.id), ["x", "z", "y"])
    }

    func testRecentIsNewestFirstWithDayGroupsAndPages() {
        let today: UInt64 = 1_000_000
        XCTAssertEqual(RecentDay.of(today + 5, startOfTodaySecs: today), .today)
        XCTAssertEqual(RecentDay.of(today - 5, startOfTodaySecs: today), .yesterday)
        XCTAssertEqual(RecentDay.of(today - 86_401, startOfTodaySecs: today), .earlier)

        let ended = (0..<30).map { task("r\($0)", updated: UInt64($0), state: .exited) }
        let layout = SessionGrid.arrange(open: [], ended: ended, marks: SessionMarks(), archived: false)
        XCTAssertEqual(layout.recent.first?.id, "r29")
        XCTAssertEqual(SessionGrid.drawnOrder(layout, archived: false, recentShown: SessionGrid.recentPage).count, 24)
    }

    func testReturnFromNotificationRevealsALaterClosedSessionWithoutShrinkingThePage() throws {
        let target = task("late", state: .exited, host: "studio")
        let first = (0..<SessionGrid.recentPage).map { task("first-\($0)", host: "studio") }
        let rows = [task("late", host: "other")] + first + [target]
        var selection = CompanionSessionSelection()
        selection.receive(PushRoute(hostId: "studio", taskId: target.id))
        let requested = try XCTUnwrap(selection.requested(in: rows))
        selection.open(requested)
        let id = try XCTUnwrap(selection.inspected(in: rows)?.hostIdentity)
        let limit = SessionGrid.pageLimit(for: id, in: rows, shown: SessionGrid.recentPage)
        XCTAssertEqual(limit, 2 * SessionGrid.recentPage)
        XCTAssertEqual(rows.prefix(limit).last?.hostIdentity, target.hostIdentity)
        XCTAssertEqual(SessionGrid.pageLimit(for: id, in: [target] + first, shown: limit), limit)
        XCTAssertEqual(SessionGrid.pageLimit(for: id, in: Array(rows.dropLast()), shown: SessionGrid.recentPage),
                       SessionGrid.recentPage)
    }
}

final class SessionGridIdentityTests: XCTestCase {
    func testHostQualifiedIdsKeepTwoMacsApart() {
        let one = task("t1", host: "studio"), two = task("t1", host: "laptop")
        var marks = SessionMarks()
        marks.update(one, nowMs: 1) { $0.archivedAtMs = 1 }
        XCTAssertTrue(marks.isArchived(one))
        XCTAssertFalse(marks.isArchived(two))
        XCTAssertEqual(marks.sessions["studio:t1"]?.hostId, "studio")
    }

    func testAMarkMadeOnThisMacNeverAppliesToAnotherMacsSessionWithTheSameId() {
        var marks = SessionMarks(localHostId: "studio")
        let local = task("t1")
        marks.update(local, nowMs: 1) { $0.pinned = true }
        XCTAssertEqual(marks.sessions["t1"]?.hostId, "studio", "the local mark records this Mac")
        XCTAssertTrue(marks.isPinned(local))
        XCTAssertTrue(marks.isPinned(task("t1", host: "studio")), "the same session seen over the relay")
        XCTAssertFalse(marks.isPinned(task("t1", host: "laptop")), "another Mac's session with the same id")
        // A mark from before this Mac's host was known stays with this Mac only.
        var older = SessionMarks(sessions: ["t2": SessionMark(taskId: "t2", hostId: nil, sessionId: nil, pinned: true)],
                                 localHostId: "studio")
        XCTAssertTrue(older.isPinned(task("t2", host: "studio")))
        XCTAssertFalse(older.isPinned(task("t2", host: "laptop")))
        older.update(task("t2", host: "laptop"), nowMs: 2) { $0.archivedAtMs = 2 }
        XCTAssertEqual(older.sessions["laptop:t2"]?.hostId, "laptop", "an edit there makes that Mac its own mark")
        XCTAssertNil(older.sessions["t2"]?.archivedAtMs)
    }

    func testLookupPrefersTheExactMarkThenTheFirstMatchingAlias() {
        let local = task("same"), paired = task("same", host: "studio")
        let marks = SessionMarks(sessions: [
            "old-z": SessionMark(taskId: local.id, hostId: "studio", archivedAtMs: 3),
            "old-a": SessionMark(taskId: local.id, hostId: "studio", archivedAtMs: 2),
            paired.hostIdentity: SessionMark(taskId: local.id, hostId: "studio", archivedAtMs: 1),
            "other": SessionMark(taskId: "different", hostId: "laptop", pinned: true),
            "accent": SessionMark(taskId: "é", pinned: true),
        ], localHostId: "studio")
        let index = SessionMarks.Lookup(marks)
        XCTAssertEqual(index.mark(for: paired)?.archivedAtMs, 1)
        XCTAssertEqual(index.mark(for: local)?.archivedAtMs, 2)
        XCTAssertNil(index.mark(for: task(local.id, host: "laptop")))
        XCTAssertNil(index.mark(for: task("different", host: "studio")))
        XCTAssertNil(index.mark(for: task("e\u{301}")))
        XCTAssertEqual(index.mark(for: task("é"))?.pinned, true)
    }

    func testLookupKeepsItsSnapshotWhenTheOriginalMarksChange() {
        let row = task("same", host: "studio")
        var marks = SessionMarks(sessions: [
            row.hostIdentity: SessionMark(taskId: row.id, hostId: row.hostId, pinned: true),
        ])
        let before = SessionMarks.Lookup(marks)
        marks.sessions.removeAll()
        marks.sessions["legacy"] = SessionMark(taskId: row.id, hostId: row.hostId, archivedAtMs: 2)
        let after = SessionMarks.Lookup(marks)
        XCTAssertTrue(before.isPinned(row))
        XCTAssertFalse(before.isArchived(row))
        XCTAssertFalse(after.isPinned(row))
        XCTAssertTrue(after.isArchived(row))
    }

    func testTheIndexAnswersLikeTheStoredKeyOnMixedIds() {
        var rng = SplitMix(seed: 0xB0A7)
        for localHost in [nil, "h0"] as [String?] {
            var marks = SessionMarks(localHostId: localHost)
            for n in 0..<120 {
                let host = [nil, "h0", "h1", "h2"][Int(rng.next() % 4)]
                let key = host.map { "\($0):s\(n % 40)" } ?? "s\(n % 40)"
                marks.sessions[key] = SessionMark(taskId: "s\(n % 40)", hostId: host, sessionId: nil,
                                                  updatedAtMs: Int64(n))
            }
            let lookup = SessionMarks.Lookup(marks)
            for id in 0..<45 {
                for host in [nil, "h0", "h1", "h3"] as [String?] {
                    let t = task("s\(id)", host: host)
                    XCTAssertEqual(lookup.mark(for: t), marks.storedKey(for: t).flatMap { marks.sessions[$0] },
                                   "\(host ?? "-"):s\(id) with local host \(localHost ?? "-")")
                }
            }
        }
    }

    func testAMarkWithNothingLeftIsDropped() {
        let t = task("a")
        var marks = SessionMarks()
        marks.update(t, nowMs: 1) { $0.archivedAtMs = 1 }
        marks.update(t, nowMs: 2) { $0.archivedAtMs = nil }
        XCTAssertTrue(marks.sessions.isEmpty)
    }

    func testAMarkAppliesWithAndWithoutAHostId() {
        let relay = task("t1", host: "studio"), local = task("t1")
        var marks = SessionMarks()
        marks.update(relay, nowMs: 1) { $0.pinned = true }
        XCTAssertTrue(marks.isPinned(local), "the local daemon's bare id finds the relay's mark")
        marks.update(local, nowMs: 2) { $0.gridKey = "V" }
        XCTAssertEqual(Array(marks.sessions.keys), ["studio:t1"], "the mark stays in one place")
        XCTAssertEqual(marks.mark(for: relay)?.gridKey, "V")
        XCTAssertFalse(marks.isPinned(task("t1", host: "laptop")), "another Mac's session with the same id")
        let layout = SessionGrid.arrange(open: [local], ended: [], marks: marks, archived: false)
        XCTAssertEqual(layout.pinned.map(\.id), ["t1"])
    }
}

final class SessionGridMoveTests: XCTestCase {
    func testTheWalkOrderHoldsEveryCellDrawnWithPromptsAtTheHeadOfSessions() {
        var marks = SessionMarks()
        marks.update(task("p", created: 5), nowMs: 1) { $0.pinned = true }
        let (_, _, layout) = arranged(marks)
        XCTAssertEqual(layout.pinned.map(\.id), ["p"])
        let walk = SessionGrid.walkOrder(layout, archived: false, recentShown: 10, pending: ["dispatch-2", "dispatch-1"],
                                         hidden: ["c"])
        XCTAssertEqual(walk, ["p", "dispatch-2", "dispatch-1", "a", "b", "d", "e"],
                       "pinned, the prompts, the sessions without the one drawn as its failed prompt, then recent")
        XCTAssertEqual(SessionGrid.walkOrder(layout, archived: false, recentShown: 0, pending: [], hidden: []),
                       SessionGrid.drawnOrder(layout, archived: false, recentShown: 0).map(\.hostIdentity))
        XCTAssertEqual(SessionGrid.walkOrder(layout, archived: true, recentShown: 10, pending: ["dispatch-1"], hidden: []), [],
                       "the archive draws no prompts")
    }

    /// Sessions a (newest) to d, with e finished and p pinned.
    private func arranged(_ marks: SessionMarks = SessionMarks()) -> ([TaskRecord], [TaskRecord], SessionGridLayout) {
        let open = [task("a", created: 40), task("b", created: 30), task("c", created: 20), task("d", created: 10), task("p", created: 5)]
        let ended = [task("e", created: 1, updated: 2, state: .exited)]
        return (open, ended, SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false))
    }

    private func applying(_ change: GridChange?, to marks: SessionMarks, tasks: [TaskRecord]) -> SessionMarks {
        var next = marks
        guard let change else { return next }
        for t in tasks {
            if let key = change.keys[t.hostIdentity] { next.update(t, nowMs: 1) { $0.gridKey = key } }
            if t.hostIdentity == change.subject {
                next.update(t, nowMs: 1) {
                    if change.clearsKey { $0.gridKey = nil }
                    if let pinned = change.pinned { $0.pinned = pinned }
                }
            }
        }
        return next
    }

    // spec[verify session.grid.reorder]
    func testDroppingACellOnAnotherTakesItsPlace() {
        let (open, ended, layout) = arranged()
        let all = open + ended
        // a onto c: a came from earlier, so it lands after c.
        var marks = applying(SessionGrid.drop("a", on: "c", layout: layout, marks: SessionMarks()), to: SessionMarks(), tasks: all)
        XCTAssertEqual(SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false).sessions.map(\.id),
                       ["b", "c", "a", "d", "p"])
        // d onto b: d came from later, so it lands before b.
        let next = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        marks = applying(SessionGrid.drop("d", on: "b", layout: next, marks: marks), to: marks, tasks: all)
        XCTAssertEqual(SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false).sessions.map(\.id),
                       ["d", "b", "c", "a", "p"])
        XCTAssertNil(SessionGrid.drop("a", on: "a", layout: layout, marks: marks))
    }

    // spec[verify session.grid.pin]
    func testPinGoesLastAndRecentMayEnterPinnedButPinnedMayNotEnterSessions() {
        let (open, ended, layout) = arranged()
        let all = open + ended
        var marks = applying(SessionGrid.pin("c", layout: layout, marks: SessionMarks()), to: SessionMarks(), tasks: all)
        var now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        marks = applying(SessionGrid.move("e", to: .pinned, index: now.pinned.count, layout: now, marks: marks), to: marks, tasks: all)
        now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        XCTAssertEqual(now.pinned.map(\.id), ["c", "e"], "pin adds at the end; Recent may enter Pinned")
        XCTAssertEqual(now.recent.map(\.id), [])
        XCTAssertNil(SessionGrid.move("c", to: .sessions, index: 0, layout: now, marks: marks), "Pinned leaves only by Unpin")
        XCTAssertNil(SessionGrid.move("a", to: .recent, index: 0, layout: now, marks: marks), "Recent keeps its own order")
        XCTAssertNil(SessionGrid.pin("c", layout: now, marks: marks))
    }

    func testUnpinReturnsTheCellToTheEndOfItsSection() {
        let (open, ended, layout) = arranged()
        let all = open + ended
        var marks = applying(SessionGrid.drop("a", on: "d", layout: layout, marks: SessionMarks()), to: SessionMarks(), tasks: all)
        var now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        marks = applying(SessionGrid.pin("c", layout: now, marks: marks), to: marks, tasks: all)
        now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        let unpin = SessionGrid.unpin("c", layout: now, marks: marks)
        XCTAssertEqual(unpin?.pinned, false)
        XCTAssertEqual(unpin?.clearsKey, false)
        marks = applying(unpin, to: marks, tasks: all)
        now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        XCTAssertEqual(now.sessions.map(\.id), ["b", "d", "a", "p", "c"])
        XCTAssertNil(SessionGrid.unpin("c", layout: now, marks: marks))

        // A finished session goes back to its day in Recent.
        marks = applying(SessionGrid.pin("e", layout: now, marks: marks), to: marks, tasks: all)
        now = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false)
        XCTAssertEqual(now.pinnedEnded, ["e"])
        let back = SessionGrid.unpin("e", layout: now, marks: marks)
        XCTAssertEqual(back, GridChange(subject: "e", keys: [:], clearsKey: true, pinned: false))
        marks = applying(back, to: marks, tasks: all)
        XCTAssertEqual(SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false).recent.map(\.id), ["e"])
    }

    // spec[verify session.grid.reorder-keyboard]
    func testStepMovesWithinTheSectionAndStopsAtItsEnds() {
        let (open, ended, layout) = arranged()
        XCTAssertFalse(SessionGrid.canStep("a", by: -1, layout: layout))
        XCTAssertTrue(SessionGrid.canStep("a", by: 1, layout: layout))
        XCTAssertFalse(SessionGrid.canStep("e", by: -1, layout: layout), "Recent is not ordered by hand")
        XCTAssertNil(SessionGrid.step("a", by: -4, layout: layout, marks: SessionMarks()))
        let marks = applying(SessionGrid.step("a", by: 2, layout: layout, marks: SessionMarks()), to: SessionMarks(), tasks: open + ended)
        XCTAssertEqual(SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: false).sessions.map(\.id),
                       ["b", "c", "a", "d", "p"])
    }

    func testTheArchiveTakesNoMoves() {
        var marks = SessionMarks()
        let (open, ended, _) = arranged()
        marks.update(open[0], nowMs: 1) { $0.archivedAtMs = 1 }
        let archive = SessionGrid.arrange(open: open, ended: ended, marks: marks, archived: true)
        XCTAssertNil(SessionGrid.pin("a", layout: archive, marks: marks))
        XCTAssertNil(SessionGrid.move("a", to: .pinned, index: 0, layout: archive, marks: marks))
    }

    func testFilterAlsoMatchesTheCurrentChapterTitle() {
        let tasks = [task("a"), task("b"), task("c")]
        let title: (TaskRecord) -> String? = { $0.id == "b" ? "Release Hash fix" : nil }
        XCTAssertEqual(SessionGrid.filter(tasks, query: "hash release", matched: ["c"], chapterTitle: title).map(\.id), ["b", "c"])
        XCTAssertEqual(SessionGrid.filter(tasks, query: "  ", matched: [], chapterTitle: title).count, 3)
    }
}

final class SessionMarksLocationTests: XCTestCase {
    func testRendersJourneysAndTestsNeverGetAMarksFile() {
        let real = { () -> URL in XCTFail("the real folder was asked for"); return URL(fileURLWithPath: "/nowhere") }
        let env = ["VAPOR_MAC_MARKS_PATH": "/tmp/m.json", "VAPOR_MAC_STATE_PATH": "/tmp/s/state.json"]
        for args in [["Vapor", "--render-marketing", "/out"], ["Vapor", "--render-snapshots", "/out"]] {
            XCTAssertNil(SessionMarksFile.location(arguments: args, environment: [:], isTesting: false, defaultURL: real))
            XCTAssertNil(SessionMarksFile.location(arguments: args, environment: env, isTesting: false, defaultURL: real))
        }
        XCTAssertNil(SessionMarksFile.location(arguments: ["Vapor"], environment: ["VAPOR_MAC_MENU_BAR_JOURNEY": "/out"],
                                               isTesting: false, defaultURL: real))
        XCTAssertNil(SessionMarksFile.location(arguments: ["Vapor"], environment: [:], isTesting: true, defaultURL: real))
        XCTAssertEqual(SessionMarksFile.location(arguments: ["Vapor"], environment: env, isTesting: false, defaultURL: real)?.path,
                       "/tmp/m.json")
        XCTAssertNil(SessionMarksFile.location(arguments: ["Vapor"], environment: ["VAPOR_MAC_STATE_PATH": "/tmp/s/state.json"],
                                               isTesting: false, defaultURL: real),
                     "a diagnostics run with its own state keeps its marks in memory")
        let plain = SessionMarksFile.location(arguments: ["Vapor"], environment: ["VAPOR_MAC_MARKS_PATH": " "], isTesting: false,
                                              defaultURL: { URL(fileURLWithPath: "/default/session-marks.json") })
        XCTAssertEqual(plain?.path, "/default/session-marks.json")
    }

    func testTheFileIsPrivateFromTheStart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marks-mode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(SessionMarksFile.fileName)
        try SessionMarksFile.save(SessionMarks(), to: url)
        try SessionMarksFile.save(SessionMarks(), to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [SessionMarksFile.fileName],
                       "no temporary file is left behind")
    }
}

final class SessionProjectPaletteTests: XCTestCase {
    // spec[verify ui.chip.first-seen-order]
    func testProjectsTakeSlotsInFirstSeenOrderAndKeepThem() {
        let now: Int64 = 100 * 86_400_000
        var rows: [String: ProjectColour] = [:]
        let seen = [
            ProjectPalette.Sighting(project: "web", firstSeenAtMs: 30, lastActiveAtMs: now),
            ProjectPalette.Sighting(project: "api", firstSeenAtMs: 10, lastActiveAtMs: now),
            ProjectPalette.Sighting(project: "cli", firstSeenAtMs: 10, lastActiveAtMs: now),
        ]
        XCTAssertTrue(ProjectPalette.assign(&rows, sightings: seen, nowMs: now))
        XCTAssertEqual(rows["api"]?.slot, 1)
        XCTAssertEqual(rows["cli"]?.slot, 2)
        XCTAssertEqual(rows["web"]?.slot, 3)

        // A later sighting that claims an earlier first sight changes no colour.
        let again = [ProjectPalette.Sighting(project: "web", firstSeenAtMs: 1, lastActiveAtMs: now)]
        XCTAssertFalse(ProjectPalette.assign(&rows, sightings: again, nowMs: now))
        XCTAssertEqual(rows["web"]?.slot, 3)
    }

    func testAQuietSlotIsReusedAndAFullPaletteSharesTheLeastRecent() {
        let day: Int64 = 86_400_000
        let now = 100 * day
        var rows: [String: ProjectColour] = [:]
        for slot in 1...8 {
            rows["p\(slot)"] = ProjectColour(slot: slot, firstSeenAtMs: 0, lastActiveAtMs: now - Int64(slot) * day)
        }
        XCTAssertEqual(ProjectPalette.freeSlot(rows, nowMs: now), 8, "least recently active")
        rows["p5"]?.lastActiveAtMs = now - 40 * day
        XCTAssertEqual(ProjectPalette.freeSlot(rows, nowMs: now), 5, "quiet for 30 days")
    }

    // spec[verify ui.chip.project-colour]
    func testTwelveNewProjectsSpreadOverThePalette() {
        let now: Int64 = 100 * 86_400_000
        var rows: [String: ProjectColour] = [:]
        let seen = (0..<12).map { ProjectPalette.Sighting(project: "p\($0)", firstSeenAtMs: Int64($0), lastActiveAtMs: now) }
        ProjectPalette.assign(&rows, sightings: seen, nowMs: now)
        XCTAssertEqual((0..<12).map { rows["p\($0)"]!.slot }, [1, 2, 3, 4, 5, 6, 7, 8, 1, 2, 3, 4])
    }

    func testRepairMovesTheLaterSeenOfTwoAutomaticRowsOnOneSlot() {
        let now: Int64 = 100 * 86_400_000
        var rows = [
            "api": ProjectColour(slot: 1, firstSeenAtMs: 10, lastActiveAtMs: now),
            "web": ProjectColour(slot: 1, firstSeenAtMs: 20, lastActiveAtMs: now),
            "cli": ProjectColour(slot: 2, firstSeenAtMs: 5, lastActiveAtMs: now),
            "doc": ProjectColour(slot: 2, chosenBy: .person, firstSeenAtMs: 1, lastActiveAtMs: now),
        ]
        var other = rows
        XCTAssertEqual(ProjectPalette.repair(&rows, nowMs: now), ["web"])
        XCTAssertEqual(rows["web"]?.slot, 3)
        XCTAssertEqual(rows["api"]?.slot, 1)
        XCTAssertEqual(rows["cli"]?.slot, 2, "a person's choice is not a clash between automatic rows")
        ProjectPalette.repair(&other, nowMs: now)
        XCTAssertEqual(rows, other)
    }
}

final class SessionMarksFileTests: XCTestCase {
    func testOldLocalNamesRoundTripWithoutOverridingTheSession() throws {
        let data = Data(#"{"version":1,"sessions":{"a":{"task_id":"a","pinned":true,"title":{"text":"Manual","set_at_ms":5}}}}"#.utf8)
        var marks = try SessionMarksFile.decode(data)
        let t = task("a")
        XCTAssertTrue(marks.isPinned(t))
        marks.update(t, nowMs: 6) { $0.gridKey = "V" }
        XCTAssertTrue(String(decoding: try SessionMarksFile.encode(marks), as: UTF8.self).contains("Manual"))
        XCTAssertNotEqual(SessionDisplay(t).title, "Manual")
    }

    func testMarksRoundTripThroughTheFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(SessionMarksFile.fileName)
        XCTAssertEqual(SessionMarksFile.load(from: url).1, .missing)

        var marks = SessionMarks()
        marks.update(task("a"), nowMs: 5) {
            $0.pinned = true
            $0.gridKey = "V"
        }
        marks.update(task("a", host: "remote"), nowMs: 6) { $0.archivedAtMs = 6 }
        marks.update(task("b", host: "remote"), nowMs: 7) { $0.gridKey = "Z" }
        marks.projectColours["vapor"] = ProjectColour(slot: 3, firstSeenAtMs: 1, lastActiveAtMs: 2)
        let previous = JSONEncoder()
        previous.outputFormatting = [.sortedKeys, .prettyPrinted]
        try SessionMarksFile.writePrivately(previous.encode(marks), to: url)
        let reopened = SessionMarksFile.load(from: url).0
        XCTAssertEqual(reopened, marks)
        try SessionMarksFile.save(reopened, to: url)
        let (loaded, outcome) = SessionMarksFile.load(from: url)
        XCTAssertEqual(outcome, .loaded)
        XCTAssertEqual(loaded, marks)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("\"version\" : 1"))
        XCTAssertTrue(text.contains("\"grid_key\" : \"V\""))
    }

    func testADamagedOrNewerFileIsSetAsideAndTheGridStartsEmpty() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(SessionMarksFile.fileName)
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        for (body, reason) in [("{\"version\": 1, \"sessions\": [", "damaged"), ("{\"version\": 2}", "v2")] {
            try Data(body.utf8).write(to: url)
            let (marks, outcome) = SessionMarksFile.load(from: url, now: now)
            XCTAssertEqual(marks, SessionMarks())
            let aside = url.path + ".\(reason)-1765000000000"
            XCTAssertEqual(outcome, .setAside(aside))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: aside)), Data(body.utf8), "kept byte for byte")
            try FileManager.default.removeItem(atPath: aside)
        }
    }

    func testUnknownFieldsAndBadValuesAreTolerated() throws {
        let json = """
        {"version": 1, "future": true,
         "sessions": {"a": {"task_id": "a", "grid_key": "bad key", "pinned": true, "title": {"text": "  ", "set_at_ms": 1}}},
         "project_colours": {"vapor": {"slot": 12, "chosen_by": "auto", "first_seen_at_ms": 1, "last_active_at_ms": 1}}}
        """
        let marks = try SessionMarksFile.decode(Data(json.utf8))
        XCTAssertEqual(marks.sessions["a"]?.pinned, true)
        XCTAssertNil(marks.sessions["a"]?.gridKey)
        XCTAssertFalse(String(decoding: try SessionMarksFile.encode(marks), as: UTF8.self).contains("set_at_ms"))
        XCTAssertTrue(marks.projectColours.isEmpty)
    }
}

/// A small seeded generator, so a failing case replays.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class GridDensityTests: XCTestCase {
    func testColumnsFollowTheFixedCellSize() {
        XCTAssertEqual(GridDensity.standard.columns(width: 280), 1)
        XCTAssertEqual(GridDensity.standard.columns(width: 568), 2)
        XCTAssertEqual(GridDensity.standard.columns(width: 567), 1)
        XCTAssertEqual(GridDensity.compact.columns(width: 944), 4)
        XCTAssertEqual(GridDensity.standard.effective(width: 279), .list)
        XCTAssertEqual(GridDensity.large.effective(width: 300), .list)
        XCTAssertEqual(GridDensity.list.columns(width: 2000), 1)
        XCTAssertEqual(GridDensity.large.stepped(1), .large)
        XCTAssertEqual(GridDensity.standard.stepped(-1), .compact)
    }
}
