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

    private func elements(_ identifier: String, in window: NSWindow) throws -> [AnyObject] {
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
        return matching(host)
    }

    private func element(_ identifier: String, in window: NSWindow) throws -> AnyObject {
        let found = try elements(identifier, in: window)
        XCTAssertEqual(found.count, 1, identifier)
        return try XCTUnwrap(found.first, identifier)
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
        let controller = KeepAwakeController(defaults: nil, acquire: {
            attempts += 1
            return nil
        })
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

    func testKeepUnlockedDefaultsOffAndFollowsKeepAwakeLifetime() throws {
        let suite = "VaporKeepUnlockedTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = KeepAwakeController(defaults: defaults)
        defer { controller.stop() }
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isKeepUnlockedEnabled)
        XCTAssertNil(controller.displayAssertionID)

        controller.start()
        let systemID = try XCTUnwrap(controller.assertionID)
        XCTAssertNil(controller.displayAssertionID)

        controller.setKeepUnlockedEnabled(true)
        XCTAssertEqual(controller.assertionID, systemID)
        let displayID = try XCTUnwrap(controller.displayAssertionID)
        let observed = try XCTUnwrap(properties(displayID))
        XCTAssertEqual(observed["AssertType"] as? String, kIOPMAssertionTypePreventUserIdleDisplaySleep)
        XCTAssertEqual(observed["AssertLevel"] as? UInt32, UInt32(kIOPMAssertionLevelOn))

        // Turning Keep awake off releases both assertions.
        controller.setEnabled(false)
        XCTAssertNil(controller.assertionID)
        XCTAssertNil(controller.displayAssertionID)
        XCTAssertNil(properties(systemID))
        XCTAssertNil(properties(displayID))

        // Turning Keep awake back on restores both assertions when Keep unlocked is saved on.
        controller.setEnabled(true)
        let secondSystem = try XCTUnwrap(controller.assertionID)
        let secondDisplay = try XCTUnwrap(controller.displayAssertionID)
        XCTAssertNotNil(properties(secondSystem))
        XCTAssertNotNil(properties(secondDisplay))

        // Turning Keep unlocked off releases only the display assertion.
        controller.setKeepUnlockedEnabled(false)
        XCTAssertEqual(controller.assertionID, secondSystem)
        XCTAssertNil(controller.displayAssertionID)
        XCTAssertNotNil(properties(secondSystem))
        XCTAssertNil(properties(secondDisplay))

        controller.stop()
        XCTAssertNil(properties(secondSystem))
    }

    func testDiscardedControllerReleasesDisplayAssertion() throws {
        let systemID: IOPMAssertionID
        let displayID: IOPMAssertionID
        do {
            let controller = KeepAwakeController(defaults: nil)
            controller.start()
            controller.setKeepUnlockedEnabled(true)
            systemID = try XCTUnwrap(controller.assertionID)
            displayID = try XCTUnwrap(controller.displayAssertionID)
            XCTAssertNotNil(properties(systemID))
            XCTAssertNotNil(properties(displayID))
        }
        XCTAssertNil(properties(systemID))
        XCTAssertNil(properties(displayID))
    }

    private func waitForElementCount(
        _ expected: Int,
        identifier: String,
        in window: NSWindow,
        timeout: TimeInterval = 0.6
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try elements(identifier, in: window).count == expected { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(try elements(identifier, in: window).count, expected, identifier)
    }

    func testKeepUnlockedSwitchAppearsOnlyWhenKeepAwakeIsEnabled() throws {
        let controller = KeepAwakeController(defaults: nil)
        controller.start()
        defer { controller.stop() }
        let window = mountFooter(controller)

        let unlocked = try element("vapor.footer.keepUnlocked", in: window)
        XCTAssertEqual(unlocked.accessibilityRole?(), .checkBox)
        XCTAssertEqual(unlocked.accessibilityLabel?(), "Keep unlocked")
        XCTAssertEqual((attribute("accessibilityValue", of: unlocked) as? NSNumber)?.boolValue, false)

        let awake = try element("vapor.footer.keepAwake", in: window)
        let open = try element("vapor.main.open", in: window)
        let awakeFrame = try XCTUnwrap(awake.accessibilityFrame?())
        let unlockedFrame = try XCTUnwrap(unlocked.accessibilityFrame?())
        let openFrame = try XCTUnwrap(open.accessibilityFrame?())
        XCTAssertGreaterThanOrEqual(unlockedFrame.minX, awakeFrame.maxX)
        XCTAssertLessThan(abs(awakeFrame.midY - unlockedFrame.midY), 4)
        XCTAssertGreaterThanOrEqual(awakeFrame.minY, openFrame.maxY)
        XCTAssertGreaterThanOrEqual(unlockedFrame.minY, openFrame.maxY)

        // Toggle Keep unlocked on via accessibility press.
        XCTAssertEqual(unlocked.accessibilityPerformPress?(), true)
        let displayID = try XCTUnwrap(controller.displayAssertionID)
        XCTAssertNotNil(properties(displayID))
        let unlockedOn = try element("vapor.footer.keepUnlocked", in: window)
        XCTAssertEqual((attribute("accessibilityValue", of: unlockedOn) as? NSNumber)?.boolValue, true)

        // Turning Keep awake off hides Keep unlocked and releases the display assertion.
        XCTAssertEqual(awake.accessibilityPerformPress?(), true)
        XCTAssertNil(properties(displayID))
        try waitForElementCount(0, identifier: "vapor.footer.keepUnlocked", in: window)

        // Turning Keep awake back on shows Keep unlocked again.
        let awakeOff = try element("vapor.footer.keepAwake", in: window)
        XCTAssertEqual(awakeOff.accessibilityPerformPress?(), true)
        try waitForElementCount(1, identifier: "vapor.footer.keepUnlocked", in: window)
    }

    func testVaporMotionSuppressesAnimationWhenReduceMotionIsEnabled() {
        XCTAssertNotNil(VaporMotion.animation(VaporMotion.micro, reduceMotion: false))
        XCTAssertNotNil(VaporMotion.animation(VaporMotion.toggle, reduceMotion: false))
        XCTAssertNotNil(VaporMotion.animation(VaporMotion.reveal, reduceMotion: false))
        XCTAssertNotNil(VaporMotion.animation(VaporMotion.layout, reduceMotion: false))
        XCTAssertNil(VaporMotion.animation(VaporMotion.micro, reduceMotion: true))
        XCTAssertNil(VaporMotion.animation(VaporMotion.toggle, reduceMotion: true))
        XCTAssertNil(VaporMotion.animation(VaporMotion.reveal, reduceMotion: true))
        XCTAssertNil(VaporMotion.animation(VaporMotion.layout, reduceMotion: true))
    }

    func testRefusedDisplayRequestReportsUnavailableWithoutBreakingKeepAwake() throws {
        var displayAttempts = 0
        let controller = KeepAwakeController(
            defaults: nil,
            acquireDisplay: {
                displayAttempts += 1
                return nil
            }
        )
        controller.start()
        defer { controller.stop() }
        let window = mountFooter(controller)

        XCTAssertNotNil(controller.assertionID)
        XCTAssertFalse(controller.isUnavailable)
        XCTAssertFalse(controller.isKeepUnlockedUnavailable)

        let unlocked = try element("vapor.footer.keepUnlocked", in: window)
        XCTAssertEqual(unlocked.accessibilityPerformPress?(), true)
        XCTAssertTrue(controller.isKeepUnlockedUnavailable)
        XCTAssertFalse(controller.isUnavailable)
        XCTAssertEqual(displayAttempts, 1)

        let unavailable = try element("vapor.footer.keepUnlocked", in: window)
        XCTAssertEqual((attribute("accessibilityValue", of: unavailable) as? NSNumber)?.boolValue, true)
        XCTAssertEqual(attribute("accessibilityValueDescription", of: unavailable) as? String, "On, unavailable")

        // Turning off clears unavailable; turning on retries.
        XCTAssertEqual(unavailable.accessibilityPerformPress?(), true)
        XCTAssertFalse(controller.isKeepUnlockedUnavailable)
        let off = try element("vapor.footer.keepUnlocked", in: window)
        XCTAssertEqual(off.accessibilityPerformPress?(), true)
        XCTAssertEqual(displayAttempts, 2)
        XCTAssertTrue(controller.isKeepUnlockedUnavailable)
    }
}
