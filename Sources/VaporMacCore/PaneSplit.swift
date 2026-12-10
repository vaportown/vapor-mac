// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Where the main window's divider sits between the grid column and the panel beside it.
/// The person may drag it; the width they chose is kept and fitted to the window each time
/// it is drawn, so a smaller window never squeezes either side below a usable width.
public enum PaneSplit {
    /// The panel keeps at least this much, as long as the grid keeps its own minimum.
    public static let minimumPanelWidth: Double = 320

    /// The grid column's width in a window `window` points wide.
    ///
    /// - `chosen` is the width the person dragged to, or nil for `automatic`.
    /// - The grid never drops below `minimumGrid`, which wins when the window is too
    ///   narrow for both minimums.
    public static func gridWidth(chosen: Double?, automatic: Double, window: Double, minimumGrid: Double) -> Double {
        let widest = max(minimumGrid, window - minimumPanelWidth)
        return min(max(chosen ?? automatic, minimumGrid), widest)
    }
}
