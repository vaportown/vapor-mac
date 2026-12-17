// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// How Vapor writes a keyboard shortcut, and the list of the app's shortcuts.
//
// The order is Command, Control, Option, Shift, then the key: ⌘⇧C. Every keycap, tooltip,
// menu hint and VoiceOver name is made here, so a shortcut reads the same wherever it is
// shown. `scripts/check-shortcut-notation.py` fails a modifier symbol typed in any other
// source file, and a shortcut written in another order anywhere.

/// One shortcut: modifiers and a key, written Command first.
public struct KeyChord: Hashable, Sendable {
    /// One keycap of a shortcut.
    public enum Cap: Hashable, Sendable {
        case command
        case control
        case option
        case shift
        /// The key itself, as its keycap is marked: "C", "↩", "Esc".
        case key(String)
    }

    public var modifiers: ShortcutModifiers
    /// The key as its keycap is marked: "C", "↩", "Esc".
    public var key: String
    /// The key as VoiceOver and prose name it: "C", "Return", "Escape".
    public var spokenKey: String

    public init(_ modifiers: ShortcutModifiers = [], _ key: String, spoken: String? = nil) {
        self.modifiers = modifiers.intersection(.all)
        self.key = key
        self.spokenKey = spoken ?? key
    }

    /// The keycaps in the order they are shown.
    public var caps: [Cap] { modifiers.caps + [.key(key)] }

    /// `⌘⇧C`.
    public var symbols: String { modifiers.symbols + key }

    /// `Command-Shift-C`.
    public var spoken: String { (modifiers.names + [spokenKey]).joined(separator: "-") }

    /// An action with its shortcut, for a tooltip.
    public func labelling(_ action: String) -> String { "\(action) (\(symbols))" }
}

extension ShortcutModifiers {
    /// Each modifier with its keycap, symbol and name, in the order Vapor writes them.
    private static let written: [(modifier: ShortcutModifiers, cap: KeyChord.Cap, symbol: String, name: String)] = [
        (.command, .command, "⌘", "Command"),
        (.control, .control, "⌃", "Control"),
        (.option, .option, "⌥", "Option"),
        (.shift, .shift, "⇧", "Shift"),
    ]

    var caps: [KeyChord.Cap] { Self.written.filter { contains($0.modifier) }.map(\.cap) }

    /// `⌘⇧`: Command first.
    public var symbols: String { Self.written.filter { contains($0.modifier) }.map(\.symbol).joined() }

    /// Spelled-out names, for VoiceOver and prose: Command first.
    public var names: [String] { Self.written.filter { contains($0.modifier) }.map(\.name) }
}

extension KeyChord.Cap {
    /// The cap as text, for a place that cannot draw keycaps.
    public var symbol: String {
        switch self {
        case .command: return ShortcutModifiers.command.symbols
        case .control: return ShortcutModifiers.control.symbols
        case .option: return ShortcutModifiers.option.symbols
        case .shift: return ShortcutModifiers.shift.symbols
        case .key(let key): return key
        }
    }
}

extension ShortcutBinding {
    /// The binding as Vapor writes it, with the key's label from the keyboard layout.
    public var chord: KeyChord {
        KeyChord(modifiers, key, spoken: ShortcutKeys.spokenName(for: keyCode, label: key))
    }
}

extension ComposerKeys.Binding {
    /// The binding as Vapor writes it, made from the keys the composer listens for.
    public var chord: KeyChord {
        var modifiers: ShortcutModifiers = []
        if command { modifiers.insert(.command) }
        if control { modifiers.insert(.control) }
        if option { modifiers.insert(.option) }
        if shift { modifiers.insert(.shift) }
        return KeyChord(modifiers, key.uppercased())
    }
}

/// What the dictation control says about its shortcut. The rest of its words are in the
/// speech module, which has no shortcut list.
extension SpeechControlWords {
    public static let shortcutSpoken = VaporShortcut.dictate.spoken
    public static let idleTooltip = "\(VaporShortcut.dictate.labelling("Dictate")). Hold Right Option to talk."
    /// After a microphone grant whose start could not go ahead.
    public static let accessGranted = "Microphone access is on. Press \(VaporShortcut.dictate.symbols) to dictate."
    /// The window never came on screen in time for the microphone to open.
    public static let windowNotShown = "Dictation did not start: the window was not on screen. Press \(VaporShortcut.dictate.symbols) to try again."
}

/// The app's shortcuts. A view names one from here instead of typing its symbols.
public enum VaporShortcut {
    // MARK: Anywhere

    /// An opt-in shortcut. Opening hints use the person’s current binding.
    public static let suggestedPanel = ShortcutBinding.suggested.chord

    /// The original Command-Shift-V chord for source compatibility. It cannot tell
    /// whether a person has enabled a shortcut or which keys they chose.
    @available(*, deprecated, message: "Use PanelShortcutState.openingChord for the active shortcut or VaporShortcut.suggestedPanel for the suggestion.")
    public static let openPanel = ShortcutBinding.default.chord

    // MARK: The prompt

    public static let dispatch = KeyChord(.command, "↩", spoken: "Return")
    public static let modelPicker = KeyChord(.command, "/", spoken: "Slash")
    public static let toggleUltra = KeyChord(.command, ".", spoken: "Period")
    /// Starts, pauses and resumes dictation while a prompt has the keyboard: the keys the
    /// composer listens for, so the label cannot say another.
    public static let dictate = ComposerKeys.speechToggle.chord
    public static let escape = KeyChord([], "Esc", spoken: "Escape")
    /// The Option key alone, held to talk.
    public static let optionKey = ShortcutModifiers.option.symbols

    // MARK: The panel and the main window

    /// Opens the main window from the panel.
    public static let openApp = KeyChord(.command, "O")
    public static let browser = KeyChord([.command, .shift], "B")
    public static let settings = KeyChord(.command, ",", spoken: "Comma")
    public static let newSession = KeyChord(.command, "N")
    public static let filter = KeyChord(.command, "K")
    public static let forum = KeyChord(.command, "3")
    public static let fieldPanel = KeyChord(.command, "J")
    public static let showArchived = KeyChord([.command, .shift], "A")
    public static let zoomIn = KeyChord(.command, "+", spoken: "Plus")
    public static let zoomOut = KeyChord(.command, "−", spoken: "Minus")
    public static let fitSessions = KeyChord(.command, "0", spoken: "Zero")

    // MARK: A selected session

    public static let openInRex = KeyChord([.command, .shift], "R")
    public static let pin = KeyChord(.command, "P")
    public static let archive = KeyChord(.command, "⌫", spoken: "Delete")
    public static let moveEarlier = KeyChord([.command, .option], "←", spoken: "Left Arrow")
    public static let moveLater = KeyChord([.command, .option], "→", spoken: "Right Arrow")
    public static let previous = KeyChord([], "←", spoken: "Left Arrow")
    public static let next = KeyChord([], "→", spoken: "Right Arrow")
    /// A click with Option held, as a menu row's hint.
    public static let optionClick = "\(optionKey)-click"
}
