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
        let store = SnapshotRenderer.makeStore(nowSecs: 1_800_000_000, tasks: [])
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

    func testRelaunchHandoffOverlapsExitAndLaunchAndDeduplicates() {
        var events: [String] = []
        let center = NotificationCenter()
        let first = KeepAwakeController(
            defaults: nil,
            acquire: {
                events.append("acquire_sys_1")
                return IOPMAssertionID(101)
            },
            acquireDisplay: {
                events.append("acquire_disp_1")
                return IOPMAssertionID(102)
            },
            release: { id in
                events.append("release:\(id)")
            },
            startHandoff: { keepUnlocked in
                events.append("start_handoff:\(keepUnlocked)")
                return true
            },
            reclaimHandoff: {
                events.append("reclaim_1")
            },
            workspaceCenter: center
        )
        first.start()
        first.setKeepUnlockedEnabled(true)
        // Multiple triggers (beforeRelaunch, updaterWillRelaunchApplication, Quit AppleEvent)
        // must only spawn one handoff bridge, and it must start before Vapor releases assertions.
        first.prepareForRelaunch()
        first.prepareForRelaunch()
        first.stop()

        XCTAssertEqual(
            events,
            [
                "acquire_sys_1",
                "reclaim_1",
                "acquire_disp_1",
                "start_handoff:true",
                "release:101",
                "release:102",
            ]
        )

        // Relaunched instance acquires its own assertions first, then reclaims the handoff bridge.
        var launchEvents: [String] = []
        let relaunched = KeepAwakeController(
            defaults: nil,
            acquire: {
                launchEvents.append("acquire_sys_2")
                return IOPMAssertionID(201)
            },
            acquireDisplay: {
                launchEvents.append("acquire_disp_2")
                return IOPMAssertionID(202)
            },
            release: { id in
                launchEvents.append("release:\(id)")
            },
            reclaimHandoff: {
                launchEvents.append("reclaim_2")
            },
            workspaceCenter: center
        )
        relaunched.setKeepUnlockedEnabled(true)
        relaunched.start()
        XCTAssertEqual(launchEvents, ["acquire_sys_2", "acquire_disp_2", "reclaim_2"])
        relaunched.stop()
    }

    func testToggleOffOrFailedStartAllowsRetryAndReclaimsWhenDisabledAtLaunch() {
        var attempts = 0
        var reclaims = 0
        let center = NotificationCenter()
        let controller = KeepAwakeController(
            defaults: nil,
            acquire: { IOPMAssertionID(311) },
            acquireDisplay: { IOPMAssertionID(312) },
            release: { _ in },
            startHandoff: { _ in
                attempts += 1
                return attempts > 1
            },
            reclaimHandoff: { reclaims += 1 },
            workspaceCenter: center
        )
        controller.start()
        defer { controller.stop() }
        controller.setKeepUnlockedEnabled(true)
        XCTAssertEqual(reclaims, 1)

        // First handoff attempt fails; a later trigger must be allowed to retry.
        controller.prepareForRelaunch()
        XCTAssertEqual(attempts, 1)
        controller.prepareForRelaunch()
        XCTAssertEqual(attempts, 2)

        // Turning Keep unlocked off while a handoff is prepared cancels it immediately.
        controller.setKeepUnlockedEnabled(false)
        XCTAssertEqual(reclaims, 2)

        // Re-preparing succeeds again now that the stale handoff was cleared.
        controller.prepareForRelaunch()
        XCTAssertEqual(attempts, 3)

        // Turning Keep awake off while a handoff is prepared also cancels it immediately.
        controller.setEnabled(false)
        XCTAssertEqual(reclaims, 3)

        // Starting a fresh controller with Keep awake off still reclaims any leftover handoff.
        var disabledReclaims = 0
        let disabled = KeepAwakeController(
            defaults: nil,
            acquire: { IOPMAssertionID(313) },
            release: { _ in },
            reclaimHandoff: { disabledReclaims += 1 },
            workspaceCenter: center
        )
        disabled.setEnabled(false)
        disabled.start()
        defer { disabled.stop() }
        XCTAssertEqual(disabledReclaims, 1)
    }

    func testCancelledRelaunchAndPowerOffStopHandoffAndReleaseAssertions() {
        var starts = 0
        var reclaims = 0
        let center = NotificationCenter()
        let controller = KeepAwakeController(
            defaults: nil,
            acquire: { IOPMAssertionID(301) },
            acquireDisplay: { IOPMAssertionID(302) },
            release: { _ in },
            startHandoff: { _ in
                starts += 1
                return true
            },
            reclaimHandoff: { reclaims += 1 },
            workspaceCenter: center
        )
        controller.start()
        controller.setKeepUnlockedEnabled(true)
        XCTAssertEqual(reclaims, 1)

        controller.prepareForRelaunch()
        XCTAssertEqual(starts, 1)
        controller.cancelRelaunchHandoff()
        XCTAssertEqual(reclaims, 2)

        // System power-off releases assertions and prevents any new handoff from starting.
        center.post(name: NSWorkspace.willPowerOffNotification, object: nil)
        XCTAssertNil(controller.assertionID)
        XCTAssertNil(controller.displayAssertionID)
        controller.prepareForRelaunch()
        XCTAssertEqual(starts, 1)
    }

    func testWakeNotificationsReacquireDroppedOrUnavailableAssertions() {
        var sysCalls = 0
        var dispCalls = 0
        var aliveIDs: Set<IOPMAssertionID> = []
        let center = NotificationCenter()
        let controller = KeepAwakeController(
            defaults: nil,
            acquire: {
                sysCalls += 1
                let id = IOPMAssertionID(400 + sysCalls)
                aliveIDs.insert(id)
                return id
            },
            acquireDisplay: {
                dispCalls += 1
                if dispCalls == 1 { return nil }
                let id = IOPMAssertionID(500 + dispCalls)
                aliveIDs.insert(id)
                return id
            },
            release: { aliveIDs.remove($0) },
            isAlive: { aliveIDs.contains($0) },
            workspaceCenter: center
        )
        controller.start()
        defer { controller.stop() }
        controller.setKeepUnlockedEnabled(true)
        XCTAssertEqual(controller.assertionID, IOPMAssertionID(401))
        XCTAssertNil(controller.displayAssertionID)
        XCTAssertTrue(controller.isKeepUnlockedUnavailable)

        // Simulate powerd dropping the system assertion across sleep/wake.
        aliveIDs.remove(IOPMAssertionID(401))
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(controller.assertionID, IOPMAssertionID(402))
        XCTAssertEqual(controller.displayAssertionID, IOPMAssertionID(502))
        XCTAssertFalse(controller.isKeepUnlockedUnavailable)
    }

    func testShouldBridgeTerminationDistinguishesExternalQuitFromUserQuitAndLogout() {
        // User Command-Q or menu Quit produces no Quit AppleEvent.
        XCTAssertFalse(KeepAwakeController.shouldBridgeTermination(appleEvent: nil))

        // Plain kAEQuitApplication from an updater or scripted relaunch bridges assertions.
        let plainQuit = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        XCTAssertTrue(
            KeepAwakeController.shouldBridgeTermination(
                appleEvent: plainQuit,
                senderPID: { _ in 4242 },
                senderBundleIdentifier: { _ in "org.sparkle-project.Sparkle.Updater" }
            )
        )

        // Interactive quits from Dock, Command-Tab switcher, Activity Monitor, Finder, or
        // loginwindow must not bridge assertions.
        for sender in [
            "com.apple.dock",
            "com.apple.loginwindow",
            "com.apple.ActivityMonitor",
            "com.apple.finder",
            "com.apple.SystemUIServer",
        ] {
            XCTAssertFalse(
                KeepAwakeController.shouldBridgeTermination(
                    appleEvent: plainQuit,
                    senderPID: { _ in 4242 },
                    senderBundleIdentifier: { _ in sender }
                ),
                sender
            )
        }

        // System logout, restart, shutdown, and quit-all reasons (whether delivered as
        // event attributes with typeEnumerated or parameters with typeCode) must never bridge.
        for reason: OSType in [
            OSType(kAELogOut),
            OSType(kAEReallyLogOut),
            OSType(kAERestart),
            OSType(kAEShutDown),
            OSType(kAEQuitAll),
            OSType(kAEShowRestartDialog),
            OSType(kAEShowShutdownDialog),
        ] {
            let attrQuit = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            attrQuit.setAttribute(
                NSAppleEventDescriptor(enumCode: reason),
                forKeyword: AEKeyword(kAEQuitReason)
            )
            XCTAssertFalse(
                KeepAwakeController.shouldBridgeTermination(
                    appleEvent: attrQuit,
                    senderBundleIdentifier: { _ in nil }
                )
            )

            let paramQuit = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass),
                eventID: AEEventID(kAEQuitApplication),
                targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            paramQuit.setParam(
                NSAppleEventDescriptor(typeCode: reason),
                forKeyword: AEKeyword(kAEQuitReason)
            )
            XCTAssertFalse(
                KeepAwakeController.shouldBridgeTermination(
                    appleEvent: paramQuit,
                    senderBundleIdentifier: { _ in nil }
                )
            )
        }
    }

    func testRealCaffeinateHandoffHoldsDisplayAssertionAndReclaimsSafely() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vapor-keep-awake-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let receiptURL = dir.appendingPathComponent(KeepAwakeHandoff.fileName)
        let receipt = try XCTUnwrap(
            KeepAwakeHandoff.start(keepUnlocked: true, durationSeconds: 15, url: receiptURL)
        )
        defer { _ = KeepAwakeHandoff.stop(receipt: receipt) }

        // Receipt exists privately on disk, and caffeinate already holds both assertions in powerd.
        XCTAssertTrue(FileManager.default.fileExists(atPath: receiptURL.path))
        var unmanaged: Unmanaged<CFDictionary>?
        XCTAssertEqual(IOPMCopyAssertionsByProcess(&unmanaged), kIOReturnSuccess)
        let byProcess = try XCTUnwrap(unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]])
        let entries = try XCTUnwrap(byProcess[NSNumber(value: receipt.pid)])
        let types = Set(entries.compactMap { $0[kIOPMAssertionTypeKey as String] as? String })
        XCTAssertTrue(types.contains(kIOPMAssertionTypePreventUserIdleSystemSleep))
        XCTAssertTrue(types.contains(kIOPMAssertionTypePreventUserIdleDisplaySleep))

        // Tampered start timestamp must not signal the process.
        var tampered = receipt
        tampered.startSec += 1
        XCTAssertFalse(KeepAwakeHandoff.stop(receipt: tampered))
        XCTAssertEqual(kill(receipt.pid, 0), 0)

        // Real reclaim unlinks the receipt, terminates our caffeinate process, and clears its assertions.
        XCTAssertTrue(KeepAwakeHandoff.reclaim(url: receiptURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && kill(receipt.pid, 0) == 0 {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertNotEqual(kill(receipt.pid, 0), 0)
        var afterUnmanaged: Unmanaged<CFDictionary>?
        XCTAssertEqual(IOPMCopyAssertionsByProcess(&afterUnmanaged), kIOReturnSuccess)
        let afterByProcess = afterUnmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        XCTAssertNil(afterByProcess?[NSNumber(value: receipt.pid)])

        // Symlink receipts are unlinked without following the link target.
        let targetURL = dir.appendingPathComponent("target.txt")
        try Data("keep".utf8).write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: receiptURL, withDestinationURL: targetURL)
        XCTAssertFalse(KeepAwakeHandoff.reclaim(url: receiptURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetURL.path))

        // Corrupt JSON, oversized files, and empty directories are removed cleanly.
        try Data("not json".utf8).write(to: receiptURL)
        XCTAssertFalse(KeepAwakeHandoff.reclaim(url: receiptURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))

        try Data(repeating: 0x41, count: 5000).write(to: receiptURL)
        XCTAssertFalse(KeepAwakeHandoff.reclaim(url: receiptURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))

        try FileManager.default.createDirectory(at: receiptURL, withIntermediateDirectories: false)
        XCTAssertFalse(KeepAwakeHandoff.reclaim(url: receiptURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))

        // Unwritable receipt destination must kill and reap caffeinate instead of leaking it.
        let blockingDir = dir.appendingPathComponent("non-empty-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: blockingDir.appendingPathComponent("child"))
        XCTAssertNil(KeepAwakeHandoff.start(keepUnlocked: true, durationSeconds: 15, url: blockingDir))
    }
}
