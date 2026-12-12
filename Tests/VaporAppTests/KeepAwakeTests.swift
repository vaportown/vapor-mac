// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import IOKit.pwr_mgt
import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class KeepAwakeTests: XCTestCase {
    private func properties(_ id: IOPMAssertionID) -> NSDictionary? {
        IOPMAssertionCopyProperties(id)?.takeRetainedValue() as NSDictionary?
    }

    func testIdleSystemAssertionFollowsPreferenceAndApplicationLifetime() throws {
        let suite = "VaporKeepAwakeTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = KeepAwakeController(defaults: defaults)
        defer { controller.stop() }
        XCTAssertTrue(controller.isEnabled)
        XCTAssertNil(controller.assertionID)

        controller.start()
        let first = try XCTUnwrap(controller.assertionID)
        let observed = try XCTUnwrap(properties(first))
        XCTAssertEqual(observed["AssertType"] as? String, kIOPMAssertionTypePreventUserIdleSystemSleep)
        XCTAssertEqual(observed["AssertLevel"] as? UInt32, UInt32(kIOPMAssertionLevelOn))
        controller.start()
        XCTAssertEqual(controller.assertionID, first)
        controller.setEnabled(false)
        XCTAssertNil(properties(first))
        controller.stop()

        let reopened = KeepAwakeController(defaults: defaults)
        defer { reopened.stop() }
        reopened.start()
        XCTAssertFalse(reopened.isEnabled)
        XCTAssertNil(reopened.assertionID)
        reopened.setEnabled(true)
        let second = try XCTUnwrap(reopened.assertionID)
        XCTAssertNotNil(properties(second))
        reopened.stop()
        XCTAssertNil(properties(second))
        XCTAssertTrue(KeepAwakeController(defaults: defaults).isEnabled)
    }

    func testDiscardedControllerReleasesItsAssertion() throws {
        let id: IOPMAssertionID
        do {
            let controller = KeepAwakeController(defaults: nil)
            controller.start()
            id = try XCTUnwrap(controller.assertionID)
            XCTAssertNotNil(properties(id))
        }
        XCTAssertNil(properties(id))
    }

    private func mountFooter(_ controller: KeepAwakeController) -> NSWindow {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_800_000_000, page: .pool, tasks: [])
        let root = RootPopoverView(store: store, keepAwake: controller).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: root)
        let frame = NSRect(x: 0, y: 0, width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = frame
        return window
    }

    private func element(_ identifier: String, in window: NSWindow) throws -> AnyObject {
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        func matching(_ item: Any) -> [AnyObject] {
            let node = item as AnyObject
            if node.accessibilityIdentifier?() == identifier { return [node] }
            // AppKit can return scroller parts alongside accessibility elements.
            let children = attribute("accessibilityChildrenInNavigationOrder", of: node) as? NSArray
                ?? attribute("accessibilityChildren", of: node) as? NSArray
            return children?.flatMap(matching) ?? []
        }
        let elements = matching(host)
        XCTAssertEqual(elements.count, 1, identifier)
        return try XCTUnwrap(elements.first, identifier)
    }

    private func attribute(_ name: String, of element: AnyObject) -> AnyObject? {
        let object = element as? NSObject
        let getter = NSSelectorFromString(name)
        guard object?.responds(to: getter) == true else { return nil }
        return object?.perform(getter)?.takeUnretainedValue()
    }

    func testPanelFooterSwitchActsOnTheRunningController() throws {
        let controller = KeepAwakeController(defaults: nil)
        controller.start()
        defer { controller.stop() }
        let window = mountFooter(controller)
        func toggle(expected: Bool) throws -> AnyObject {
            let control = try element("vapor.footer.keepAwake", in: window)
            XCTAssertEqual(control.accessibilityRole?(), .checkBox)
            XCTAssertEqual(control.accessibilityLabel?(), "Keep awake")
            XCTAssertEqual((attribute("accessibilityValue", of: control) as? NSNumber)?.boolValue, expected)
            return control
        }

        let first = try XCTUnwrap(controller.assertionID)
        let enabled = try toggle(expected: true)
        let open = try element("vapor.main.open", in: window)
        let switchFrame = try XCTUnwrap(enabled.accessibilityFrame?())
        let openFrame = try XCTUnwrap(open.accessibilityFrame?())
        XCTAssertGreaterThan(switchFrame.width, 0)
        XCTAssertGreaterThan(openFrame.width, 0)
        XCTAssertGreaterThanOrEqual(switchFrame.minY, openFrame.maxY)
        XCTAssertEqual(enabled.accessibilityPerformPress?(), true)
        XCTAssertNil(properties(first))
        XCTAssertEqual(try toggle(expected: false).accessibilityPerformPress?(), true)
        let second = try XCTUnwrap(controller.assertionID)
        XCTAssertNotNil(properties(second))
        _ = try toggle(expected: true)
    }

    func testRefusedRequestReportsUnavailableAndAllowsAnotherAttempt() throws {
        var attempts = 0
        let controller = KeepAwakeController(defaults: nil) {
            attempts += 1
            return nil
        }
        controller.start()
        defer { controller.stop() }
        let window = mountFooter(controller)
        let control = try element("vapor.footer.keepAwake", in: window)
        XCTAssertTrue(controller.isUnavailable)
        XCTAssertEqual((attribute("accessibilityValue", of: control) as? NSNumber)?.boolValue, true)
        XCTAssertEqual(attribute("accessibilityValueDescription", of: control) as? String, "On, unavailable")
        XCTAssertEqual(control.accessibilityPerformPress?(), true)
        XCTAssertFalse(controller.isUnavailable)
        let disabled = try element("vapor.footer.keepAwake", in: window)
        XCTAssertEqual((attribute("accessibilityValue", of: disabled) as? NSNumber)?.boolValue, false)
        XCTAssertEqual(disabled.accessibilityPerformPress?(), true)
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(controller.isUnavailable)
    }
}
