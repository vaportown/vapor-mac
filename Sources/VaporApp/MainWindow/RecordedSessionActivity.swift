// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import VaporMacCore

/// Older Trail readers send one fixed sentence for an indexed turn. Recognize
/// only that exact format. Unknown activity and authored prose keep their text.
struct RecordedSessionActivity {
    let title: String
    let counts: String?

    init?(_ turn: SessionChapters.Turn, source: SessionChapters.Source) {
        guard source == .activity else { return nil }
        let words = turn.summary.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count == 9, let calls = UInt64(words[2]), let actions = UInt64(words[6]) else { return nil }
        let state: String
        switch words[0] {
        case "Completed.": state = "completed"
        case "Failed.": state = "failed"
        case "Interrupted.": state = "interrupted"
        default: return nil
        }
        let usage = "\(calls) usage record" + (calls == 1 ? "" : "s")
        let tools = "\(actions) tool action" + (actions == 1 ? "" : "s")
        guard turn.summary == "\(words[0]) Recorded \(usage) and \(tools)." else { return nil }
        title = "Turn \(turn.turn) \(state)"
        let details = [calls > 0 ? usage : nil, actions > 0 ? tools : nil].compactMap { $0 }
        counts = details.isEmpty ? nil : details.joined(separator: " · ")
    }
}
