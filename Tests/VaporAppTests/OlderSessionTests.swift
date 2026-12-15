// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore
@testable import VaporApp

@MainActor final class OlderSessionTests: XCTestCase {
    private func task(_ index: Int, host: String? = "studio") -> TaskRecord {
        TaskRecord(id: "s\(index)", prompt: "Example", title: "Build", provider: .codex, cwd: "/work/app",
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
