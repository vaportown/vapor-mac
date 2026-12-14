// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Use the same leading-edge gesture for session details and local apps.
struct VaporBackSwipe: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    let width: CGFloat
    let perform: @MainActor () -> Void

    init(width: CGFloat, perform: @escaping @MainActor () -> Void) {
        self.width = width
        self.perform = perform
    }

    // spec[impl ui.navigation.compact-detail]
    static func matches(width: CGFloat, startX: CGFloat, translation: CGSize, direction: LayoutDirection) -> Bool {
        let rtl = direction == .rightToLeft
        let edge = rtl ? width - startX : startX
        let inward = rtl ? -translation.width : translation.width
        return (0...24).contains(edge) && inward >= 70 && inward > abs(translation.height) * 2
    }

    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { drag in
            if Self.matches(width: width, startX: drag.startLocation.x, translation: drag.translation, direction: direction) {
                perform()
            }
        })
    }
}

public extension View {
    func vaporBackSwipe(width: CGFloat, perform: @escaping @MainActor () -> Void) -> some View {
        modifier(VaporBackSwipe(width: width, perform: perform))
    }
}
