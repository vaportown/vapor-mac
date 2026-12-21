// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension VaporScene {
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
