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
        XCTAssertEqual(controller.state.setting, .default)
        XCTAssertEqual(controller.shownBinding?.displayString, "⇧⌘V")
    }

    func testAChosenShortcutIsStoredUnderTheVersionedKey() throws {
        let binding = ShortcutBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: [.option, .command], key: "K")
        let defaults = makeDefaults()
        let controller = PanelShortcutController(defaults: defaults)
        controller.set(.binding(binding))
        let data = try XCTUnwrap(defaults.data(forKey: "vapor.shortcut.openPanel.v1"))
        XCTAssertEqual(PanelShortcutSetting.decode(data), .binding(binding))
        XCTAssertEqual(PanelShortcutController(defaults: defaults).shownBinding, binding)

        controller.set(.off)
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.setting, .off)
        controller.restoreDefault()
        XCTAssertEqual(PanelShortcutController(defaults: defaults).state.setting, .default)
    }

    func testKeycapsFollowTheBinding() {
        let binding = ShortcutBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: [.control, .option, .command], key: "K")
        XCTAssertEqual(ShortcutKeycaps.tokens(for: binding), [.text("⌃"), .text("⌥"), .command, .text("K")])
        XCTAssertEqual(ShortcutKeycaps.tokens(for: .default), [.shift, .command, .text("V")])
    }

    func testAppKitModifierFlagsConvert() {
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.command, .shift, .capsLock]), [.command, .shift])
        XCTAssertEqual(ShortcutKeycaps.modifiers(from: [.control, .option]), [.control, .option])
    }
}
