// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore
import VaporUI

/// The host receipt and its two possible grid labels move together. A
/// projected label never becomes input to the reader or the source of a link.
struct SessionGridSummary: Equatable, Sendable {
    private(set) var summary: SessionSummary
    private(set) var pending: String?
    private(set) var result: String?

    // spec[impl session.grid.activity] spec[impl markdown.rich.shared]
    init(_ row: SessionSummary, replacing previous: Self? = nil, visible: Bool = true,
         includePreview: Bool = true, render: (String) -> String = VaporMarkdownPreview.cardText) {
        summary = row
        guard visible else { return }
        let prior = previous?.summary.selection == row.selection &&
            SessionIdentity.same(previous?.summary.hostID, row.hostID) ? previous : nil
        func line(_ source: String) -> String { TaskPresentation.oneLine(render(source)) }
        if let reply = row.replyExcerpt {
            let same = SessionIdentity.same(prior?.summary.replyExcerpt, reply)
            result = (same ? prior?.result : nil) ?? (SessionDisplay.Supplement.replyPrefix + line(reply))
        } else if row.hasDigest, !SessionChapters.isStatus(row.latest.summary) {
            let source = row.latest.summary
            if prior?.summary.replyExcerpt == nil, SessionIdentity.same(prior?.summary.latest.summary, source),
               let cached = prior?.result {
                result = cached
            } else if SessionChapters.isExcerpt(source) {
                let excerpt = SessionDisplay.Prose.turn(source)
                result = excerpt.prefix + line(excerpt.source)
            } else {
                result = line(source)
            }
        }
        if includePreview, let turn = row.pendingTurn {
            let source = turn.response.isEmpty ? turn.request : turn.response
            let before = prior?.summary.pendingTurn.map { $0.response.isEmpty ? $0.request : $0.response }
            pending = (SessionIdentity.same(before, source) ? prior?.pending : nil) ?? line(source)
        }
    }

    func withoutPreview() -> Self {
        var copy = self
        copy.summary = summary.withoutPreview()
        copy.pending = nil
        return copy
    }
}
