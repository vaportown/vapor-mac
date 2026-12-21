// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import VaporUI

/// Exactly one chapter and one response belong to the selected conversation.
/// The bounded cache includes plain results. Typing never reparses the chapter.
@MainActor
final class SessionPassages {
    private enum Origin: Equatable {
        case chapter(Int, Int)
        case turn(Int, Data, reply: Bool)
    }

    private struct Source {
        let origin: Origin
        let text: String

        static func chapter(_ summary: SessionSummary) -> Self? {
            guard summary.hasDigest else { return nil }
            let value = summary.chapter
            let response = (summary.replyTurn ?? summary.latest).summary
            guard !value.summary.utf8.elementsEqual(response.utf8) else { return nil }
            return Self(origin: .chapter(value.first, value.last), text: value.summary)
        }

        static func response(_ summary: SessionSummary) -> Self? {
            let reply = summary.replyTurn
            guard reply != nil || summary.hasDigest else { return nil }
            let turn = reply ?? summary.latest
            return Self(origin: .turn(turn.turn, Data(turn.exchangeID.utf8), reply: reply != nil), text: turn.summary)
        }
    }

    private struct Entry {
        let owner: UInt64
        let source: Source
        let passage: VaporScene.Passage?

        func matches(_ current: Source?, owner: UInt64) -> Bool {
            guard let current, owner == self.owner, source.origin == current.origin else { return false }
            return source.text.utf8.elementsEqual(current.text.utf8)
        }

        static func read(_ source: Source?, owner: UInt64, previous: Entry?, next: () -> UInt64) -> Entry? {
            guard let source else { return nil }
            if let previous, previous.matches(source, owner: owner) { return previous }
            let passage = ReaderMarkdown.read(source.text).map { spans -> VaporScene.Passage in
                var text = "", runs: [VaporScene.Passage.Run] = []
                var start = 0
                for span in spans {
                    let range = NSRange(location: start, length: span.text.utf16.count)
                    text += span.text
                    runs.append(.init(range: range, strong: span.strong, emphasis: span.emphasis,
                                      strike: span.strike, code: span.code, address: span.address))
                    start += range.length
                }
                return VaporScene.Passage(revision: next(), text: text, runs: runs)
            }
            return Entry(owner: owner, source: source, passage: passage)
        }
    }

    private var chapter: Entry?
    private var response: Entry?
    private(set) var taskID: String?

    func update(_ reader: inout VaporScene.Reader, from summary: SessionSummary?, in cache: SessionSummaryCache,
                next: () -> UInt64) {
        chapter = Entry.read(summary.flatMap(Source.chapter), owner: reader.epoch, previous: chapter, next: next)
        response = Entry.read(summary.flatMap(Source.response), owner: reader.epoch, previous: response, next: next)
        reader.chapterText = chapter?.passage
        reader.responseText = response?.passage
        if taskID == nil, reader.chapterText != nil || reader.responseText != nil {
            cache.trackPassages(self)
        }
        taskID = summary?.taskID
        if reader.chapterText == nil && reader.responseText == nil { taskID = nil }
    }

    /// A new reply leaves a visible chapter in place. Replacing either source
    /// retires only its own actions, even if the same bytes soon return.
    func replacing(_ prior: SessionSummary?, with next: SessionSummary?) {
        guard let prior, let next, prior.selection == next.selection,
              prior.hostID.utf8.elementsEqual(next.hostID.utf8) else { clear(); return }
        if let chapter, !chapter.matches(Source.chapter(next), owner: chapter.owner) { self.chapter = nil }
        if let response, !response.matches(Source.response(next), owner: response.owner) { self.response = nil }
    }

    func permits(_ passage: VaporScene.Passage, owner: UInt64, summary: SessionSummary?) -> Bool {
        guard let summary else { return false }
        if let chapter, chapter.passage === passage {
            return chapter.matches(Source.chapter(summary), owner: owner)
        }
        guard let response, response.passage === passage else { return false }
        return response.matches(Source.response(summary), owner: owner)
    }

    func clear() {
        taskID = nil
        chapter = nil
        response = nil
    }
}
