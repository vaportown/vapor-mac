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

    // spec[verify session.grid.semantic]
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
        XCTAssertEqual(size(75), .tile)
        XCTAssertEqual(size(2_000), .tile)
        XCTAssertEqual(size(75, 279), .list)
        XCTAssertEqual(GridDensity.tile.columns(width: 1156), 10)
        XCTAssertEqual(GridDensity.tile.columns(width: 366), 3)
        XCTAssertEqual(GridDensity.tile.fittedColumns(count: 32, width: 1156, height: 590), 7)
        XCTAssertEqual(GridDensity.tile.fittedColumns(count: 75, width: 1156, height: 590), 10)
        for (small, large) in zip(GridDensity.allCases, GridDensity.allCases.dropFirst()) {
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
