// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Reads the store's one-second clock in its own body, so a tick re-renders only this leaf.
/// Reading `nowSecs` in a page body re-evaluates the whole page every second, and the
/// smooth scroll view re-measures its entire document on each root update.
struct LiveClock<Content: View>: View {
    @Environment(\.sessionScroll) private var sessionScroll
    let store: PoolStore
    @ViewBuilder let content: (UInt64) -> Content

    var body: some View {
        content(sessionScroll?.displayTime ?? store.nowSecs)
    }
}
