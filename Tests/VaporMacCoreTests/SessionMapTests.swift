// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class SessionMapTests: XCTestCase {
    private func row(_ id: String, _ title: String, project: String = "studio", host: String? = nil) -> TaskRecord {
        TaskRecord(id: id, prompt: "OK", title: title, provider: .codex, cwd: "", project: project, rexSession: "",
                   state: .working, headline: "Reading files", createdAtSecs: 10, updatedAtSecs: 20, hostId: host)
    }

    // spec[verify session.grid.semantic] spec[verify session.grid.fallback]
    func testTitlesGroupWithinAProjectAndInputsStayBoundToTheirHost() {
        let a = row("1", "Compare invoice totals", host: "east")
        let b = row("1", "Render the waveform", host: "west")
        let c = row("2", "Print an invoice")
        let d = row("3", "", project: "library")
        let e = row("4", "Zoom into waveform")
        let items = [a, b, d, c, e]
        let map = SessionMap(order: SessionMap.localOrder(items))
        XCTAssertEqual(map.applying(to: items), [a, c, b, e, d])
        XCTAssertEqual(map.applying(to: [b, d, c]), [c, b, d])
        let sparse = SessionMap(order: [c.hostIdentity, c.hostIdentity, a.hostIdentity, "missing", b.hostIdentity])
        XCTAssertEqual(sparse.applying(to: [b, d, a, c]), [c, d, a, b])
        XCTAssertEqual(SessionMap.localOrder([]), [])
        XCTAssertEqual(SessionMap.localOrder([a, b]), [a.hostIdentity, b.hostIdentity])
    }

    // spec[verify session.grid.semantic] spec[verify session.grid.identity]
    func testNeighborAcrossProjectsAndAMissingVectorKeepsItsPlace() throws {
        let items = [row("a", "Train"), row("b", "Apple"), row("c", "No title"), row("d", "Rail", project: "metro")]
        func unit(_ dimension: Int) -> [Float] {
            var values = [Float](repeating: 0, count: 256)
            values[dimension] = 1
            return values
        }
        let ids = items.map(\.hostIdentity)
        let vectors = ["a": unit(0), "b": unit(1), "d": unit(0)]
        let map = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: vectors))
        XCTAssertEqual(map.applying(to: items).map(\.id), ["a", "d", "c", "b"])
        XCTAssertEqual(try SessionMap.semanticOrder(ids, vectors: vectors), map)
        XCTAssertNil(try SessionMap.semanticOrder(ids, vectors: ["a": unit(0), "b": unit(1), "c": [.nan]]))
        XCTAssertNil(try SessionMap.semanticOrder(Array(repeating: "a", count: 161), vectors: vectors))
    }

    // spec[verify session.grid.embeddings] spec[verify session.grid.avatar] spec[verify session.grid.private]
    func testTopicsAndOrderFollowTheVectorsAcrossProjectsAndFallbackSlots() throws {
        let items = [row("a", "One"), row("b", "Two"), row("c", "Three"), row("d", "Four", project: "metro"),
                     row("e", "Five"), row("f", "Six")]
        let ids = items.map(\.hostIdentity)
        func direction(_ x: Float, _ y: Float) -> [Float] { [x, y] + [Float](repeating: 0, count: 254) }
        let vectors = ["a": direction(1, 0), "b": direction(0, 9), "c": direction(0, 0),
                       "d": direction(2, 0.1), "e": direction(-0.1, 1), "f": direction(.nan, 0)]
        let map = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: vectors))
        let frozen = map.projected(onto: items)
        XCTAssertEqual(frozen.applying(to: items).map(\.id), ["a", "d", "c", "b", "e", "f"])
        XCTAssertEqual(frozen.embeddingCount, 4)
        XCTAssertEqual(frozen.topicCount, 2)
        XCTAssertNil(frozen.topic(for: "c"))
        XCTAssertNil(frozen.topic(for: "f"))
        XCTAssertEqual(frozen.topic(for: "a"), frozen.topic(for: "d"))
        XCTAssertEqual(frozen.topic(for: "b"), frozen.topic(for: "e"))
        XCTAssertNotEqual(frozen.topic(for: "a"), frozen.topic(for: "b"))
        let reversed = try XCTUnwrap(SessionMap.semanticOrder(ids.reversed(), vectors: vectors))
        XCTAssertEqual(ids.map(frozen.topic), ids.map(reversed.topic))
        XCTAssertEqual(frozen.applying(to: [items[1], items[2], items[3]]).map(\.id), ["d", "c", "b"])
        XCTAssertEqual(frozen.projected(onto: Array(items.prefix(2))).embeddingCount, 2)
        XCTAssertNil(SessionMap.latest(items).topic(for: "a"))
        XCTAssertNil(try SessionMap.semanticOrder(["a", "a", "b"], vectors: vectors))
    }

    func testOneSubjectAndMoreSubjectsThanThePalette() throws {
        let ids = (0..<18).map(String.init)
        var vectors: [String: [Float]] = [:]
        for (index, id) in ids.enumerated() {
            var vector = [Float](repeating: 0, count: 256)
            vector[index / 2] = 1
            vectors[id] = vector
        }
        let map = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: vectors))
        XCTAssertEqual(map.topicCount, SessionMap.topicLimit)
        for index in stride(from: 0, to: ids.count, by: 2) {
            XCTAssertEqual(map.topic(for: ids[index]), map.topic(for: ids[index + 1]))
        }
        let identical = vectors.mapValues { _ in [Float](repeating: 1, count: 256) }
        let one = try XCTUnwrap(SessionMap.semanticOrder(ids, vectors: identical))
        XCTAssertEqual(one.topicCount, 1)
        XCTAssertEqual(one.applying(to: ids.map { row($0, "A") }).map(\.id), ids)
    }

    func testSharedDocumentContextDoesNotCollapseSmallSetsIntoOneColour() throws {
        let ids = ["a", "b", "c", "d"]
        var vectors: [String: [Float]] = [:]
        for (i, id) in ids.enumerated() {
            var vector = [Float](repeating: 0, count: 256)
            vector[0] = 0.87
            vector[i + 1] = 0.49
            vectors[id] = vector
        }
        XCTAssertEqual(try SessionMap.semanticOrder(ids, vectors: vectors)?.topicCount, 4)
    }

    // spec[verify session.grid.semantic] spec[verify session.grid.zoom]
    func testFitHonorsMinimumsAndZoomCanBeReversed() {
        func size(_ count: Int, _ width: Double = 1156, _ height: Double = 560) -> GridDensity {
            .fitting(count: count, width: width, height: height)
        }
        XCTAssertEqual(size(1), .large)
        XCTAssertEqual(size(4), .standard)
        XCTAssertEqual(size(12), .standard)
        XCTAssertEqual(size(16), .standard)
        XCTAssertEqual(size(17), .compact)
        XCTAssertEqual(size(12, 640), .compact)
        XCTAssertEqual(size(32), .tile)
        XCTAssertEqual(size(75), .overview)
        XCTAssertEqual(size(2_000), .overview)
        XCTAssertEqual(size(75, 279), .list)
        XCTAssertEqual(GridDensity.overview.columns(width: 1156), 12)
        XCTAssertEqual(GridDensity.overview.columns(width: 366), 4)
        XCTAssertEqual(GridDensity.overview.fittedColumns(count: 75, width: 1156, height: 590), 10)
        XCTAssertEqual(GridDensity.overview.fittedColumns(count: 158, width: 1156, height: 590), 12)
        XCTAssertEqual(GridDensity.overview.stepped(-1), .overview)
        XCTAssertEqual(GridDensity.list.stepped(-1, narrow: true), .tile)
        XCTAssertEqual(GridDensity.tile.stepped(1, narrow: true), .list)
        XCTAssertEqual(GridDensity.tile.stepped(-1, narrow: true), .overview)
        XCTAssertEqual(GridDensity.list.stepped(-1, archived: true), .list)
        XCTAssertEqual(GridDensity.tile.columns(width: 1156), 10)
        XCTAssertEqual(GridDensity.tile.columns(width: 366), 3)
        XCTAssertEqual(GridDensity.tile.fittedColumns(count: 32, width: 1156, height: 590), 7)
        XCTAssertEqual(GridDensity.tile.fittedColumns(count: 75, width: 1156, height: 590), 10)
        let steps = GridDensity.allCases.filter { $0 != .list }
        for (small, large) in zip(steps, steps.dropFirst()) {
            XCTAssertEqual(small.stepped(1), large)
            XCTAssertEqual(large.stepped(-1), small)
        }
    }

    // spec[verify session.grid.pin] spec[verify session.grid.semantic]
    func testReturningAPinCannotSaveTheComputedOrderOfUnplacedRows() throws {
        let pin = row("p", "Pin")
        var marks = SessionMarks()
        marks.update(pin, nowMs: 5) { $0.pinned = true }
        let layout = SessionGrid.arrange(open: [pin, row("a", "One"), row("b", "Two")], ended: [], marks: marks, archived: false)
        let update = try XCTUnwrap(SessionGrid.unpin("p", layout: layout, marks: marks))
        XCTAssertEqual(Array(update.keys.keys), ["p"])
        XCTAssertEqual(update.pinned, false)
    }
}
