// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// The menu bar panel stays open until a click lands elsewhere or on its own icon again.
final class PanelDismissalTests: XCTestCase {
    private let panel = CGRect(x: 600, y: 300, width: 396, height: 516)
    private let icon = CGRect(x: 780, y: 830, width: 28, height: 24)
    private let elsewhere = CGPoint(x: 100, y: 100)
    private var onIcon: CGPoint { CGPoint(x: 794, y: 842) }
    private var onPanel: CGPoint { CGPoint(x: 800, y: 500) }

    private func tracker() -> OutsidePressTracker {
        OutsidePressTracker()
    }

    func testTheReleaseOfTheClickThatOpenedThePanelDoesNotCloseIt() {
        // The icon was pressed, the panel opened, and only then did watching start: the
        // first thing seen is that same press coming up.
        var t = tracker()
        XCTAssertEqual(t.handle(.leftUp(onIcon), panel: panel, anchor: icon), .keepOpen)
        // Wherever that release is reported, even away from the icon.
        var u = tracker()
        XCTAssertEqual(u.handle(.leftUp(elsewhere), panel: panel, anchor: icon), .keepOpen)
    }

    func testAClickElsewhereClosesWhenTheButtonComesUp() {
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDown(elsewhere), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(elsewhere), panel: panel, anchor: icon), .close)
    }

    func testAClickOnTheIconIsLeftToTheIconItself() {
        // The icon's own action closes the panel. Closing here as well would close it and
        // then let the icon open it again.
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDown(onIcon), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(onIcon), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.rightDown(onIcon), panel: panel, anchor: icon), .keepOpen)
        // The next click elsewhere still closes.
        XCTAssertEqual(t.handle(.leftDown(elsewhere), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(elsewhere), panel: panel, anchor: icon), .close)
    }

    func testADragThatEndsOnThePanelIsADrop() {
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDown(elsewhere), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftDragged, panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(onPanel), panel: panel, anchor: icon), .keepOpen)
    }

    func testADragThatEndsElsewhereIsThePersonWorkingElsewhere() {
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDown(elsewhere), panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftDragged, panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(CGPoint(x: 150, y: 140)), panel: panel, anchor: icon), .close)
    }

    func testADragSeenWithoutItsPressIsIgnored() {
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDragged, panel: panel, anchor: icon), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(elsewhere), panel: panel, anchor: icon), .keepOpen)
    }

    func testARightClickElsewhereCloses() {
        var t = tracker()
        XCTAssertEqual(t.handle(.rightDown(elsewhere), panel: panel, anchor: icon), .close)
    }

    func testWithoutAKnownIconFrameClicksElsewhereStillClose() {
        var t = tracker()
        XCTAssertEqual(t.handle(.leftDown(elsewhere), panel: panel, anchor: nil), .keepOpen)
        XCTAssertEqual(t.handle(.leftUp(elsewhere), panel: panel, anchor: nil), .close)
    }

    func testTheIconsOwnClickIsNotTakenTwice() {
        var gate = PanelToggleGate(minimumInterval: 0.25)
        XCTAssertTrue(gate.allow(at: 10.00))
        // The same physical click reported again a few milliseconds later.
        XCTAssertFalse(gate.allow(at: 10.04))
        XCTAssertTrue(gate.allow(at: 10.40))
    }
}
