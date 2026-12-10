// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit

/// When the first-run telemetry notice counts as seen (contract C1, amended): only while the
/// panel that draws it is open, on screen, unoccluded, and the key window. The main window or
/// onboarding being key never counts, because the panel's view keeps running after it closes.
enum TelemetryNoticeVisibility {
    static let required: Duration = .seconds(10)
    static let step: Duration = .milliseconds(500)

    static func isOnScreen(popoverOpen: Bool, panelVisible: Bool, panelKey: Bool, panelUnoccluded: Bool) -> Bool {
        popoverOpen && panelVisible && panelKey && panelUnoccluded
    }

    @MainActor
    static func isOnScreen(popoverOpen: Bool, panel: NSWindow?) -> Bool {
        guard let panel else { return false }
        return isOnScreen(popoverOpen: popoverOpen, panelVisible: panel.isVisible, panelKey: panel.isKeyWindow,
                          panelUnoccluded: panel.occlusionState.contains(.visible))
    }

    /// Time seen so far; anything off screen starts the count again.
    static func advance(_ seen: Duration, onScreen: Bool) -> Duration {
        onScreen ? seen + step : .zero
    }
}

/// The panel's own window, read from the notice's view.
@MainActor
final class TelemetryNoticeWindow {
    weak var window: NSWindow?
}
