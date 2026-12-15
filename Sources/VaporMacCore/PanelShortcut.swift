// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// The global shortcut that opens the menu bar panel: the stored value, how it reads on
// screen, which key presses the recorder accepts, and what happens when macOS refuses to
// register it. Kept apart from Carbon and AppKit so the rules can be tested on Linux.

/// Modifier keys of a global shortcut. Raw values are Carbon's `cmdKey`, `shiftKey`,
/// `optionKey`, and `controlKey` masks, so a binding passes straight to
/// `RegisterEventHotKey`.
public struct ShortcutModifiers: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let command = ShortcutModifiers(rawValue: 1 << 8)
    public static let shift = ShortcutModifiers(rawValue: 1 << 9)
    public static let option = ShortcutModifiers(rawValue: 1 << 11)
    public static let control = ShortcutModifiers(rawValue: 1 << 12)

    public static let all: ShortcutModifiers = [.control, .option, .shift, .command]
}

/// One key plus modifiers. Carbon identifies the shortcut by `keyCode` and `modifiers`
/// alone. The keycap and app shortcut warnings use the keyboard layout’s label.
public struct ShortcutBinding: Hashable, Sendable, Codable {
    /// A Carbon virtual key code (`kVK_*`).
    public var keyCode: UInt32
    public var modifiers: ShortcutModifiers
    public var key: String

    /// The longest label kept from a typed character. Anything longer falls back to the
    /// key's US-layout label.
    public static let maxLabelLength = 3

    /// - Parameter key: a label for the key, such as the character it types. Keys that type
    ///   nothing visible use their own label, and an empty, control, or overlong label is
    ///   replaced by the US-layout label.
    public init(keyCode: UInt32, modifiers: ShortcutModifiers, key: String? = nil) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(.all)
        self.key = Self.label(for: keyCode, proposed: key)
    }

    private static func label(for keyCode: UInt32, proposed: String?) -> String {
        let fallback = ShortcutKeys.label(for: keyCode)
        guard !ShortcutKeys.hasFixedLabel(keyCode),
              let proposed = proposed?.trimmingCharacters(in: .whitespacesAndNewlines),
              !proposed.isEmpty, proposed.count <= maxLabelLength,
              !proposed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return fallback }
        // "ß" uppercases to "SS"; keep the typed form when uppercasing changes its length.
        let upper = proposed.uppercased()
        return upper.count == proposed.count ? upper : proposed
    }

    /// Whether the two press the same keys, whatever their labels.
    public func sameKeys(as other: ShortcutBinding?) -> Bool {
        guard let other else { return false }
        return keyCode == other.keyCode && modifiers == other.modifiers
    }

    /// The same keys with a label from the current keyboard layout.
    public func relabeled(_ label: String?) -> ShortcutBinding {
        ShortcutBinding(keyCode: keyCode, modifiers: modifiers, key: label)
    }

    // spec[impl onboarding.shortcut.suggestion]
    public static let suggested = ShortcutBinding(keyCode: ShortcutKeys.space, modifiers: [.option])

    /// The original Command-Shift-V binding, retained for callers that request it explicitly.
    /// The panel starts with no binding unless the person saved one.
    @available(*, deprecated, message: "Use PanelShortcutSetting.default at startup or ShortcutBinding.suggested for an opt-in choice.")
    public static let `default` = ShortcutBinding(keyCode: ShortcutKeys.v, modifiers: [.command, .shift])

    /// The binding's symbols, Command first. `KeyChord` writes them.
    public var displayString: String { chord.symbols }

    /// The binding's spoken name, Command first.
    public var spokenName: String { chord.spoken }
}

/// The shortcut can be off or bound to a key combination.
public enum PanelShortcutSetting: Hashable, Sendable {
    case binding(ShortcutBinding)
    case off

    // spec[impl onboarding.shortcut.default+2] spec[impl onboarding.shortcut.launcher]
    public static let `default` = PanelShortcutSetting.off
    public static let suggested = PanelShortcutSetting.binding(.suggested)

    /// The user defaults key. The version suffix lets a later encoding move to a new key
    /// without misreading this one.
    public static let defaultsKey = "vapor.shortcut.openPanel.v1"

    public var binding: ShortcutBinding? {
        if case .binding(let binding) = self { return binding }
        return nil
    }

    private struct Stored: Codable {
        var off: Bool?
        var keyCode: UInt32?
        var modifiers: UInt32?
        var display: String?
    }

    /// Carbon virtual key codes run from 0 to 0x7F.
    public static let maxKeyCode: UInt32 = 0x7F

    /// JSON with the key code, the Carbon modifier mask, and the display string, or
    /// `{"off":true}`. The display string is written for people reading the defaults;
    /// decoding ignores it and labels the key again.
    public func encoded() -> Data {
        let stored: Stored
        switch self {
        case .off:
            stored = Stored(off: true)
        case .binding(let binding):
            stored = Stored(
                keyCode: binding.keyCode,
                modifiers: binding.modifiers.rawValue,
                display: binding.displayString
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(stored)) ?? Data()
    }

    /// The stored setting, or `nil` when nothing usable is stored: the caller then uses
    /// the menu bar alone. A stored binding with no Command, Control, or Option, a modifier key
    /// as its key, or a key code above 0x7F is unusable. The label is the US-layout one;
    /// the app relabels it for the current layout.
    public static func decode(_ data: Data?) -> PanelShortcutSetting? {
        guard let data, data.count <= 1024,
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        if stored.off == true { return .off }
        guard let keyCode = stored.keyCode, keyCode <= maxKeyCode, let mask = stored.modifiers,
              ShortcutModifiers(rawValue: mask).isSubset(of: .all) else { return nil }
        let binding = ShortcutBinding(keyCode: keyCode, modifiers: ShortcutModifiers(rawValue: mask))
        guard ShortcutRecorder.hasRequiredModifier(binding.modifiers),
              !ShortcutKeys.isModifierKey(binding.keyCode) else { return nil }
        return .binding(binding)
    }
}

/// Carbon virtual key codes and the labels Vapor shows for them.
public enum ShortcutKeys {
    public static let v: UInt32 = 0x09
    public static let escape: UInt32 = 0x35
    public static let delete: UInt32 = 0x33
    public static let space: UInt32 = 0x31
    public static let tab: UInt32 = 0x30

    /// Command, Shift, Caps Lock, Option, Control (left and right), and Function. A press
    /// of one of these alone is not a shortcut.
    public static func isModifierKey(_ keyCode: UInt32) -> Bool {
        (0x36...0x3F).contains(keyCode)
    }

    private static let labels: [UInt32: String] = [
        0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H", 0x05: "G", 0x06: "Z", 0x07: "X",
        0x08: "C", 0x09: "V", 0x0B: "B", 0x0C: "Q", 0x0D: "W", 0x0E: "E", 0x0F: "R", 0x10: "Y",
        0x11: "T", 0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
        0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0", 0x1E: "]", 0x1F: "O", 0x20: "U",
        0x21: "[", 0x22: "I", 0x23: "P", 0x25: "L", 0x26: "J", 0x27: "'", 0x28: "K", 0x29: ";",
        0x2A: "\\", 0x2B: ",", 0x2C: "/", 0x2D: "N", 0x2E: "M", 0x2F: ".", 0x32: "`",
        0x24: "↩", 0x30: "⇥", 0x31: "Space", 0x33: "⌫", 0x35: "Esc", 0x4C: "⌤", 0x75: "⌦",
        0x73: "↖", 0x77: "↘", 0x74: "⇞", 0x79: "⇟", 0x7B: "←", 0x7C: "→", 0x7D: "↓", 0x7E: "↑",
        0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6", 0x62: "F7",
        0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12", 0x69: "F13", 0x6B: "F14",
        0x71: "F15", 0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19", 0x5A: "F20",
    ]

    private static let spoken: [UInt32: String] = [
        0x24: "Return", 0x30: "Tab", 0x31: "Space", 0x33: "Delete", 0x35: "Escape", 0x4C: "Enter",
        0x75: "Forward Delete", 0x73: "Home", 0x77: "End", 0x74: "Page Up", 0x79: "Page Down",
        0x7B: "Left Arrow", 0x7C: "Right Arrow", 0x7D: "Down Arrow", 0x7E: "Up Arrow",
    ]

    /// Keys whose label comes from this table rather than from the typed character, because
    /// they type nothing or something invisible.
    public static func hasFixedLabel(_ keyCode: UInt32) -> Bool {
        spoken[keyCode] != nil || functionKeys.contains(keyCode)
    }

    private static let functionKeys: Set<UInt32> = [
        0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D,
        0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A,
    ]

    /// The US-layout label, or the key code itself for a key with no known label.
    public static func label(for keyCode: UInt32) -> String {
        labels[keyCode] ?? "Key \(keyCode)"
    }

    static func spokenName(for keyCode: UInt32, label: String) -> String {
        spoken[keyCode] ?? label
    }
}

/// What the recorder does with one key press.
public enum ShortcutRecorder {
    public enum Outcome: Hashable, Sendable {
        /// Keep listening: the press was a modifier key on its own.
        case waiting
        /// Stop recording and keep the current shortcut.
        case cancel
        /// Refuse the press and say why.
        case rejected(Rejection)
        /// Ask before taking a shortcut used by macOS or another app.
        case confirmReserved(ShortcutBinding, ReservedShortcut)
        /// Use it.
        case accept(ShortcutBinding)
    }

    public enum Rejection: Hashable, Sendable {
        /// Shift alone, or no modifier: it would fire while typing.
        case needsModifier(ShortcutBinding)

        public var message: String {
            switch self {
            case .needsModifier(let binding):
                return "\(binding.displayString) has no Command, Control, or Option key. Add one so the shortcut can't fire while you type."
            }
        }
    }

    /// A global shortcut needs Command, Control, or Option. Shift alone would capture a
    /// capital letter in every app.
    public static func hasRequiredModifier(_ modifiers: ShortcutModifiers) -> Bool {
        !modifiers.isDisjoint(with: [.command, .control, .option])
    }

    /// - Parameters:
    ///   - keyCode: the Carbon virtual key code of the press.
    ///   - modifiers: the modifiers held.
    ///   - character: the key's character with no modifiers applied, for the label.
    public static func interpret(keyCode: UInt32, modifiers: ShortcutModifiers, character: String?) -> Outcome {
        let modifiers = modifiers.intersection(.all)
        if ShortcutKeys.isModifierKey(keyCode) { return .waiting }
        if keyCode == ShortcutKeys.escape, modifiers.isEmpty { return .cancel }
        guard keyCode <= PanelShortcutSetting.maxKeyCode else { return .waiting }
        let binding = ShortcutBinding(keyCode: keyCode, modifiers: modifiers, key: character)
        guard hasRequiredModifier(modifiers) else { return .rejected(.needsModifier(binding)) }
        if let reserved = ReservedShortcut.match(binding) { return .confirmReserved(binding, reserved) }
        return .accept(binding)
    }
}

/// A shortcut that macOS or other apps use. The recorder asks before
/// taking one, because a global shortcut takes the keys away from every other app.
public struct ReservedShortcut: Hashable, Sendable {
    public enum Owner: Hashable, Sendable {
        case macOS
        case apps
        /// Vapor's own key inside its composer.
        case vapor
    }

    public var keyCode: UInt32
    public var modifiers: ShortcutModifiers
    public var owner: Owner
    /// What the keys do today, in sentence case: "Spotlight", "Copy".
    public var purpose: String

    public func warning(for binding: ShortcutBinding) -> String {
        switch owner {
        case .macOS:
            return "macOS uses \(binding.displayString) for \(purpose). Use it for Vapor anyway?"
        case .apps:
            return "Other apps use \(binding.displayString) for \(purpose). Use it for Vapor instead?"
        case .vapor:
            return "Vapor uses \(binding.displayString) for \(purpose). As the panel shortcut it would open the panel instead, in every app. Use it anyway?"
        }
    }

    public static func match(_ binding: ShortcutBinding) -> ReservedShortcut? {
        all.first { reserved in
            guard reserved.modifiers == binding.modifiers else { return false }
            // App commands follow the recorded letter. ShortcutBinding supplies the
            // US label when the layout has none. System shortcuts keep their key codes.
            if reserved.owner == .apps {
                return binding.key == ShortcutKeys.label(for: reserved.keyCode)
            }
            return reserved.keyCode == binding.keyCode
        }
    }

    private static func entry(_ keyCode: UInt32, _ modifiers: ShortcutModifiers, _ owner: Owner, _ purpose: String) -> ReservedShortcut {
        ReservedShortcut(keyCode: keyCode, modifiers: modifiers, owner: owner, purpose: purpose)
    }

    public static let all: [ReservedShortcut] = [
        entry(0x31, [.command], .macOS, "Spotlight"),
        entry(0x31, [.command, .option], .macOS, "Finder search"),
        entry(0x31, [.control], .macOS, "switching input sources"),
        entry(0x31, [.control, .option], .macOS, "switching input sources"),
        entry(0x30, [.command], .macOS, "switching apps"),
        entry(0x30, [.command, .shift], .macOS, "switching apps"),
        entry(0x32, [.command], .macOS, "switching windows"),
        entry(0x14, [.command, .shift], .macOS, "screenshots"),
        entry(0x15, [.command, .shift], .macOS, "screenshots"),
        entry(0x17, [.command, .shift], .macOS, "screenshots"),
        entry(0x14, [.command, .shift, .control], .macOS, "screenshots"),
        entry(0x15, [.command, .shift, .control], .macOS, "screenshots"),
        entry(0x35, [.command, .option], .macOS, "Force Quit"),
        entry(0x0C, [.command, .control], .macOS, "Lock Screen"),
        entry(0x0C, [.command, .shift], .macOS, "Log Out"),
        entry(0x02, [.command, .option], .macOS, "showing and hiding the Dock"),
        entry(0x03, [.command, .control], .macOS, "full screen"),
        entry(0x0C, [.command], .apps, "Quit"),
        entry(0x0D, [.command], .apps, "Close"),
        entry(0x04, [.command], .apps, "Hide"),
        entry(0x2E, [.command], .apps, "Minimize"),
        entry(0x08, [.command], .apps, "Copy"),
        entry(ShortcutKeys.v, [.command], .apps, "Paste"),
        entry(ShortcutKeys.v, [.command, .shift], .apps, "Paste without formatting"),
        entry(ShortcutKeys.v, [.command, .option, .shift], .apps, "Paste and Match Style"),
        entry(0x07, [.command], .apps, "Cut"),
        entry(0x06, [.command], .apps, "Undo"),
        entry(0x06, [.command, .shift], .apps, "Redo"),
        entry(0x00, [.command], .apps, "Select All"),
        entry(0x01, [.command], .apps, "Save"),
        entry(0x2D, [.command], .apps, "New"),
        entry(0x1F, [.command], .apps, "Open"),
        entry(0x23, [.command], .apps, "Print"),
        entry(0x03, [.command], .apps, "Find"),
        entry(0x11, [.command], .apps, "New Tab"),
        entry(0x2B, [.command], .apps, "Settings"),
        // The composer's dictation key. Vapor never registers it as a global shortcut.
        entry(0x08, [.command, .shift], .vapor, "dictation in the prompt"),
    ]
}

/// Why macOS refused a registration.
public enum ShortcutRegistrationFailure: Hashable, Sendable {
    /// `eventHotKeyExistsErr`: this process already holds the same keys.
    case inUse
    /// macOS rejected the key or modifier combination (`eventHotKeyInvalidErr`).
    case invalid
    /// The app could not listen for shortcuts at all.
    case unavailable
    case status(Int32)

    public static let eventHotKeyExistsErr: Int32 = -9878
    public static let eventHotKeyInvalidErr: Int32 = -9879

    public init(status: Int32) {
        switch status {
        case Self.eventHotKeyExistsErr: self = .inUse
        case Self.eventHotKeyInvalidErr: self = .invalid
        default: self = .status(status)
        }
    }

    /// For the flight recorder. Interface copy does not guess at the cause: Carbon
    /// reports `eventHotKeyExistsErr` for keys this process already holds, and another
    /// app holding the same keys does not make registration fail.
    public var logDescription: String {
        switch self {
        case .inUse: return "eventHotKeyExistsErr"
        case .invalid: return "eventHotKeyInvalidErr"
        case .unavailable: return "handler_unavailable"
        case .status(let status): return "status \(status)"
        }
    }
}

/// The shortcut Vapor tried to register and could not, and the one that kept working.
public struct PanelShortcutFailure: Hashable, Sendable {
    public var attempted: ShortcutBinding
    public var reason: ShortcutRegistrationFailure
    /// The shortcut that stays registered, or `nil` when none is.
    public var kept: ShortcutBinding?

    public init(attempted: ShortcutBinding, reason: ShortcutRegistrationFailure, kept: ShortcutBinding?) {
        self.attempted = attempted
        self.reason = reason
        self.kept = kept
    }

    public var message: String {
        if let kept {
            return "Vapor couldn't register \(attempted.displayString), so it kept \(kept.displayString)."
        }
        return "Vapor couldn't register \(attempted.displayString). Record a different shortcut, or click the menu bar icon to open Vapor."
    }
}

/// The shortcut setting and what is registered with macOS.
public struct PanelShortcutState: Hashable, Sendable {
    /// What is stored. It changes only when a requested setting takes effect.
    public var setting: PanelShortcutSetting
    /// What macOS has registered at the moment.
    public var active: ShortcutBinding?
    public var failure: PanelShortcutFailure?

    public init(setting: PanelShortcutSetting, active: ShortcutBinding? = nil, failure: PanelShortcutFailure? = nil) {
        self.setting = setting
        self.active = active
        self.failure = failure
    }

    /// The binding interface copy names: the working one, else the stored one.
    public var shownBinding: ShortcutBinding? { active ?? setting.binding }

    /// Onboarding and the prompt only teach keys that can open the panel.
    public var openingChord: KeyChord? {
        if failure != nil, active == nil { return nil }
        return shownBinding?.chord
    }

    // spec[impl onboarding.shortcut.failure+3]
    /// Apply a setting. `replace` registers a binding in place of the active one and must
    /// leave the active one registered when it fails; `clear` unregisters everything.
    ///
    /// - A binding that registers becomes the setting and the active shortcut.
    /// - A binding that fails leaves the setting and the active shortcut unchanged and
    ///   records the failure, so the previous working shortcut keeps opening the panel.
    /// - `.off` unregisters and becomes the setting.
    public mutating func apply(
        _ requested: PanelShortcutSetting,
        replace: (ShortcutBinding) -> ShortcutRegistrationFailure?,
        clear: () -> Void
    ) {
        switch requested {
        case .off:
            clear()
            setting = .off
            active = nil
            failure = nil
        case .binding(let binding):
            if binding.sameKeys(as: active) {
                // Same keys, perhaps a new label: Carbon already holds them.
                setting = requested
                active = binding
                failure = nil
                return
            }
            if let reason = replace(binding) {
                failure = PanelShortcutFailure(attempted: binding, reason: reason, kept: active)
            } else {
                setting = requested
                active = binding
                failure = nil
            }
        }
    }
}

extension PanelShortcutState {
    /// The menu bar icon's tooltip: `base` and a line naming the shortcut that opens the
    /// panel, or the one that failed.
    public func toolTip(base: String) -> String {
        if let failure, active == nil {
            return "\(base)\nVapor couldn't register \(failure.attempted.displayString). Change it in Settings."
        }
        if let active {
            return "\(base)\nPress \(active.displayString) to open"
        }
        return base
    }
}
