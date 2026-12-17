// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class SpatialNavigationTests: XCTestCase {
    func testFollowsEachRenderedSectionAndRecoversThePreferredColumn() {
        let rows = [[1, 2, 3], [], [4], [5, 6], [7, 8, 9]]
        var id = 3
        var preferred: Int?
        for (direction, expected) in [(SpatialNavigation.Direction.down, 4), (.down, 6), (.down, 9),
                                      (.up, 6), (.up, 4), (.up, 3), (.up, 3), (.down, 4),
                                      (.down, 6), (.left, 5), (.down, 7), (.left, 7)] {
            let result = SpatialNavigation.move(rows: rows, current: id, direction: direction, preferredColumn: preferred)
            XCTAssertEqual(result?.id, expected)
            id = expected
            preferred = result?.preferredColumn
        }
    }

    func testEntryBoundariesAndReflow() {
        let rows = SpatialNavigation.rows([1, 2, 3, 4, 5], columns: 3)
        XCTAssertEqual(rows, [[1, 2, 3], [4, 5]])
        XCTAssertNil(SpatialNavigation.move(rows: [[], []], current: 3, direction: .down, preferredColumn: 1))
        XCTAssertEqual(SpatialNavigation.move(rows: rows, current: nil, direction: .down, preferredColumn: 2)?.id, 1)
        XCTAssertEqual(SpatialNavigation.move(rows: rows, current: 19, direction: .up, preferredColumn: nil)?.id, 5)
        XCTAssertEqual(SpatialNavigation.move(rows: rows, current: 3, direction: .right, preferredColumn: nil)?.id, 3)
        let narrow = SpatialNavigation.rows([1, 2, 3, 4, 5], columns: 0)
        XCTAssertEqual(SpatialNavigation.move(rows: narrow, current: 3, direction: .down, preferredColumn: nil)?.id, 4)
    }
}
