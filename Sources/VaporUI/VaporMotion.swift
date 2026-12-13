// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Shared motion tokens and Reduce Motion helpers for Vapor UI controls and disclosures.
public enum VaporMotion {
    /// Hover highlights, divider state, and subtle opacity changes.
    public static let micro = Animation.easeOut(duration: 0.12)

    /// Toggle thumb travel and compact control state flips.
    public static let toggle = Animation.spring(response: 0.22, dampingFraction: 0.86)

    /// Inline secondary controls and disclosures entering or leaving a bar.
    public static let reveal = Animation.spring(response: 0.26, dampingFraction: 0.88)

    /// List reordering and panel transitions.
    public static let layout = Animation.spring(response: 0.34, dampingFraction: 0.86)

    /// Returns `nil` when Reduce Motion is enabled so spatial animation is suppressed.
    public static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation
    }

    /// Subtle fade and short horizontal glide for inline controls entering or leaving a row.
    /// Degrades to a plain opacity transition when Reduce Motion is enabled.
    public static func inlineReveal(
        edge: Edge = .trailing,
        offset: CGFloat = 8,
        reduceMotion: Bool
    ) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        let enterX: CGFloat = edge == .trailing ? offset : -offset
        let exitX: CGFloat = enterX * 0.5
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: enterX)),
            removal: .opacity.combined(with: .offset(x: exitX))
        )
    }
}
