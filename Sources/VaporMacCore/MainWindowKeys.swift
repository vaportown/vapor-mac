// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// What a key press in the main window means. Kept apart from AppKit so the rules can be
/// tested: which keys belong to a text field, which to the list, and which work anywhere.
public enum MainWindowKeys {
    public enum Pane: Sendable, Equatable {
        case settings
        case pool
        case forum
        case apps
        case mission
        case sessions
        case newSession
    }

    public struct Context: Sendable, Equatable {
        public var pane: Pane
        /// A text field or the prompt holds the keyboard.
        public var isTyping: Bool
        public var isFilterFocused: Bool
        public var isComposerFocused: Bool
        public var hasSelection: Bool
        public var hasPendingSelection: Bool
        public var hasMissionSelection: Bool

        public init(
            pane: Pane,
            isTyping: Bool = false,
            isFilterFocused: Bool = false,
            isComposerFocused: Bool = false,
            hasSelection: Bool = true,
            hasPendingSelection: Bool = false,
            hasMissionSelection: Bool = false
        ) {
            self.pane = pane
            self.isTyping = isTyping
            self.isFilterFocused = isFilterFocused
            self.isComposerFocused = isComposerFocused
            self.hasSelection = hasSelection
            self.hasPendingSelection = hasPendingSelection
            self.hasMissionSelection = hasMissionSelection
        }
    }

    public enum Intent: Sendable, Equatable {
        case newSession
        case focusFilter
        case showSettings
        case showSessions
        case showPool
        case showExtensions
        case openSessionMenu
        case showForum
        case openBrowser
        case moveSelection(Int)
        /// Left and right in the grid; up and down are `moveSelection`, a row at a time.
        case moveSelectionAcross(Int)
        /// Command-Option with an arrow moves the selected cell.
        case moveCell(Direction)
        /// Command-Shift-R opens the selected session in Rex.
        case openSelected
        /// Return opens the selected session's panel at once and moves focus into it.
        case focusPanel
        case archiveSelected
        case togglePin
        case toggleArchive
        /// Command-Plus and Command-Minus change the size of the grid's cells.
        case changeDensity(Int)
        case fitSessions
        case dispatch
        case escape
    }

    public static let returnKey: UInt16 = 36
    public static let enterKey: UInt16 = 76
    public static let escapeKey: UInt16 = 53
    public static let deleteKey: UInt16 = 51
    public static let downArrow: UInt16 = 125
    public static let upArrow: UInt16 = 126
    public static let leftArrow: UInt16 = 123
    public static let rightArrow: UInt16 = 124

    public enum Direction: Sendable, Equatable { case left, right, up, down }

    private static func direction(_ keyCode: UInt16) -> Direction? {
        switch keyCode {
        case leftArrow: return .left
        case rightArrow: return .right
        case upArrow: return .up
        case downArrow: return .down
        default: return nil
        }
    }

    // spec[impl ui.action.check-before-repeat]
    /// After Tab the window may send. The prompt owns its own shortcut, and a
    /// search field must never send the draft behind it.
    public static func allowsWindowSend(isTyping: Bool, isComposerFocused: Bool) -> Bool {
        !isTyping && !isComposerFocused
    }

    /// The meaning of a key press, or `nil` when the key should go on to whatever holds
    /// the keyboard.
    public static func intent(
        keyCode: UInt16,
        characters: String,
        command: Bool,
        shift: Bool,
        option: Bool,
        control: Bool,
        context: Context
    ) -> Intent? {
        let key = characters.lowercased()
        let isReturn = keyCode == returnKey || keyCode == enterKey
        let plain = !command && !shift && !option && !control
        let commandOnly = command && !shift && !option && !control

        // The platform editor owns caret motion even if a shared key map
        // acquires a new binding. A result filter delegates only Up and Down.
        if plain, context.isTyping, let arrow = direction(keyCode),
           !context.isFilterFocused || context.isComposerFocused || arrow == .left || arrow == .right {
            return nil
        }

        // These AppKit actions belong to the editor/window and have no TUI equivalent.
        if command, shift, !option, !control, key == "b" { return .openBrowser }
        let sessionKeys = context.pane == .sessions && context.hasSelection && !context.isTyping
        let gridKeys = sessionKeys || (context.pane == .sessions && context.hasMissionSelection && !context.isTyping)
        if command, shift, !option, !control {
            if key == "r", sessionKeys { return .openSelected }
            if key == "a" { return .toggleArchive }
        }
        if command, option, !control, !shift, gridKeys, let direction = direction(keyCode) {
            return .moveCell(direction)
        }
        if !context.isTyping, context.pane == .sessions || context.pane == .newSession || context.pane == .mission {
            if command, !option, !control, key == "=" || key == "+" { return .changeDensity(1) }
            if commandOnly, key == "-" { return .changeDensity(-1) }
            if commandOnly, key == "0" { return .fitSessions }
        }
        if plain, context.pane == .sessions, !context.isTyping, keyCode == leftArrow || keyCode == rightArrow {
            return .moveSelectionAcross(keyCode == leftArrow ? -1 : 1)
        }
        if commandOnly {
            if key == "p", gridKeys { return .togglePin }
            if key == "f" { return .focusFilter }
            if key == "," { return .showSettings }
            if isReturn, context.pane == .newSession, !context.isFilterFocused,
               allowsWindowSend(isTyping: context.isTyping, isComposerFocused: context.isComposerFocused) {
                return .dispatch
            }
            if keyCode == deleteKey, context.pane == .sessions, context.hasSelection, !context.isTyping {
                return .archiveSelected
            }
        }
        guard plain || commandOnly else { return nil }
        let named: String
        switch keyCode {
        case returnKey, enterKey: named = "Enter"
        case escapeKey: named = "Esc"
        case downArrow: named = "Down"
        case upArrow: named = "Up"
        default: named = key
        }
        let mode: String
        if context.isFilterFocused { mode = "search" }
        else if context.isTyping { mode = "composer" }
        else { mode = "normal" }

        #if canImport(VaporCoreBindings)
        guard let resolved = SurfaceKeyBinding.resolve(key: named, mode: mode, command: command) else { return nil }
        let (action, tab) = (resolved.intent, resolved.arg)
        #else
        let (action, tab) = portableResolution(key: named, mode: mode, command: command)
        #endif
        if action == "dismiss" { return .escape }
        guard command || context.pane == .sessions else { return nil }
        switch action {
        case "open_search": return .focusFilter
        case "open_composer": return .newSession
        case "switch_tab":
            switch tab {
            case "sessions": return .showSessions
            case "pool": return .showPool
            case "forum": return .showForum
            case "plugins": return .showExtensions
            default: return nil
            }
        case "open_context_menu" where context.hasSelection || context.hasMissionSelection: return .openSessionMenu
        case "select_next": return .moveSelection(1)
        case "select_prev": return .moveSelection(-1)
        case "confirm" where plain && (context.hasSelection || context.hasPendingSelection || context.hasMissionSelection)
            && (mode == "search" || mode == "normal"): return .focusPanel
        default: return nil
        }
    }

    #if !canImport(VaporCoreBindings)
    // The Linux package has no Apple XCFramework. Keep its Foundation-only test client usable.
    private static func portableResolution(key: String, mode: String, command: Bool) -> (String, String?) {
        let tabs = ["1": "sessions", "2": "pool", "3": "forum", "4": "plugins"]
        if command || mode == "normal", let tab = tabs[key] { return ("switch_tab", tab) }
        if command {
            return (["k": "open_search", "n": "open_composer"][key] ?? "noop", nil)
        }
        if key == "Esc" { return ("dismiss", nil) }
        if key == "Enter" { return ("confirm", nil) }
        if mode == "search" || mode == "normal" {
            if key == "Up" { return ("select_prev", nil) }
            if key == "Down" { return ("select_next", nil) }
        }
        let normal = ["j": "select_next", "k": "select_prev", "/": "open_search", ".": "open_context_menu",
                      "n": "open_composer"]
        return (mode == "normal" ? (normal[key] ?? "noop") : "noop", nil)
    }
    #endif
}
