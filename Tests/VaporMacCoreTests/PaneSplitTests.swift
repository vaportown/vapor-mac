// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class PaneSplitTests: XCTestCase {
    private func width(_ chosen: Double?, automatic: Double = 600, window: Double = 1_200) -> Double {
        PaneSplit.gridWidth(chosen: chosen, automatic: automatic, window: window, minimumGrid: 296)
    }

    func testWithoutAChoiceTheAutomaticWidthIsUsed() {
        XCTAssertEqual(width(nil), 600)
        XCTAssertEqual(width(nil, automatic: 296), 296)
    }

    func testAChosenWidthIsKeptInsideBothMinimums() {
        XCTAssertEqual(width(500), 500)
        XCTAssertEqual(width(100), 296, "the grid keeps one column of cells")
        XCTAssertEqual(width(5_000), 1_200 - PaneSplit.minimumPanelWidth, "the panel keeps its minimum")
    }

    func testTheChoiceIsFittedAgainWhenTheWindowChanges() {
        // The stored width is the same; a smaller window shows less of it, a larger one all of it.
        XCTAssertEqual(width(700, window: 900), 900 - PaneSplit.minimumPanelWidth)
        XCTAssertEqual(width(700, window: 1_400), 700)
    }

    func testTheGridMinimumWinsInAWindowTooNarrowForBoth() {
        XCTAssertEqual(width(700, window: 560), 296)
        XCTAssertEqual(width(nil, automatic: 280, window: 560), 296)
    }
}
