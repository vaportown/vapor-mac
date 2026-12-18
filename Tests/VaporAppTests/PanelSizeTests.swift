// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class PanelSizeTests: XCTestCase {
    // spec[verify field.panel.height] spec[verify ui.panel.resizable]
    func testHeightIsRestoredAfterShrinkingAndNeverCrossesSubjects() throws {
        let suite = "vapor-panel-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func height(_ kind: FieldSubject.Kind = .session, host: String? = "laptop", id: String = "coffee",
                    project: String = "café") -> PanelSizes.Key {
            .height(.init(kind: kind, id: id, host: host, project: project))
        }
        let sizes = PanelSizes(defaults: defaults)
        let key = height()
        sizes.remember(318, for: key)
        sizes.remember(415, for: height(.mission))
        let restored = PanelSizes(defaults: defaults)
        XCTAssertEqual(restored.points(for: key), 318)
        XCTAssertEqual(restored.points(for: height(.mission)), 415)
        XCTAssertNil(restored.points(for: .mission(host: "laptop", id: "coffee")))
        XCTAssertNil(restored.points(for: height(host: nil)))
        XCTAssertNil(restored.points(for: height(host: "desktop")))
        XCTAssertNil(restored.points(for: height(project: "cafe\u{301}")))
        XCTAssertNotEqual(height(host: "a:b", id: "c"), height(host: "a", id: "b:c"))
        XCTAssertEqual(FieldPanelLayout.height(available: 450, preferred: restored.points(for: key)), 210)
        restored.resizeHeight(from: 210, by: 32, available: 450, for: key)
        restored.resizeHeight(from: 210, by: 0, available: 450, for: key)
        XCTAssertEqual(FieldPanelLayout.height(available: 905, preferred: restored.points(for: key)), 318)
        restored.resizeHeight(from: 210, by: -32, available: 450, for: key)
        XCTAssertEqual(PanelSizes(defaults: defaults).points(for: key), 178)
        let data = try XCTUnwrap(defaults.data(forKey: "vapor.panel.sizes.v1"))
        for value in ["laptop", "coffee", "café"] { XCTAssertNil(data.range(of: Data(value.utf8))) }
        defaults.set(Data([0xff]), forKey: "vapor.panel.sizes.v1")
        XCTAssertNil(PanelSizes(defaults: defaults).points(for: key))
    }

    func testPerRecordStorageRejectsInvalidSizesAndPrunesOldChanges() {
        let sizes = PanelSizes()
        for i in 0...256 { sizes.remember(360, for: .session(String(i))) }
        XCTAssertNil(sizes.points(for: .session("0")))
        for size in [-1.0, 0, 100_000, .nan, .infinity] {
            sizes.remember(size, for: .session("1"))
        }
        XCTAssertEqual(sizes.points(for: .session("1")), 360)
        sizes.remember(400, for: .session("1"))
        sizes.remember(390, for: .session("257"))
        XCTAssertEqual(sizes.points(for: .session("1")), 400)
        XCTAssertNil(sizes.points(for: .session("2")))
    }

    // spec[verify ui.focus.navigation]
    func testDividerFollowsTheHorizontalArrowsWithoutTakingOtherKeys() {
        XCTAssertEqual(PaneDivider.widthDelta(-18.5, rtl: true), 18.5)
        XCTAssertEqual(PaneDivider.widthDelta(-18.5, rtl: false), -18.5)
        XCTAssertEqual(PaneDivider.adjustment(.leftArrow, rtl: false), -32)
        XCTAssertEqual(PaneDivider.adjustment(.rightArrow, rtl: false), 32)
        XCTAssertEqual(PaneDivider.adjustment(.rightArrow, rtl: true), -32)
        XCTAssertEqual(PaneDivider.adjustment(.leftArrow, rtl: true), 32)
        for key: KeyEquivalent in [.upArrow, .downArrow, .escape, .return, "x"] {
            XCTAssertNil(PaneDivider.adjustment(key, rtl: false))
        }
    }
}
