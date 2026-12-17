// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

extension EventModifiers {
    // Arrow keys can carry function and keypad flags on a hardware keyboard.
    var selectionModifiers: Self { intersection([.command, .option, .control, .shift]) }
}

enum VaporSelectorKeys {
    /// Segments follow the visual direction. Endpoints stay put, unlike a wrapping menu.
    static func index(_ key: KeyEquivalent, from current: Int?, count: Int, rtl: Bool) -> Int? {
        guard count > 0 else { return nil }
        switch key {
        case .home: return 0
        case .end: return count - 1
        case .leftArrow, .rightArrow:
            let forward = (key == .rightArrow) != rtl
            guard let current else { return forward ? 0 : count - 1 }
            return min(count - 1, max(0, current + (forward ? 1 : -1)))
        default: return nil
        }
    }
}

public extension View {
    /// A trigger is reachable by Tab, even when its label is only an icon.
    func vaporMenuKeys(_ coordinator: VaporOverlayCoordinator, open: @escaping @MainActor () -> Void) -> some View {
        modifier(VaporSelectorFocus(menu: coordinator) { key in
            guard [.downArrow, .upArrow, .space, .return].contains(key) else { return false }
            open()
            return true
        })
    }
}

struct VaporSelectorFocus: ViewModifier {
    var menu: VaporOverlayCoordinator?
    let keyDown: @MainActor (KeyEquivalent) -> Bool
    @Environment(VaporOverlayCoordinator.self) private var window: VaporOverlayCoordinator?
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool
    @State private var id = UUID()

    private var owner: VaporOverlayCoordinator? { menu ?? window }

    func body(content: Content) -> some View {
        content
            .focusable(enabled)
            .focused($focused)
            .focusEffectDisabled()
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.accent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: focused) { _, value in owner?.selectorFocus(id, active: value) }
            .onDisappear { owner?.selectorFocus(id, active: false) }
            .onKeyPress { key in
                guard focused, enabled, owner?.isMenuOpen != true,
                      key.modifiers.selectionModifiers.isEmpty else { return .ignored }
                if menu != nil, key.phase == .repeat { return .ignored }
                guard keyDown(key.key) else { return .ignored }
                if let menu, menu.isMenuOpen {
                    let binding = $focused
                    menu.restoreTrigger = { binding.wrappedValue = true }
                }
                return .handled
            }
    }
}

/// Only move focus here. Activating the focused button still goes through
/// the same draft check as a tap. Removed or disabled items are never targets.
// spec[impl ui.focus.navigation] spec[impl ui.focus.touch]
package struct PanelChoice {
    let id: String
    let enabledIDs: [String]
    let axis: Axis
    let focus: FocusState<String?>.Binding

    static func height(touch: Bool, compact: CGFloat) -> CGFloat {
        touch ? max(44, compact) : compact
    }

    static func rowHeight(_ compact: CGFloat) -> CGFloat {
        #if os(iOS)
        height(touch: true, compact: compact)
        #else
        height(touch: false, compact: compact)
        #endif
    }

    enum Response: Equatable { case ignore, consume, activate, move(String) }

    static func response(_ key: KeyEquivalent, from id: String, in ids: [String],
                         axis: Axis, rtl: Bool, modifiers: EventModifiers, repeated: Bool,
                         active: Bool, menuOpen: Bool) -> Response {
        guard active, !menuOpen, modifiers.selectionModifiers.isEmpty, ids.contains(id) else { return .ignore }
        if key == .return || key == .space { return repeated ? .consume : .activate }
        guard let next = destination(key, from: id, in: ids, axis: axis, rtl: rtl) else { return .ignore }
        return next == id ? .consume : .move(next)
    }

    package static func destination(_ key: KeyEquivalent, from id: String, in ids: [String],
                                    axis: Axis, rtl: Bool) -> String? {
        guard let current = ids.firstIndex(of: id) else { return nil }
        let direction: KeyEquivalent
        switch (axis, key) {
        case (.vertical, .upArrow): direction = .leftArrow
        case (.vertical, .downArrow): direction = .rightArrow
        case (.vertical, .leftArrow), (.vertical, .rightArrow): return nil
        default: direction = key
        }
        guard let index = VaporSelectorKeys.index(direction, from: current, count: ids.count,
                                                  rtl: axis == .horizontal && rtl) else { return nil }
        return ids[index]
    }
}

struct PanelChoiceFocus: ViewModifier {
    let choice: PanelChoice
    let activate: @MainActor () -> Void
    @Environment(VaporOverlayCoordinator.self) private var owner: VaporOverlayCoordinator?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.layoutDirection) private var direction
    @State private var token = UUID()

    func body(content: Content) -> some View {
        let focused = enabled && choice.focus.wrappedValue == choice.id
        content
            .focusable(enabled)
            .focused(choice.focus, equals: choice.id)
            .focusEffectDisabled()
            .overlay {
                if focused {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.accent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: focused, initial: true) { _, active in owner?.selectorFocus(token, active: active) }
            .onDisappear { owner?.selectorFocus(token, active: false) }
            .onKeyPress { press in
                switch PanelChoice.response(press.key, from: choice.id, in: choice.enabledIDs,
                                            axis: choice.axis, rtl: direction == .rightToLeft,
                                            modifiers: press.modifiers, repeated: press.phase == .repeat,
                                            active: focused, menuOpen: owner?.isMenuOpen == true) {
                case .ignore: return .ignored
                case .consume: break
                case .activate: activate()
                case .move(let id): choice.focus.wrappedValue = id
                }
                return .handled
            }
    }
}
