import Foundation
import XCTest
@testable import VaporMacCore

final class SessionGridTests: XCTestCase {
    private func task(_ id: String, created: UInt64 = 100, updated: UInt64? = nil, project: String = "vapor",
                      state: TaskState = .working, host: String? = nil) -> TaskRecord {
        var record = TaskRecord(id: id, prompt: "", title: id, provider: .claude, cwd: "/w", project: project,
                                rexSession: "", state: state, headline: "", createdAtSecs: created,
                                updatedAtSecs: updated ?? created)
        record.hostId = host
        return record
    }

    // MARK: - Fractional keys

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

    // MARK: - Sections and order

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

    func testHostQualifiedIdsKeepTwoMacsApart() {
        let one = task("t1", host: "studio"), two = task("t1", host: "laptop")
        var marks = SessionMarks()
        marks.update(one, nowMs: 1) { $0.archivedAtMs = 1 }
        XCTAssertTrue(marks.isArchived(one))
        XCTAssertFalse(marks.isArchived(two))
        XCTAssertEqual(marks.sessions["studio:t1"]?.hostId, "studio")
    }

    func testAMarkWithNothingLeftIsDropped() {
        let t = task("a")
        var marks = SessionMarks()
        marks.update(t, nowMs: 1) { $0.archivedAtMs = 1 }
        marks.update(t, nowMs: 2) { $0.archivedAtMs = nil }
        XCTAssertTrue(marks.sessions.isEmpty)
    }

    // MARK: - Project colours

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

    // MARK: - The file

    func testMarksRoundTripThroughTheFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(SessionMarksFile.fileName)
        XCTAssertEqual(SessionMarksFile.load(from: url).1, .missing)

        var marks = SessionMarks()
        marks.update(task("a"), nowMs: 5) {
            $0.pinned = true
            $0.gridKey = "V"
            $0.title = PersonTitle(text: "Release hash", setAtMs: 5)
        }
        marks.projectColours["vapor"] = ProjectColour(slot: 3, firstSeenAtMs: 1, lastActiveAtMs: 2)
        try SessionMarksFile.save(marks, to: url)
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
        XCTAssertNil(marks.sessions["a"]?.title)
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
