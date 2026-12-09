import Foundation

/// The composer's own key map: keys that act only while a Vapor composer has the keyboard.
/// None of them is a global shortcut.
public enum ComposerKeys {
    public struct Binding: Sendable, Equatable {
        /// The binding's stable name, as the terminal's key maps name theirs.
        public var id: String
        /// The ANSI virtual key code (`kVK_ANSI_C` is 0x08).
        public var keyCode: UInt16
        public var key: String
        public var command: Bool
        public var shift: Bool
        public var option: Bool
        public var control: Bool

        /// The binding as Vapor writes it, made from the keys it listens for.
        public var chord: KeyChord {
            var modifiers: ShortcutModifiers = []
            if command { modifiers.insert(.command) }
            if control { modifiers.insert(.control) }
            if option { modifiers.insert(.option) }
            if shift { modifiers.insert(.shift) }
            return KeyChord(modifiers, key.uppercased())
        }
    }

    public enum Intent: Sendable, Equatable {
        /// Start, pause, or resume dictation.
        case speechToggle
    }

    /// Command-Shift-C toggles dictation while a composer has focus.
    public static let speechToggle = Binding(
        id: "speech.toggle", keyCode: 0x08, key: "c",
        command: true, shift: true, option: false, control: false
    )

    public static let all: [Binding] = [speechToggle]

    /// The meaning of a key press in a composer, or nil to let it go on.
    ///
    /// - Parameters:
    ///   - characters: the key's characters. Layouts that type another script while Command
    ///     is held fall back to the physical key.
    ///   - composerFocused: a Vapor composer is the first responder.
    ///   - hasMarkedText: an input method is composing; its keys are its own.
    public static func intent(
        keyCode: UInt16,
        characters: String,
        command: Bool,
        shift: Bool,
        option: Bool,
        control: Bool,
        composerFocused: Bool,
        hasMarkedText: Bool
    ) -> Intent? {
        guard composerFocused, !hasMarkedText else { return nil }
        for binding in all where binding.command == command && binding.shift == shift
            && binding.option == option && binding.control == control
        {
            let key = characters.lowercased()
            let latin = key.unicodeScalars.allSatisfy { $0.isASCII }
            if key == binding.key || ((key.isEmpty || !latin) && keyCode == binding.keyCode) {
                switch binding.id {
                case speechToggle.id: return .speechToggle
                default: return nil
                }
            }
        }
        return nil
    }

    /// Whether a plain key press changes the composer's text, so typing pauses listening.
    /// Command and Control chords, arrows, and function keys do not.
    public static func changesText(characters: String, command: Bool, control: Bool) -> Bool {
        guard !command, !control, let scalar = characters.unicodeScalars.first else { return false }
        // AppKit's function keys (arrows, Home, F1) sit in the private use range.
        if (0xF700...0xF8FF).contains(scalar.value) { return false }
        // Escape and Tab move focus or pause; Return and Delete edit the text.
        if scalar.value == 0x1B || scalar.value == 0x09 || scalar.value == 0x19 { return false }
        return true
    }
}
