// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Carbon
import Foundation
import SwiftUI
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

    // spec[verify onboarding.shortcut.default+2] spec[verify onboarding.shortcut.launcher]
    func testUnconfiguredAndUnreadablePreferencesLeaveAllKeysFree() {
        let defaults = makeDefaults()
        for data: Data? in [nil, Data("invalid".utf8)] {
            defaults.set(data, forKey: PanelShortcutSetting.defaultsKey)
            let controller = PanelShortcutController(defaults: defaults)
            XCTAssertEqual(controller.state.setting, .off)
            XCTAssertFalse(controller.hasSavedChoice)
            XCTAssertNil(controller.state.openingChord)
            XCTAssertEqual(defaults.data(forKey: PanelShortcutSetting.defaultsKey), data)
        }
    }

    func testTurningOffAnUnconfiguredShortcutPersistsMenuOnly() {
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        controller.set(.off)
        XCTAssertTrue(PanelShortcutController(defaults: defaults).hasSavedChoice)
        XCTAssertEqual(defaults.data(forKey: PanelShortcutSetting.defaultsKey), PanelShortcutSetting.off.encoded())
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.setting, .off)
    }

    // spec[verify onboarding.shortcut.suggestion]
    func testOptionSpaceRequiresAChoiceAndSurvivesRelaunch() {
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        let binding = ShortcutBinding(keyCode: UInt32(kVK_Space), modifiers: [.option])
        XCTAssertNil(controller.state.openingChord)
        controller.set(.suggested)
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.openingChord, binding.chord)
    }

    func testAStoredBindingUsingThePreviousKeysRemainsAnOverrideUntilChanged() {
        let defaults = makeDefaults()
        let data = Data(#"{"display":"⌘⇧V","keyCode":9,"modifiers":768}"#.utf8)
        defaults.set(data, forKey: "vapor.shortcut.openPanel.v1")
        let controller = PanelShortcutController(defaults: defaults)
        let previous = ShortcutBinding(keyCode: UInt32(kVK_ANSI_V), modifiers: [.command, .shift])
        XCTAssertTrue(controller.shownBinding?.sameKeys(as: previous) == true)
        XCTAssertEqual(defaults.data(forKey: PanelShortcutSetting.defaultsKey), data)
        XCTAssertTrue(controller.hasSavedChoice)
        controller.set(.suggested)
        XCTAssertEqual(PanelShortcutController(defaults: defaults).shownBinding, .suggested)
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
        controller.set(.suggested)
        XCTAssertTrue(PanelShortcutController(defaults: defaults).shownBinding?.sameKeys(as: .suggested) == true)
    }

    #if DEBUG
    // spec[verify onboarding.shortcut.suggestion] spec[verify onboarding.end.menu-bar]
    func testWelcomeLetsThePersonChooseSpaceOrUseTheMenuOnly() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
        let model = OnboardingModel()
        model.page = .ready
        var finished = false
        let view = OnboardingView(store: store, model: model, permissions: PermissionCenter.shared,
                                  onFinish: { finished = true }, shortcutController: controller)
            .environment(\.accessibilityEnabled, true)
        let frame = NSRect(x: 0, y: 0, width: 640, height: 520)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.frame = frame
        func press(_ id: String) throws {
            let button = try SnapshotRenderer.element(in: host, id: id, enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
        }
        XCTAssertFalse(window.isVisible)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.settings.shortcut.record", enabled: true)
        XCTAssertNil(controller.state.openingChord)
        try press("vapor.settings.shortcut.suggested")
        XCTAssertEqual(controller.state.openingChord, VaporShortcut.suggestedPanel)
        try press("vapor.settings.shortcut.off")
        XCTAssertNil(controller.state.openingChord)

        // spec[verify onboarding.shortcut.failure+3]
        // After an explicit Off, a refused shortcut should let the person choose
        // the menu bar again and dismiss the error without recording other keys.
        let held = ShortcutBinding(keyCode: UInt32(kVK_F19), modifiers: ShortcutModifiers.all)
        let holder = GlobalHotkey(onTrigger: {})
        defer { holder.unregister() }
        XCTAssertNil(holder.rebind(held))
        controller.start(onTrigger: {})
        defer { controller.stop() }
        controller.set(.binding(held))
        XCTAssertEqual(controller.state.failure?.reason, .inUse)
        XCTAssertEqual(controller.state.setting, .off)
        try press("vapor.settings.shortcut.off")
        XCTAssertNil(controller.state.failure)
        XCTAssertNil(controller.state.openingChord)

        try press("vapor.onboarding.continue")
        XCTAssertTrue(finished)
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.setting, .off)
    }
    #endif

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
        // A letter follows layout changes. Space has the same label on every layout.
        let controller = PanelShortcutController(
            defaults: makeDefaults(), notificationCenter: NotificationCenter(), label: { _ in "м" }
        )
        XCTAssertNil(controller.shownBinding)
        controller.set(.suggested)
        XCTAssertEqual(controller.shownBinding?.key, "Space")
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
        XCTAssertEqual(ShortcutBinding.suggested.chord.caps, [.option, .key("Space")])
    }

    func testAppKitModifierFlagsConvert() {
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.command, .shift, .capsLock]), [.command, .shift])
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.control, .option]), [.control, .option])
    }
}
