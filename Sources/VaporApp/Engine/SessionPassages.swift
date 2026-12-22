// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import VaporUI

/// Keep the current chapter and its last result alongside a newer reply
/// excerpt or a permitted pending exchange.
/// A draft edit can reuse every paragraph without parsing Markdown again.
@MainActor
final class SessionPassages {
    private enum Origin: Equatable {
        case title(Int, Int)
        case chapter(Int, Int)
        case turn(Int, Data, reply: Bool)
        case preview(Int, Data, request: Bool)
    }

    private struct Source {
        let origin: Origin
        let text: String

        static func title(_ summary: SessionSummary) -> Self? {
            guard summary.hasDigest, let raw = summary.chapter.title else { return nil }
            let value = summary.chapter
            return Self(origin: .title(value.first, value.last), text: raw)
        }

        static func chapter(_ summary: SessionSummary) -> Self? {
            guard summary.hasDigest else { return nil }
            let value = summary.chapter
            guard SessionChapters.isGenerated(value.summary),
                  !value.summary.utf8.elementsEqual(summary.latest.summary.utf8),
                  !SessionIdentity.same(value.summary, summary.replyExcerpt) else { return nil }
            return Self(origin: .chapter(value.first, value.last), text: value.summary)
        }

        // The response slot belongs to the newest reply. Only a verified
        // digest can supply an additional turn before it.
        static func completed(_ summary: SessionSummary) -> Self? {
            let turn = summary.latest
            // A verified reply belongs to a later exchange. Matching words
            // do not make its Original interchangeable with this turn’s.
            guard summary.hasDigest, summary.replyTurn != nil else { return nil }
            return Self(origin: .turn(turn.turn, Data(turn.exchangeID.utf8), reply: false), text: turn.summary)
        }

        static func response(_ summary: SessionSummary) -> Self? {
            let reply = summary.replyTurn
            guard reply != nil || summary.hasDigest else { return nil }
            let turn = reply ?? summary.latest
            return Self(origin: .turn(turn.turn, Data(turn.exchangeID.utf8), reply: reply != nil), text: turn.summary)
        }

        static func preview(_ summary: SessionSummary?, request: Bool) -> Self? {
            guard let turn = summary?.pendingTurn else { return nil }
            let text = request ? turn.request : turn.response
            guard !text.isEmpty else { return nil }
            return Self(origin: .preview(turn.turn, Data(turn.exchangeID.utf8), request: request), text: text)
        }
    }

    private struct Entry {
        let owner: UInt64
        let source: Source
        let passage: VaporScene.Passage

        func matches(_ current: Source?, owner: UInt64) -> Bool {
            guard let current, owner == self.owner, source.origin == current.origin else { return false }
            return source.text.utf8.elementsEqual(current.text.utf8)
        }

        static func read(_ source: Source?, owner: UInt64, previous: Entry?, next: () -> UInt64) -> Entry? {
            guard let source else { return nil }
            if let previous, previous.matches(source, owner: owner) { return previous }
            // Titles stay literal. All private text can expire between
            // mouse-down and Copy, including text without Markdown.
            if case .title = source.origin {
                return Entry(owner: owner, source: source,
                             passage: .init(revision: next(), text: TaskPresentation.oneLine(source.text), runs: []))
            }
            return Entry(owner: owner, source: source, passage: SessionPassages.markdown(source.text, revision: next()))
        }
    }

    nonisolated static func markdown(_ source: String, revision: UInt64) -> VaporScene.Passage {
        ReaderMarkdown.read(source).map { spans -> VaporScene.Passage in
            var text = "", runs: [VaporScene.Passage.Run] = []
            var start = 0
            for span in spans {
                let range = NSRange(location: start, length: span.text.utf16.count)
                text += span.text
                runs.append(.init(range: range, strong: span.strong, emphasis: span.emphasis,
                                  strike: span.strike, code: span.code, address: span.address))
                start += range.length
            }
            return VaporScene.Passage(revision: revision, text: text, runs: runs)
        } ?? .init(revision: revision, text: source, runs: [])
    }

    let originals = SessionOriginals()
    private var title: Entry?
    private var chapter: Entry?
    private var completed: Entry?
    private var response: Entry?
    private var pendingRequest: Entry?
    private var pendingResponse: Entry?
    private(set) var taskID: String?

    func update(_ reader: inout VaporScene.Reader, from summary: SessionSummary?, in cache: SessionSummaryCache,
                next: () -> UInt64) {
        let heading = reader.chapterTitle == nil ? nil : summary.flatMap(Source.title)
        title = Entry.read(heading, owner: reader.epoch, previous: title, next: next)
        reader.titleText = title?.passage
        chapter = Entry.read(summary.flatMap(Source.chapter), owner: reader.epoch, previous: chapter, next: next)
        completed = Entry.read(summary.flatMap(Source.completed), owner: reader.epoch, previous: completed, next: next)
        response = Entry.read(summary.flatMap(Source.response), owner: reader.epoch, previous: response, next: next)
        reader.chapter = chapter?.source.text ?? ""
        reader.chapterText = chapter?.passage
        reader.completed = completed.flatMap { entry in
            guard case let .turn(number, _, _) = entry.source.origin else { return nil }
            return .init(number: number, generated: SessionChapters.isGenerated(entry.source.text), passage: entry.passage)
        }
        reader.responseText = response?.passage
        let owner = reader.epoch
        pendingRequest = Entry.read(Source.preview(summary, request: true), owner: owner, previous: pendingRequest, next: next)
        pendingResponse = Entry.read(Source.preview(summary, request: false), owner: owner, previous: pendingResponse, next: next)
        reader.preview = summary?.pendingTurn.map {
            .init(turn: $0.turn, request: pendingRequest?.passage, response: pendingResponse?.passage,
                  originalRequest: $0.request)
        }
        let tracks = title != nil || chapter != nil || completed != nil || response != nil || reader.preview != nil
        if taskID == nil, tracks { cache.trackPassages(self) }
        taskID = tracks ? summary?.taskID : nil
    }

    /// A new reply leaves a visible chapter in place. Replacing either source
    /// retires only its own actions, even if the same bytes soon return.
    func replacing(_ prior: SessionSummary?, with next: SessionSummary?) {
        guard let prior, let next, prior.selection == next.selection,
              prior.hostID.utf8.elementsEqual(next.hostID.utf8) else { clear(); return }
        if let title, !title.matches(Source.title(next), owner: title.owner) { self.title = nil }
        if let chapter, !chapter.matches(Source.chapter(next), owner: chapter.owner) { self.chapter = nil }
        // A later reply moves the same digest between the last two positions.
        // Keep its Original only if the exchange and bytes still match below.
        if prior.hasDigest, next.hasDigest, (prior.replyTurn == nil) != (next.replyTurn == nil) {
            swap(&completed, &response)
        }
        if let completed, !completed.matches(Source.completed(next), owner: completed.owner) { self.completed = nil }
        if let response, !response.matches(Source.response(next), owner: response.owner) { self.response = nil }
        originals.keep(completed?.passage, response?.passage)
        if let pendingRequest, !pendingRequest.matches(Source.preview(next, request: true), owner: pendingRequest.owner) {
            self.pendingRequest = nil
        }
        if let pendingResponse, !pendingResponse.matches(Source.preview(next, request: false), owner: pendingResponse.owner) {
            self.pendingResponse = nil
        }
    }

    func permits(_ passage: VaporScene.Passage, owner: UInt64, summary: SessionSummary?) -> Bool {
        guard let summary else { return false }
        if let title, title.passage === passage {
            return title.matches(Source.title(summary), owner: owner)
        }
        if let chapter, chapter.passage === passage {
            return chapter.matches(Source.chapter(summary), owner: owner)
        }
        if let completed, completed.passage === passage {
            return completed.matches(Source.completed(summary), owner: owner)
        }
        if let pendingRequest, pendingRequest.passage === passage {
            return pendingRequest.matches(Source.preview(summary, request: true), owner: owner)
        }
        if let pendingResponse, pendingResponse.passage === passage {
            return pendingResponse.matches(Source.preview(summary, request: false), owner: owner)
        }
        guard let response, response.passage === passage else { return false }
        return response.matches(Source.response(summary), owner: owner)
    }

    func clear() {
        originals.clear()
        taskID = nil
        title = nil
        chapter = nil
        completed = nil
        response = nil
        pendingRequest = nil
        pendingResponse = nil
    }
}
