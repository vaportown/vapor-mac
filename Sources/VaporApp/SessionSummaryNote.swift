// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// spec[impl session.grid.activity] spec[impl markdown.rich.shared]
/// A compact row parses only the generated turn as prose. The host shortens
/// local replies to one line and reports landing state as text.
struct SessionSummaryNote: View {
    let note: SessionDisplay.Supplement
    let lines: Int

    var body: some View {
        Group {
            switch note {
            case .turn(let text): VaporMarkdownPreview(text, prefix: SessionChapters.isGenerated(text) ? "✦ " : "")
            case .report(let text): Text(verbatim: text)
            }
        }
        .font(VaporFont.regular(10.5))
        .foregroundStyle(VaporTheme.inkMuted)
        .lineLimit(lines)
        .multilineTextAlignment(.leading)
        .privacySensitive()
    }
}
