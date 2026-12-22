// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension VaporScene {
    /// Only the current chapter can contribute inline turns. The host
    /// supplies a new control revision on every change of state or access.
    struct Earlier: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case folded, loading, unavailable
            case expanded([Reader.CompletedTurn])
        }

        static let key = "reader.earlier"
        let first: Int
        let last: Int
        let revision: UInt64
        var state: State = .folded
        var hasOlder: Bool = false
        // Stable across loading, retry and hide within one grant.
        var binding: UInt64 = 0

        // spec[impl session.timeline.chapter-reader]
        func append(to messages: inout [Conversation.Message]) {
            let action = self.action
            messages.append((Earlier.key, action.title, .button, action.spoken, nil))
            switch state {
            case .folded: break
            case .loading, .unavailable:
                let status = state == .loading ? "Loading turns…" : "Earlier turns are unavailable."
                messages.append(("earlier.status", status, .muted, status, nil))
            case .expanded(let turns):
                for turn in turns {
                    let key = String(turn.number)
                    let title = "Turn " + key
                    let label = turn.generated ? title + "  ·  Summary" : title
                    messages.append(("earlier.label." + key, label, .muted, label, nil))
                    messages.append(("earlier.body." + key, turn.passage.text, .body, title, turn.passage))
                }
                if hasOlder {
                    let status = "Older turns are in History."
                    messages.append(("earlier.older", status, .muted, status, nil))
                }
            }
        }

        var rows: [Reader.CompletedTurn] {
            if case let .expanded(turns) = state { return turns }
            return []
        }

        var action: (title: String, spoken: String) {
            let range = first == last ? "turn \(first)" : "turns \(first)–\(last)"
            let words = first == last ? "turn \(first)" : "turns \(first) through \(last)"
            switch state {
            case .folded: return ("Show " + range, "Show " + words + " in this chapter")
            case .loading: return ("Cancel", "Cancel loading " + words)
            case .unavailable: return ("Try again", "Try loading " + words + " again")
            case .expanded: return ("Hide " + range, "Hide " + words + " in this chapter")
            }
        }
    }

    /// Controls address a particular displayed turn. Keep the control's
    /// revision separate so an old Retry press cannot fold a new reply.
    struct Original: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case folded, loading, unavailable
            case expanded(Passage?, media: Int)
        }

        let parent: Passage
        let turn: Int
        let revision: UInt64
        var state: State = .folded
        // Retain focus only within this grant, across its loading and retry states.
        var binding: UInt64 = 0

        var passage: Passage? {
            if case let .expanded(text, _) = state { return text }
            return nil
        }

        var control: (title: String, spoken: String) {
            switch state {
            case .folded: ("Original", "Show original reply for turn \(turn)")
            case .loading: ("Cancel", "Cancel loading the reply for turn \(turn)")
            case .unavailable: ("Try again", "Retry original reply for turn \(turn)")
            case .expanded: ("Hide", "Hide original reply for turn \(turn)")
            }
        }
    }

    /// The binding replaces a passage as a unit. Scrolling shares its immutable
    /// text and annotations. Matching display labels never confer link identity.
    final class Passage: Equatable, Sendable {
        struct Run: Sendable {
            let range: NSRange
            var strong = false
            var emphasis = false
            var strike = false
            var code = false
            var address: String?
        }

        let revision: UInt64
        let text: String
        let runs: [Run]

        init(revision: UInt64, text: String, runs: [Run]) {
            self.revision = revision
            self.text = text
            self.runs = runs
        }

        static func == (lhs: Passage, rhs: Passage) -> Bool { lhs === rhs }

        /// Partial selections copy exactly the selected letters. Selecting
        /// a complete web caption copies its real destination, as in history.
        func copy(_ range: NSRange) -> String {
            let result = NSMutableString(string: (text as NSString).substring(with: range))
            for run in runs.reversed() {
                guard let address = run.address, NSIntersectionRange(run.range, range) == run.range else { continue }
                result.replaceCharacters(in: NSRange(location: run.range.location - range.location,
                                                       length: run.range.length), with: address)
            }
            return result as String
        }
    }

    /// Fragment coordinates are local to the measured paragraph. The same
    /// caption may occupy multiple lines. The gap between lines is never a hit.
    struct Typeset {
        let height: CGFloat
        var links: [Int: [CGRect]] = [:]
    }

    typealias SetPassage = @MainActor (Passage, Style, CGFloat) -> Typeset

    struct WebTarget: Equatable, Sendable {
        let passage: Passage
        let run: Int
        let fragments: [CGRect]

        var address: String? {
            guard passage.runs.indices.contains(run) else { return nil }
            return passage.runs[run].address
        }
    }
}
