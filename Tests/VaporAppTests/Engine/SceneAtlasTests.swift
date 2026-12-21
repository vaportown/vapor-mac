// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporApp

final class SceneAtlasTests: XCTestCase {
    private typealias Page = SceneAtlas<Int>

    func testEnabledAndTextChangesRepaintOnlyTheAffectedCell() throws {
        var page = Page()
        let items = [line(1), line(2), line(3)]
        let original = try XCTUnwrap(page.plan(items))
        let changed = try XCTUnwrap(page.plan(items, repaint: [2, 99]))
        XCTAssertEqual(changed.cells, original.cells)
        XCTAssertEqual(changed.uploads, [2])
        XCTAssertEqual(page.plan(items)?.uploads, [])
    }

    func testCoverageBandsMatchExactIntersectionAtEdgesAndDuringScroll() {
        var coverage = SceneCoverage()
        var areas: [CGRect] = []
        for i in 0..<160 {
            let x = CGFloat(i % 13 * 22)
            let y = CGFloat(i * 11 - 170)
            let area = CGRect(x: x, y: y, width: 68, height: CGFloat(13 + i % 31))
            for dx: CGFloat in [-68, -20, 0, 67.5, 68] {
                let probe = area.offsetBy(dx: dx, dy: -8.5)
                XCTAssertEqual(coverage.intersects(probe), areas.contains { !$0.intersection(probe).isEmpty })
            }
            coverage.cover(area)
            areas.append(area)
        }
        var edge = SceneCoverage()
        edge.cover(CGRect(x: 0, y: 0, width: 50, height: 48))
        XCTAssertFalse(edge.intersects(CGRect(x: 0, y: 48, width: 80, height: 48)))
        XCTAssertTrue(edge.intersects(CGRect(x: 0, y: 47.5, width: 80, height: 48)))
    }

    private func line(_ id: Int, width: Int = 246, height: Int = 26) -> Page.Item {
        Page.Item(key: id, extent: .init(width: width, height: height))
    }

    func testAThousandWheelStepsReusePixelsAndReleaseEveryDepartingLine() throws {
        var page = Page()
        var uploads = 0
        for top in 0...1000 {
            let rows = (top..<(top + 24)).map { line($0) }
            let frame = try XCTUnwrap(page.plan(rows))
            uploads += frame.uploads.count
            XCTAssertEqual(frame.cells.count, 24)
            XCTAssertEqual(frame.sheet, .init(width: 1024, height: 256))
            if top > 0 {
                XCTAssertEqual(frame.uploads, [top + 23])
                XCTAssertNil(frame.cells[top - 1])
            }
            let reverse = try XCTUnwrap(page.plan(Array(rows.reversed())))
            XCTAssertEqual(frame.cells, reverse.cells)
            XCTAssertTrue(reverse.uploads.isEmpty)
        }
        XCTAssertEqual(uploads, 1024)
        XCTAssertEqual(page.plan([])?.cells.count, 0)
    }

    func testResizeRepackAndOverflowCannotChangeAnEarlierFrame() throws {
        var page = Page()
        let kept = try XCTUnwrap(page.plan([line(1), line(2), line(3)]))
        let large = try XCTUnwrap(page.plan([line(3), line(4, width: 3091, height: 44)]))
        XCTAssertEqual(Set(large.uploads), [3, 4])
        XCTAssertEqual(large.sheet.width, 4096)
        XCTAssertEqual(kept.cells.count, 3)
        XCTAssertNil(page.plan([line(5, width: 4096, height: 2048)]))
        XCTAssertNil(page.plan([line(6, width: .max)]))
        XCTAssertNil(page.plan([line(7, height: -1)]))
        XCTAssertNil(page.plan([line(1), line(1)]))
        XCTAssertNil(page.plan([line(3, width: 32), line(3)]))
        XCTAssertEqual(page.cells, large.cells)
        XCTAssertEqual(page.sheet, large.sheet)
        let resized = try XCTUnwrap(page.plan([line(3, width: 32), line(4, width: 3091, height: 44)]))
        XCTAssertEqual(resized.uploads, [3])
        XCTAssertEqual(resized.cells[3]?.extent.width, 32)
        XCTAssertEqual(resized.cells[4], large.cells[4])
        XCTAssertEqual(large.cells[3]?.extent.width, 246)
    }

    func testFragmentationNeverMakesLabelsOverlap() throws {
        var page = Page()
        for top in 0..<121 {
            let rows = (top..<(top + 42)).map { id in
                line(id, width: (id * 193) % 503 + 1, height: (id * 7) % 37 + 1)
            }
            let frame = try XCTUnwrap(page.plan(rows))
            XCTAssertEqual(frame.cells.count, rows.count)
            let limit = CGRect(x: 0, y: 0, width: frame.sheet.width, height: frame.sheet.height)
            var boxes: [CGRect] = []
            for item in rows {
                let cell = try XCTUnwrap(frame.cells[item.key])
                XCTAssertEqual(cell.extent, item.extent)
                let box = CGRect(x: cell.x, y: cell.y, width: cell.extent.width, height: cell.extent.height)
                XCTAssertTrue(limit.contains(box))
                XCTAssertFalse(boxes.contains { !$0.intersection(box).isEmpty })
                boxes.append(box)
            }
        }
    }

    func testClippingUsesTheCorrespondingTexelAndNeverSamplesItsNeighbor() throws {
        XCTAssertEqual(MemoryLayout<SceneTile>.stride, 32)
        for ratio in [CGFloat(1), 2, 3] {
            let mask = CGRect(x: 0, y: 4, width: 64, height: 15)
            let line = CGRect(x: -32, y: 0, width: 128, height: 23)
            let tile = try XCTUnwrap(SceneTile(frame: line, clip: mask, scale: ratio,
                x: 41, y: 58, width: Int(128 * ratio), height: Int(23 * ratio),
                viewport: CGSize(width: 200, height: 100), sheet: CGSize(width: 1024, height: 256)))
            let n = Float(ratio)
            XCTAssertEqual(tile.position, SIMD4(0, 4*n, 64*n, 19*n))
            XCTAssertEqual(tile.source, SIMD4(41 + 32*n, 58 + 4*n, 41 + 96*n, 58 + 19*n))
        }
        for cut in [CGRect.zero, CGRect(x: 23, y: 0, width: 12, height: 14), .null] {
            XCTAssertNil(SceneTile(frame: CGRect(x: 0, y: 0, width: 12, height: 14), clip: cut, scale: 1,
                x: 0, y: 0, width: 12, height: 14, viewport: CGSize(width: 200, height: 100),
                sheet: CGSize(width: 1024, height: 256)))
        }
    }
}
