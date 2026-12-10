// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Carbon
import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp
import VaporUI

/// The shortcut values Vapor passes to Carbon, and the stored setting the controller reads
/// and writes. Nothing here registers a hotkey or opens a window.
@MainActor
final class PanelShortcutStorageTests: XCTestCase {
    /// A throwaway defaults domain, removed when the test ends.
    private func makeDefaults() -> UserDefaults {
        let suiteName = "vapor.tests.shortcut.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        return defaults
    }

    func testCoreValuesMatchCarbon() {
        XCTAssertEqual(ShortcutKeys.v, UInt32(kVK_ANSI_V))
        XCTAssertEqual(ShortcutKeys.escape, UInt32(kVK_Escape))
        XCTAssertEqual(ShortcutKeys.space, UInt32(kVK_Space))
        XCTAssertEqual(ShortcutModifiers.command.rawValue, UInt32(cmdKey))
        XCTAssertEqual(ShortcutModifiers.shift.rawValue, UInt32(shiftKey))
        XCTAssertEqual(ShortcutModifiers.option.rawValue, UInt32(optionKey))
        XCTAssertEqual(ShortcutModifiers.control.rawValue, UInt32(controlKey))
        XCTAssertEqual(ShortcutRegistrationFailure.eventHotKeyExistsErr, Int32(eventHotKeyExistsErr))
        XCTAssertEqual(ShortcutRegistrationFailure.eventHotKeyInvalidErr, Int32(eventHotKeyInvalidErr))
        XCTAssertTrue(ShortcutKeys.isModifierKey(UInt32(kVK_Command)))
        XCTAssertTrue(ShortcutKeys.isModifierKey(UInt32(kVK_Function)))
        XCTAssertFalse(ShortcutKeys.isModifierKey(UInt32(kVK_F17)))
    }

    func testAFreshInstallUsesCommandShiftV() {
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        // Same keys as Command-Shift-V; the label follows this Mac's keyboard layout.
        XCTAssertTrue(controller.shownBinding?.sameKeys(as: .default) == true)
    }

    func testAChosenShortcutIsStoredUnderTheVersionedKey() throws {
        let binding = ShortcutBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: [.option, .command], key: "K")
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        controller.set(.binding(binding))
        let data = try XCTUnwrap(defaults.data(forKey: "vapor.shortcut.openPanel.v1"))
        XCTAssertEqual(PanelShortcutSetting.decode(data), .binding(binding))
        XCTAssertTrue(PanelShortcutController(defaults: defaults).shownBinding?.sameKeys(as: binding) == true)

        controller.set(.off)
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.setting, .off)
        controller.restoreDefault()
        XCTAssertTrue(PanelShortcutController(defaults: defaults).shownBinding?.sameKeys(as: .default) == true)
    }

    func testLeavingVaporEndsRecording() {
        let center = NotificationCenter()
        let controller = PanelShortcutController(defaults: makeDefaults(), notificationCenter: center)
        controller.beginRecording()
        XCTAssertTrue(controller.isRecording)
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertFalse(controller.isRecording)
    }

    func testRecordingOwnsKeysOnlyInItsWindow() {
        let controller = PanelShortcutController(defaults: makeDefaults(), notificationCenter: NotificationCenter())
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        controller.beginRecording(in: window)
        XCTAssertTrue(controller.isRecording(in: window))
        XCTAssertFalse(controller.isRecording(in: other))
        XCTAssertFalse(controller.isRecording(in: nil))
        controller.endRecording()
        XCTAssertFalse(controller.isRecording(in: window))
    }

    func testAStoredShortcutIsRelabeledFromTheLayout() {
        let defaults = makeDefaults()
        // A stored label is never shown as is.
        defaults.set(Data(#"{"keyCode":9,"modifiers":768,"key":"Q"}"#.utf8), forKey: PanelShortcutSetting.defaultsKey)
        let binding = PanelShortcutController(defaults: defaults, notificationCenter: NotificationCenter()).shownBinding
        XCTAssertEqual(binding?.keyCode, 9)
        XCTAssertEqual(binding?.key, ShortcutBinding(keyCode: 9, modifiers: [.command, .shift],
                                                      key: KeyboardLayoutLabels.character(for: 9)).key)
    }

    func testEveryChosenShortcutTakesTheLayoutLabel() {
        // A layout where the V key types "м": Restore default shows it without a relaunch.
        let controller = PanelShortcutController(
            defaults: makeDefaults(), notificationCenter: NotificationCenter(), label: { _ in "м" }
        )
        XCTAssertEqual(controller.shownBinding?.key, "М")
        controller.set(.off)
        controller.restoreDefault()
        XCTAssertEqual(controller.shownBinding?.key, "М")
        controller.set(.binding(ShortcutBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: [.option, .command], key: "K")))
        XCTAssertEqual(controller.shownBinding?.key, "М")
    }

    func testTheLayoutLabelsLetterKeys() {
        // Whatever the layout, a letter key types one character.
        XCTAssertEqual(KeyboardLayoutLabels.character(for: UInt32(kVK_ANSI_V))?.count, 1)
        XCTAssertNil(KeyboardLayoutLabels.character(for: 0x80))
    }

    func testKeycapsFollowTheBinding() {
        let binding = ShortcutBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: [.control, .option, .command], key: "K")
        XCTAssertEqual(binding.chord.caps, [.command, .control, .option, .key("K")])
        XCTAssertEqual(ShortcutBinding.default.chord.caps, [.command, .shift, .key("V")])
    }

    func testAppKitModifierFlagsConvert() {
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.command, .shift, .capsLock]), [.command, .shift])
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.control, .option]), [.control, .option])
    }
}
