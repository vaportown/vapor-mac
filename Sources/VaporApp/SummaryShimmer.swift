// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

/// spec[impl summary.pending.original] spec[impl summary.pending.accessible] spec[impl ui.motion.reduced]
/// The words stay still and retain their original contrast. Only the highlight
/// moves. Its lifetime ends immediately if the motion setting changes.
struct SummaryShimmer: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if active && !reduceMotion && NSApp?.activationPolicy() != .prohibited {
                Highlight()
                    .frame(height: 1)
                    .offset(y: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private struct Highlight: View {
        @State private var moved = false
        var body: some View {
            GeometryReader { size in
                LinearGradient(colors: [.clear, VaporTheme.ink.opacity(0.38), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: size.size.width * 0.55)
                    .offset(x: size.size.width * (moved ? 1 : -0.55))
                    .onAppear {
                        withAnimation(.linear(duration: 2.8).repeatForever(autoreverses: false)) { moved = true }
                    }
            }
            .clipped()
        }
    }
}
