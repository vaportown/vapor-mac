// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import XCTest
@testable import VaporMacCore
@testable import VaporApp

@MainActor final class OlderSessionTests: XCTestCase {
    private func task(_ index: Int, host: String? = "studio", id: String? = nil) -> TaskRecord {
        TaskRecord(id: id ?? "s\(index)", prompt: "Example", title: "Build", provider: .codex, cwd: "/work/app",
                   project: "app", rexSession: "", state: .exited, headline: "", createdAtSecs: 1,
                   updatedAtSecs: UInt64(index), hostId: host)
    }

    private func device(_ id: String, online: Bool = true) -> HostSummary {
        HostSummary(hostId: id, name: id, online: online, lastSeenSecs: 0, projectCount: 0, activeTasks: 0)
    }

    private func targets(_ state: PoolState? = nil, generation: UInt64 = 1, archived: Bool = true,
                         current: Bool = true, query: String = "", local: Bool = false) -> [OlderSessionSource] {
        let mode: RelayConnectionMode = local ? .local(.defaultLocal)
            : .cloudRelay(baseURL: URL(string: "https://relay.invalid")!, token: "fixture")
        let snapshot = state ?? PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [device("studio")])
        return OlderSessionSource.targets(client: VaporClient(mode: mode), state: snapshot, generation: generation,
                                          archived: archived, current: current, filter: query)
    }

    // spec[verify session.archive.list] spec[verify session.grid.layout]
    func testArchiveLinesCoverTheClipAboveInsideAndBelowAPreview() {
        let step: CGFloat = 108
        let gap = CGFloat(GridDensity.gap)
        let top: CGFloat = 361
        let count = 1_000
        let height = CGFloat(count) * step - gap
        for detail in [nil, 0, 42, count - 1] as [Int?] {
            let extra: CGFloat = detail == nil ? 0 : 843
            let frame = CGRect(x: 0, y: top, width: 480, height: height + extra)
            let section = OlderSessionBand.Section(frame: frame, count: count, step: step, detail: detail)
            let line = detail ?? 0
            let edge = top + CGFloat(line + 1) * step - gap
            for y in [0, top, edge - 265, edge - 1, edge, edge + 300, edge + extra, frame.maxY - 77, frame.maxY] {
                let clip = CGRect(x: 0, y: y, width: 480, height: 265)
                let range = section.range(for: clip)
                XCTAssertLessThanOrEqual(range.count, 8)
                XCTAssertGreaterThanOrEqual(range.lowerBound, 0)
                XCTAssertLessThanOrEqual(range.upperBound, count)
                for index in 0..<count {
                    let offset = CGFloat(index) * step + (index > line ? extra : 0)
                    let row = CGRect(x: 0, y: top + offset, width: 480, height: step - gap)
                    if !row.intersection(clip).isEmpty {
                        XCTAssertTrue(range.contains(index), "Missing line \(index) for clip at \(y)")
                    }
                }
            }
        }
    }

    func testShortArchivesStayMountedAndLongArchivesKeepBothEdgesReachable() {
        let clip = CGRect(x: 0, y: 0, width: 480, height: 450)
        let short = OlderSessionBand.Section(frame: CGRect(x: 0, y: 0, width: 480, height: 1_692),
                                             count: 17, step: 100, detail: nil)
        XCTAssertEqual(short.range(for: clip), 0..<17)
        XCTAssertEqual(short.range(for: clip.offsetBy(dx: 0, dy: 1_242)), 0..<17)
        let long = OlderSessionBand.Section(frame: CGRect(x: 0, y: 0, width: 480, height: 1_792),
                                            count: 18, step: 100, detail: nil)
        XCTAssertEqual(long.range(for: clip), 0..<8)
        XCTAssertEqual(long.range(for: clip.offsetBy(dx: 0, dy: 1_342)), 10..<18)
    }

    func testHistoryKeepsThePressedLinesUntilReleaseAndExposesAllLinesForNavigation() {
        let history = OlderSessionBand()
        @MainActor final class Keyboard { var enabled = false }
        let keyboard = Keyboard()
        let window = SessionRenderWindow(keyboardNavigation: { keyboard.enabled })
        let first = CGRect(x: 0, y: 0, width: 480, height: 300)
        let frame = CGRect(x: 0, y: 0, width: 480, height: 10_000)
        window.updateGrid(frames: [:], clip: first)
        window.attach(history, section: .init(frame: frame, count: 100, step: 100, detail: nil))
        func lines() -> [Int] {
            if let groups = history.documentGroups(count: 100, accessible: false) { return groups.flatMap { $0 } }
            return history.lines(count: 100, detail: 40)
        }
        let start = lines()
        XCTAssertEqual(start.first, 0)
        XCTAssertEqual(start.last, 40)
        let end = first.offsetBy(dx: 0, dy: 9_700)
        history.update(clip: end, keyboard: false, pressed: true)
        XCTAssertEqual(lines().first, 0)
        XCTAssertEqual(lines().last, 99)
        XCTAssertTrue(lines().contains(40))
        history.update(clip: first.offsetBy(dx: 0, dy: 6_000), keyboard: false, pressed: true)
        XCTAssertEqual(lines().first, 0)
        XCTAssertFalse(lines().contains(99))
        window.updateGrid(frames: [:], clip: end)
        window.finishDrag()
        XCTAssertEqual(lines().first, 40)
        XCTAssertEqual(lines().last, 99)
        XCTAssertEqual(history.documentGroups(count: 100, accessible: true)?.flatMap { $0 }, Array(0..<100))
        keyboard.enabled = true
        window.updateGrid(frames: [:], clip: end)
        XCTAssertEqual(lines(), Array(0..<100))
        keyboard.enabled = false
        window.updateGrid(frames: [:], clip: first)
        window.finishDrag()
        XCTAssertEqual(lines(), start)
        window.detach(history)
        window.updateGrid(frames: [:], clip: end)
        XCTAssertEqual(lines(), start)
    }

    // spec[verify session.archive.list] spec[verify session.grid.layout]
    func testHistoryReusesPositionsAcrossJumpsAndAnOverlappingAppend() {
        let band = OlderSessionBand()
        let layout = OlderSessionBand.Layout(columns: 3, hidden: [])
        func move(_ top: CGFloat, count: Int) -> [OlderSessionBand.Line] {
            let frame = CGRect(x: 0, y: 0, width: 480, height: CGFloat(count * 100 - 8))
            band.section = .init(frame: frame, count: count, step: 100, detail: nil)
            band.update(clip: CGRect(x: 0, y: top, width: 480, height: 300), keyboard: false, pressed: false)
            let rows = band.positions(count: count, detail: nil, layout: layout)
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
            XCTAssertTrue(rows.allSatisfy(\.reuse))
            return rows
        }

        let first = move(0, count: 31)
        let end = move(2_792, count: 31)
        let appended = move(3_092, count: 34)
        XCTAssertEqual(first.map(\.index), Array(0..<6))
        XCTAssertEqual(end.map(\.index), Array(25..<31))
        XCTAssertEqual(appended.map(\.index), Array(28..<34))
        XCTAssertEqual(Set(first.map(\.id)), Set(end.map(\.id)))
        XCTAssertEqual(Set(end.map(\.id)), Set(appended.map(\.id)))
        XCTAssertEqual(end.suffix(3).map(\.id), appended.prefix(3).map(\.id))

        // A session moving into the tracked list or changing the number of
        // columns must not redirect a press to a new record in that position.
        for changed in [OlderSessionBand.Layout(columns: 2, hidden: []), .init(columns: 3, hidden: ["tracked"])] {
            let shifted = band.positions(count: 34, detail: nil, layout: changed)
            XCTAssertTrue(Set(shifted.map(\.id)).isDisjoint(with: appended.map(\.id)))
        }
    }

    func testHistoryKeepsAPreviewAndPressedButtonsInTheirOwnPositions() {
        let band = OlderSessionBand()
        band.section = .init(frame: CGRect(x: 0, y: 0, width: 480, height: 10_192), count: 100, step: 100, detail: 2)
        let first = CGRect(x: 0, y: 0, width: 480, height: 300)
        let end = first.offsetBy(dx: 0, dy: 9_892)
        func positions() -> [OlderSessionBand.Line] {
            let rows = band.positions(count: 100, detail: 2, layout: .init(columns: 3, hidden: []))
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
            return rows
        }

        band.update(clip: first, keyboard: false, pressed: false)
        let start = positions()
        band.update(clip: end, keyboard: false, pressed: true)
        let held = positions()
        XCTAssertEqual(held.map(\.index), Array(0..<6) + Array(94..<100))
        XCTAssertEqual(held.prefix(6).map(\.id), start.map(\.id))
        XCTAssertTrue(held.suffix(6).allSatisfy { !$0.reuse })

        band.update(clip: end, keyboard: false, pressed: false)
        let released = positions()
        XCTAssertEqual(released.map(\.index), [2] + Array(94..<100))
        XCTAssertEqual(released.first?.id, start[2].id)
        XCTAssertEqual(released.first { $0.index == 98 }?.id, .row(98))

        let all = Array(0..<100)
        XCTAssertEqual(band.documentGroups(count: 100, accessible: true)?.flatMap { $0 }, all)
        band.update(clip: end, keyboard: true, pressed: false)
        XCTAssertEqual(band.documentGroups(count: 100, accessible: false)?.flatMap { $0 }, all)
        band.update(clip: first, keyboard: false, pressed: false)
        XCTAssertNil(band.documentGroups(count: 100, accessible: false))
        XCTAssertEqual(positions().map(\.id), start.map(\.id))
    }

    func testHistoryUsesDocumentOrderOnTheFirstKeyboardFrame() {
        let band = OlderSessionBand()
        let layout = OlderSessionBand.Layout(columns: 3, hidden: [])
        func groups() -> [Range<Int>]? {
            band.documentGroups(count: 100, accessible: false, initialKeyboard: true)
        }
        XCTAssertEqual(groups()?.flatMap { $0 }, Array(0..<100))
        let clip = CGRect(x: 0, y: 0, width: 480, height: 300)
        band.section = .init(frame: CGRect(x: 0, y: 0, width: 480, height: 9_992), count: 100, step: 100, detail: nil)
        band.update(clip: clip, keyboard: true, pressed: false)
        XCTAssertEqual(groups()?.flatMap { $0 }, Array(0..<100))
        band.update(clip: clip, keyboard: false, pressed: false)
        XCTAssertNil(groups())
        XCTAssertEqual(band.positions(count: 100, detail: nil, layout: layout).map(\.id),
                       (0..<6).map { .position($0, layout) })
    }

    // spec[verify session.archive.list] spec[verify session.grid.layout]
    func testDocumentGroupsKeepEveryLineInOrderAsTheLastGroupFills() throws {
        let band = OlderSessionBand()
        var previous: [Range<Int>] = []
        for count in [0, 1, 15, 16, 17, 31, 32, 33, 667, 675] {
            let groups = try XCTUnwrap(band.documentGroups(count: count, accessible: true))
            XCTAssertEqual(groups.flatMap { $0 }, Array(0..<count))
            XCTAssertTrue(groups.allSatisfy { !$0.isEmpty && $0.count <= 16 })
            XCTAssertEqual(Array(groups.prefix(previous.count)).map(\.lowerBound), previous.map(\.lowerBound))
            XCTAssertTrue(groups.starts(with: previous.dropLast()))
            XCTAssertNil(band.documentGroups(count: count, accessible: false))
            previous = groups
        }
    }

    func testHistoryReleasesTheOldPositionsAfterResizingDuringAPress() {
        let band = OlderSessionBand()
        band.section = .init(frame: CGRect(x: 0, y: 0, width: 480, height: 9_992), count: 100, step: 100, detail: nil)
        let short = CGRect(x: 0, y: 1_100, width: 480, height: 300)
        let tall = CGRect(x: 0, y: 1_100, width: 480, height: 500)
        func positions() -> [OlderSessionBand.Line] {
            band.positions(count: 100, detail: nil, layout: .init(columns: 3, hidden: []))
        }
        band.update(clip: short, keyboard: false, pressed: false)
        band.update(clip: tall, keyboard: false, pressed: true)
        nonisolated(unsafe) var changes = 0
        let held = withObservationTracking { positions() } onChange: { changes += 1 }
        XCTAssertEqual(held.map(\.index), Array(10..<18))
        XCTAssertEqual(held.filter(\.reuse).count, 6)
        band.update(clip: tall, keyboard: false, pressed: false)
        XCTAssertEqual(changes, 1)
        let released = withObservationTracking { positions() } onChange: { changes += 1 }
        XCTAssertEqual(released.map(\.index), held.map(\.index))
        XCTAssertTrue(released.allSatisfy(\.reuse))
        band.update(clip: tall, keyboard: false, pressed: false)
        XCTAssertEqual(changes, 1)
        band.update(clip: tall.offsetBy(dx: 0, dy: 4_000), keyboard: false, pressed: true)
        XCTAssertEqual(positions().prefix(8).map(\.id), released.map(\.id))
    }

    func testOlderPreviewUsesTheCurrentPageAndExactIdentityAfterAppendingOrSearching() {
        func row(_ id: String) -> SessionHistoryRow {
            SessionHistoryRow(task(1, id: id))
        }
        let first = row("Café"), second = row("Cafe\u{301}")
        var browser = SessionHistoryBrowser(hostID: "studio")
        browser.complete(.success(.init(tasks: [first], nextCursor: .init(updatedAtSecs: "1", id: first.id))),
                         revision: browser.revision)
        browser.togglePreview(first.identityKey)
        XCTAssertEqual(browser.displayed?.identityKey, first.identityKey)
        browser.requestOlder()
        browser.complete(.success(.init(tasks: [second])), revision: browser.revision)
        XCTAssertEqual(browser.displayed?.identityKey, first.identityKey)
        browser.togglePreview(second.identityKey)
        XCTAssertEqual(browser.displayed?.identityKey, second.identityKey)
        browser.togglePreview(second.identityKey)
        XCTAssertNil(browser.displayed)
        browser.search()
        browser.complete(.success(.init(tasks: [first])), revision: browser.revision)
        browser.togglePreview(second.identityKey)
        XCTAssertNil(browser.displayed)
    }

    // spec[verify session.archive.list] spec[verify session.grid.layout]
    func testOlderSessionsStayReadableAfterTrackingLimit() async throws {
        let rows = (1...102).map { task($0) }
        var marks = SessionMarks()
        marks.update(rows[0], nowMs: 1) { $0.archivedAtMs = 1 }
        marks.update(rows[101], nowMs: 2) { $0.archivedAtMs = 2 }
        let recent = PoolReducer.sortAndCapTasks(rows)
        XCTAssertEqual(recent.count, 100)
        let cards = SessionGrid.arrange(open: [], ended: recent, marks: marks, archived: true)
        XCTAssertEqual(cards.archived.map(\.id), ["s102"])
        let source = try XCTUnwrap(targets().first)
        let hidden = source.excluded(tasks: recent, missions: [])
        var reads = 0
        let page = try await source.page(before: nil, current: { true }, excluding: { hidden }) { host, query, cursor in
            XCTAssertEqual(host, "studio")
            XCTAssertTrue(query.isEmpty)
            let end = cursor.flatMap { Int($0.updatedAtSecs) } ?? rows.count
            let start = max(0, end - 25)
            reads += 1
            return SessionHistoryPage(tasks: rows[start..<end].reversed().map(SessionHistoryRow.init),
                                      nextCursor: start > 0 ? .init(updatedAtSecs: "\(start)", id: "s\(start)") : nil,
                                      previewIds: start == 0 ? ["s2"] : [])
        }
        XCTAssertEqual(reads, 5)
        XCTAssertEqual(page.tasks.map(\.id), ["s2", "s1"])
        XCTAssertEqual(page.previewIds, ["s2"])
        let archived = source.archivedIDs(marks)
        XCTAssertEqual(page.tasks.filter { archived.contains($0.identityKey) }.map(\.id), ["s1"])
    }

    func testOnlyCurrentArchiveReadersCanRequestTheirMac() throws {
        XCTAssertTrue(targets(archived: false).isEmpty)
        XCTAssertTrue(targets(current: false).isEmpty)
        var state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [device("a"), device("b")])
        XCTAssertEqual(targets(state).map(\.host), ["a", "b"])
        XCTAssertTrue(targets(state, local: true).isEmpty)
        state.selectedHostId = "a"
        let a = try XCTUnwrap(targets(state).first)
        XCTAssertEqual(a.host, "a")
        state.selectedHostId = "b"
        XCTAssertNotEqual(targets(state).first?.id, a.id)
        state.hosts = [device("a"), device("b", online: false)]
        XCTAssertTrue(targets(state).isEmpty)
        state.hosts = [device("b"), device("b")]
        XCTAssertTrue(targets(state).isEmpty)
        state.hosts = [device("b")]
        state.subscriptionRequired = true
        XCTAssertTrue(targets(state).isEmpty)
        state.subscriptionRequired = false
        state.connection = .connected(hasInitialSnapshot: false)
        XCTAssertTrue(targets(state).isEmpty)
    }

    func testDeviceSwitchDiscardsTheInFlightPageAndStopsFurtherScans() async throws {
        let source = try XCTUnwrap(targets().first)
        let replaced = try XCTUnwrap(targets(generation: 2).first)
        XCTAssertNotEqual(source.id, replaced.id)
        var live = source.id
        var reads = 0
        do {
            _ = try await source.page(before: nil, current: { live == source.id }, excluding: { [] }) { _, _, _ in
                reads += 1
                live = replaced.id
                return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "1", id: "s1"))
            }
            XCTFail("A late history read crossed a connection switch")
        } catch is CancellationError {}
        XCTAssertEqual(reads, 1)
        do {
            _ = try await source.page(before: nil, current: { false }, excluding: { [] }) { _, _, _ in
                XCTFail("Retired reader")
                return SessionHistoryPage(tasks: [])
            }
            XCTFail("Retired reader")
        } catch is CancellationError {}
    }

    func testSparseSearchStopsWithACursorAndOversizeQueriesDoNotLeaveTheDevice() async throws {
        let source = try XCTUnwrap(targets(query: "  notes \n").first)
        var reads = 0
        let page = try await source.page(before: nil, current: { true }, excluding: { [] }) { _, query, _ in
            XCTAssertEqual(query, "notes")
            reads += 1
            return SessionHistoryPage(tasks: [], nextCursor: .init(updatedAtSecs: "\(10 - reads)", id: "s"))
        }
        XCTAssertEqual(reads, 5)
        XCTAssertEqual(page.nextCursor?.updatedAtSecs, "5")
        let huge = try XCTUnwrap(targets(query: String(repeating: "界", count: 86)).first)
        do {
            _ = try await huge.page(before: nil, current: { true }, excluding: { [] }) { _, _, _ in
                XCTFail("Oversize search")
                return SessionHistoryPage(tasks: [])
            }
            XCTFail("Oversize search")
        } catch VaporClientError.invalidURL {}
    }

    func testTrackedIDsAndMarksStayOnTheirOwnMacAcrossUpdates() throws {
        let source = try XCTUnwrap(targets().first)
        let missions = try missionPage("studio", ids: ["s4"], running: true).missions
            + missionPage("other", ids: ["s5"], running: true).missions
        let page = SessionHistoryPage(tasks: (1...5).map { SessionHistoryRow(task($0)) })
        let hidden = source.excluded(tasks: [task(2), task(1, host: "other")], missions: missions)
        XCTAssertEqual(source.visible(page, excluding: hidden).map(\.id), ["s1", "s3", "s5"])
        let newer = source.excluded(tasks: [task(1), task(2), task(3)], missions: missions)
        XCTAssertEqual(source.visible(page, excluding: newer).map(\.id), ["s5"])

        var marks = SessionMarks()
        marks.update(task(1, host: "other"), nowMs: 1) { $0.archivedAtMs = 1 }
        marks.update(task(2, host: nil), nowMs: 2) { $0.archivedAtMs = 2 }
        marks.update(task(3), nowMs: 3) { $0.archivedAtMs = 3 }
        XCTAssertEqual(source.archivedIDs(marks), ["s3"])
        marks.localHostId = "studio"
        XCTAssertEqual(source.archivedIDs(marks), ["s2", "s3"])
        let direct = try XCTUnwrap(targets(local: true).first)
        XCTAssertEqual(direct.excluded(tasks: [task(1, host: nil), task(2, host: "other")], missions: []), ["s1"])
        XCTAssertNotEqual(source.id, direct.id)
    }

    func testHostAndFilterUseExactUTF8() throws {
        let a = "é"
        let b = "e\u{301}"
        let state = PoolState(connection: .connected(hasInitialSnapshot: true), hosts: [device(a), device(b)])
        XCTAssertEqual(Set(targets(state).map(\.id)).count, 2)
        XCTAssertNotEqual(targets(query: a).first?.id, targets(query: b).first?.id)
        let source = try XCTUnwrap(targets(state).first)
        XCTAssertTrue(source.excluded(tasks: [task(1, host: b)], missions: []).isEmpty)
        var marks = SessionMarks()
        marks.update(task(1, host: b), nowMs: 99) { $0.archivedAtMs = 99 }
        XCTAssertTrue(source.archivedIDs(marks).isEmpty)
    }

    func testReadFailureStopsBeforeAnotherPage() async throws {
        let source = try XCTUnwrap(targets().first)
        var reads = 0
        do {
            _ = try await source.page(before: nil, current: { true }, excluding: { [] }) { _, _, _ in
                reads += 1
                throw VaporClientError.unauthorized
            }
            XCTFail("A denial must leave no response")
        } catch VaporClientError.unauthorized {}
        XCTAssertEqual(reads, 1)
    }
}
