// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
#if os(macOS)
import AppKit

package extension EnvironmentValues {
    @Entry var sessionMenuPanel = false
}
#elseif os(iOS)
public extension EnvironmentValues {
    /// A full-screen reader keeps the conversation mounted behind it.
    @Entry var vaporSessionMotionVisible = true
}
#endif

/// Shared motion tokens and Reduce Motion helpers for Vapor UI controls and disclosures.
public enum VaporMotion {
    /// A single pass of neutral ink behind a selected title or current activity.
    public static let activityDuration: TimeInterval = 2.8
    public static let activityOpacity = 0.04
    public static let activityBand: CGFloat = 0.55

    /// A confirmed submission fades in place, without a second alert.
    public static let confirmationDuration: TimeInterval = 1.2
    public static let confirmationOpacity = 0.08

    #if os(macOS)
    /// The menu can take key events while the previous application stays active.
    @MainActor package static func acceptsActivity(in window: NSWindow, appActive: Bool) -> Bool {
        window.isKeyWindow && window.occlusionState.contains(.visible)
            && (appActive || window.styleMask.contains(.nonactivatingPanel))
    }
    #endif

    /// Keep the title sweep and pending underline on the same system preferences.
    // spec[impl ui.motion.reduced]
    @MainActor struct Activity: DynamicProperty {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorSchemeContrast) private var contrast
        #if os(macOS)
        @Environment(\.controlActiveState) private var window
        @Environment(\.sessionMenuPanel) private var menu
        #else
        @Environment(\.scenePhase) private var scene
        @Environment(\.vaporSessionMotionVisible) private var visible
        #endif

        var pass: Animation? { animation(.linear(duration: VaporMotion.activityDuration)) }

        func animation(_ value: Animation) -> Animation? {
            guard contrast != .increased else { return nil }
            #if os(macOS)
            guard let app = NSApp, app.activationPolicy() != .prohibited, let key = app.keyWindow,
                  VaporMotion.acceptsActivity(in: key, appActive: app.isActive),
                  menu ? key.styleMask.contains(.nonactivatingPanel) : window == .key else { return nil }
            #else
            guard visible, scene == .active, !VaporHaptics.isRecording else { return nil }
            #endif
            return VaporMotion.animation(value, reduceMotion: reduceMotion)
        }
    }

    /// Hover highlights, divider state, and subtle opacity changes.
    public static let microDuration: TimeInterval = 0.12
    public static let micro = Animation.easeOut(duration: microDuration)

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
