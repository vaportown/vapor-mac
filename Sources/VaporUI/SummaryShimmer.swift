// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// A reader can defer another highlight until a pending notice finishes its
/// single pass. The notice itself can outlive the animation.
public struct SummaryHighlightActive: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// spec[impl summary.pending.original] spec[impl summary.pending.accessible] spec[impl ui.motion.reduced]
/// The words stay still and retain their original contrast. Only the highlight
/// moves. Its lifetime ends immediately if the motion setting changes.
public struct SummaryShimmer: ViewModifier {
    private let active: Bool
    private let repeats: Bool
    private var motion = VaporMotion.Activity()

    public init(active: Bool, repeats: Bool = true) {
        self.active = active
        self.repeats = repeats
    }

    public func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if active, let pass = motion.pass {
                Highlight(pass: pass, repeats: repeats)
                    .frame(height: 1)
                    .offset(y: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private struct Highlight: View {
        let pass: Animation
        let repeats: Bool
        @State private var moved = false
        @State private var finished = false
        var body: some View {
            GeometryReader { size in
                LinearGradient(colors: [.clear, VaporTheme.ink.opacity(0.38), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: size.size.width * VaporMotion.activityBand)
                    .offset(x: size.size.width * (moved ? 1 : -VaporMotion.activityBand))
                    .onAppear {
                        if repeats {
                            withAnimation(pass.repeatForever(autoreverses: false)) { moved = true }
                        } else {
                            withAnimation(pass, completionCriteria: .removed) { moved = true } completion: { finished = true }
                        }
                    }
            }
            .clipped()
            .preference(key: SummaryHighlightActive.self, value: !finished)
        }
    }
}
