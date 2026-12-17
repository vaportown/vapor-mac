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
