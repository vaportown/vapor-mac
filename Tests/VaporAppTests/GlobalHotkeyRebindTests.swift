// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Carbon
import XCTest
import VaporMacCore
@testable import VaporApp

/// Registers Carbon hotkeys on keys nobody presses (Command-Control-Option-Shift with
/// F17 to F19), opens no window, and releases them before returning.
@MainActor
final class GlobalHotkeyRebindTests: XCTestCase {
    private let f19 = ShortcutBinding(keyCode: UInt32(kVK_F19), modifiers: ShortcutModifiers.all)
    private let f18 = ShortcutBinding(keyCode: UInt32(kVK_F18), modifiers: ShortcutModifiers.all)
    private let f17 = ShortcutBinding(keyCode: UInt32(kVK_F17), modifiers: ShortcutModifiers.all)

    private func hotkey() -> GlobalHotkey {
        let hotkey = GlobalHotkey(onTrigger: {})
        addTeardownBlock { @MainActor in hotkey.unregister() }
        return hotkey
    }

    /// Carbon refuses keys this process already holds. Another process holding them causes
    /// no refusal, so this duplicate is the refusal a test can produce on demand.
    func testARefusalForKeysThisProcessHoldsKeepsThePreviousKeys() {
        let holder = hotkey()
        XCTAssertNil(holder.rebind(f19))

        let panel = hotkey()
        XCTAssertNil(panel.rebind(f18))
        XCTAssertEqual(panel.rebind(f19), .inUse, "this process holds F19 through `holder`")
        XCTAssertEqual(panel.binding, f18)
        // `panel` holds F18: a third registration of it is refused.
        XCTAssertEqual(hotkey().rebind(f18), .inUse)
    }

    func testARebindReleasesTheOldKeys() {
        let panel = hotkey()
        XCTAssertNil(panel.rebind(f19))
        XCTAssertNil(panel.rebind(f17))
        XCTAssertEqual(panel.binding, f17)
        XCTAssertNil(hotkey().rebind(f19), "the old keys are free again")
    }

    func testSuspendReleasesTheKeysUntilResume() {
        let panel = hotkey()
        XCTAssertNil(panel.rebind(f19))
        panel.suspend()
        let other = hotkey()
        XCTAssertNil(other.rebind(f19), "the recorder can receive the current shortcut")
        XCTAssertEqual(panel.resume(), .inUse)
        XCTAssertNil(panel.binding)
        other.unregister()
        XCTAssertNil(panel.rebind(f19))
        XCTAssertEqual(panel.binding, f19)
    }

    func testRebindingToNothingReleasesTheKeys() {
        let panel = hotkey()
        XCTAssertNil(panel.rebind(f19))
        XCTAssertNil(panel.rebind(nil))
        XCTAssertNil(panel.binding)
        XCTAssertNil(hotkey().rebind(f19))
    }
}
