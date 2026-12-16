// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// spec[impl session.grid.activity] spec[impl markdown.rich.shared]
/// A saved reply and a generated turn share the same renderer. Landing and
/// interrupted turn reports are status labels.
struct SessionSummaryNote: View {
    let note: SessionDisplay.Supplement
    let lines: Int

    var body: some View {
        Group {
            switch note {
            case .turn(let text):
                let turn = SessionDisplay.Prose.turn(text)
                VaporMarkdownPreview(turn.source, size: 11, ink: VaporTheme.inkMuted, prefix: turn.prefix)
            case .reply(let text):
                VaporMarkdownPreview(text, size: 11, ink: VaporTheme.inkMuted, prefix: SessionDisplay.Supplement.replyPrefix)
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
