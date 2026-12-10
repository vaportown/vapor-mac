// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Carbon
import Foundation
import VaporMacCore

/// Labels a key code from the current ASCII-capable keyboard layout, so a shortcut reads
/// the way its key is marked (Dvorak, AZERTY) and stays readable while a non-Latin input
/// source such as Russian is selected.
enum KeyboardLayoutLabels {
    /// The character the key types with no modifiers, or `nil` when the layout has none.
    static func character(for keyCode: UInt32) -> String? {
        guard keyCode <= PanelShortcutSetting.maxKeyCode,
              let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var deadKeyState: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = layoutData.withUnsafeBytes { raw -> OSStatus in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(
                layout,
                UInt16(keyCode),
                UInt16(kUCKeyActionDisplay),
                0,
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                characters.count,
                &length,
                &characters
            )
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }

    /// `binding` with its label taken from the current layout.
    static func relabel(_ binding: ShortcutBinding) -> ShortcutBinding {
        binding.relabeled(character(for: binding.keyCode))
    }
}
