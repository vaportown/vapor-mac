// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporUITokens

public typealias VaporAction = VaporUITokens.VaporAction
public typealias VaporActionPlacement = VaporUITokens.VaporActionPlacement

/// SwiftUI and the iPhone keyboard share the words and icon for each effect.
/// The caller chooses which actions to offer and checks intent at activation.
/// spec[impl ui.button.effect] spec[impl ui.button.icon] spec[impl ui.action.primary]
public struct VaporActionLabel: Sendable {
    public let action: VaporAction
    public let text: String?
    public let glyph: VaporGlyph?
    public let name: String
    public let hint: String
    public let tooltip: String
    public let isEnabled: Bool

    public init(_ action: VaporAction, at placement: VaporActionPlacement = .standard,
                target: String? = nil, hint: String? = nil, shortcut: KeyChord? = nil,
                disabledReason: String? = nil, glyphAvailable: Bool = VaporFontRegistry.isRegularAvailable) {
        self.action = action
        let style = action.style
        let form = style.presentation(at: placement)
        glyph = glyphAvailable && form != .label ? style.glyph.flatMap(VaporGlyph.init(actionGlyph:)) : nil
        text = form == .icon && glyph != nil ? nil : style.label
        name = target.map { style.label + " " + $0 } ?? style.label
        isEnabled = disabledReason == nil
        self.hint = disabledReason ?? (hint ?? style.hint) + (shortcut.map { " " + $0.spoken } ?? "")
        tooltip = disabledReason ?? shortcut?.labelling(name) ?? hint ?? name
    }

    public func variant(primary: VaporAction? = nil) -> VaporButtonVariant {
        if action.style.effect == .destructive { return .destructive }
        return isEnabled && primary == action && action.style.canEmphasize ? .inverted : .secondary
    }

    public static func sendPrompt(disabledReason: String?, hint: String? = nil) -> Self {
        Self(.send, target: "prompt", hint: hint, shortcut: VaporShortcut.dispatch, disabledReason: disabledReason)
    }

    /// The composer can lead to a review without launching a session.
    /// Give the keyboard and the header the same next action and reason.
    public static func promptAction(unconfirmed: Bool, sharing: Bool, disabledReason: String?) -> Self {
        guard unconfirmed || sharing else { return .sendPrompt(disabledReason: disabledReason) }
        let hint = unconfirmed ? "Check Sessions or confirm sending another copy."
            : "Review what you’ll share before sending."
        return Self(.review, target: unconfirmed ? "unconfirmed launch" : "shared content",
                    hint: hint, shortcut: VaporShortcut.dispatch, disabledReason: disabledReason)
    }

    @MainActor @ViewBuilder
    public func content(iconSize: CGFloat = 13) -> some View {
        if let glyph {
            HStack(spacing: 4) {
                VaporGlyphIcon(glyph: glyph, size: iconSize)
                    .flipsForRightToLeftLayoutDirection(action == .back)
                    .accessibilityHidden(true)
                if let text { Text(verbatim: text) }
            }
        } else {
            Text(verbatim: action.style.label)
        }
    }

    @MainActor
    public func button(iconSize: CGFloat = 13, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { content(iconSize: iconSize) }
            .disabled(!isEnabled)
            .accessibilityLabel(name)
            .accessibilityHint(hint)
            .help(tooltip)
    }

    #if os(macOS)
    @MainActor @ViewBuilder
    public func toolButton(side: CGFloat = 28, iconSize: CGFloat = 13, perform: @escaping () -> Void) -> some View {
        if text == nil {
            button(iconSize: iconSize, perform: perform).buttonStyle(VaporToolButtonStyle(side: side))
        } else {
            button(perform: perform).buttonStyle(VaporActionButtonStyle(compact: true))
        }
    }
    #endif
}

private extension VaporGlyph {
    init?(actionGlyph: String) {
        switch actionGlyph {
        case "add": self = .add
        case "archive": self = .archive
        case "attach": self = .add
        case "back": self = .chevronLeft
        case "clear", "close", "dismiss": self = .close
        case "copy": self = .copy
        case "details": self = .info
        case "edit": self = .edit
        case "menu": self = .ellipsis
        case "microphone": self = .mic
        case "pause": self = .pause
        case "refresh": self = .refresh
        case "search": self = .search
        case "send": self = .send
        case "settings": self = .gear
        default: return nil
        }
    }
}
