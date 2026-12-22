// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

// spec[verify session.timeline.chapter-reader] spec[verify session.timeline.live-history]
@MainActor
final class SessionChapterLayoutTests: XCTestCase {
    private typealias Scene = VaporScene

    private func reader() -> Scene.Reader {
        let summary = Scene.Passage(revision: 41, text: "We checked the cover.", runs: [])
        let latest = Scene.Passage(revision: 42, text: "The proof is ready.", runs: [])
        var result = Scene.Reader(id: "proof", epoch: 5, title: "The field guide", chapter: summary.text,
                                  latest: latest.text, latestLabel: "Latest turn 4",
                                  composer: .init(epoch: 9, draft: "Which blue?", canSubmit: true, edit: 7))
        result.hasWindowHeader = true
        result.speaker = "Codex"
        result.sourceLabel = "Summary"
        result.responseIsSummary = true
        result.chapterText = summary
        result.responseText = latest
        result.earlier = .init(first: 1, last: 3, revision: 57)
        return result
    }

    private func draw(_ engine: Scene.Engine, file: StaticString = #filePath, line: UInt = #line) throws -> Scene.Frame {
        try XCTUnwrap(engine.draw(card: { _ in nil }, measure: { text, _, _ in
            text == "Long account" ? 990 : 18
        }), file: file, line: line)
    }

    private func node(_ name: String, in frame: Scene.Frame) throws -> Scene.Node {
        try XCTUnwrap(frame.nodes.first { $0.id == name }, name)
    }

    func testWheelReclipsCaptionsAndCannotReuseWithdrawnTurnsAtTheSameSize() throws {
        let cached = Scene.Engine(), reference = Scene.Engine()
        let pair = [cached, reference]
        let range = NSRange(location: 6, length: 4)
        let point = CGPoint(x: 85, y: 65)
        var copy = reader()
        var height: CGFloat = 344
        func open(_ revision: UInt64) -> Scene.Earlier {
            let passage = Scene.Passage(revision: revision, text: "Bird index", runs: [
                .init(range: NSRange(location: 0, length: 4), address: "https://press.invalid/\(revision)")
            ])
            return .init(first: 3, last: 3, revision: revision,
                         state: .expanded([.init(number: 3, generated: true, passage: passage)]), binding: revision)
        }
        func render(_ engine: Scene.Engine) throws -> Scene.Frame {
            if engine === reference { engine.appearanceChanged() }
            return try XCTUnwrap(engine.draw(card: { _ in nil }, typeset: { passage, _, _ in
                if passage.runs.isEmpty { return .init(height: 19) }
                return .init(height: height, links: [0: [
                    CGRect(x: 0, y: 8, width: 50, height: 16),
                    CGRect(x: 4, y: 32, width: 40, height: 16)
                ]])
            }, measure: { _, _, _ in 19 }) ?? engine.last)
        }
        func compare(_ delta: CGFloat, line: UInt = #line) throws -> Scene.Frame {
            for engine in pair {
                engine.show(copy)
                _ = engine.input(.scroll(point, delta))
            }
            let actual = try render(cached), expected = try render(reference)
            XCTAssertEqual(actual.nodes, expected.nodes, line: line)
            XCTAssertEqual(actual.focus, expected.focus, line: line)
            XCTAssertEqual(actual.selection, expected.selection, line: line)
            return actual
        }

        copy.earlier = open(101)
        for engine in pair { engine.resize(.init(width: 320, height: 395), surface: .reader) }
        _ = try compare(0)
        let top = try compare(-10_000)
        let editor = try XCTUnwrap(node("composer.editor", in: top).target)
        for engine in pair { _ = engine.input(.draft(editor, "Which blue?", range)) }
        let caption = try XCTUnwrap(top.nodes.first { $0.link != nil })
        let oldTarget = try XCTUnwrap(caption.target)
        let clipped = try compare(caption.rect.minY - caption.clip.minY + 8.25)
        let moved = try XCTUnwrap(clipped.nodes.first { $0.link != nil })
        let fragment = try XCTUnwrap(moved.link?.fragments.first)
        XCTAssertEqual(fragment.height, 7.75, accuracy: 0.01)
        XCTAssertEqual(clipped.hit(.init(x: fragment.midX, y: fragment.midY)), oldTarget)
        XCTAssertEqual(clipped.selection, range)
        XCTAssertEqual(clipped.focus, editor.id)
        let away = try compare(72.5)
        XCTAssertFalse(away.nodes.contains { $0.link != nil })

        copy.earlier = open(102)
        let renewed = try compare(-10_000)
        XCTAssertEqual(renewed.nodes.compactMap { $0.link?.address }, ["https://press.invalid/102"])
        XCTAssertNil(cached.input(.activate(oldTarget)))
        height = 428
        cached.appearanceChanged()
        let taller = try compare(1.5)
        XCTAssertEqual(try node("earlier.body.3", in: taller).rect.height, height)
        copy.earlier = nil
        for engine in pair { engine.resize(.init(width: 360, height: 412), surface: .reader) }
        let removed = try compare(36)
        XCTAssertTrue(removed.nodes.allSatisfy { $0.link == nil && !$0.id.hasPrefix("earlier.") })
        XCTAssertEqual(removed.selection, range)
    }

    func testExpandKeepsChronologyAndEditorAndFoldingRetiresTheRows() throws {
        for width: CGFloat in [196, 320, 560] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 770), surface: .reader)
            var copy = reader()
            engine.show(copy)
            let folded = try draw(engine)
            let editor = try XCTUnwrap(node("composer.editor", in: folded).target)
            let range = NSRange(location: 6, length: 4)
            XCTAssertNil(engine.input(.draft(editor, "Which blue?", range)))
            let edited = try draw(engine)
            let disclosure = try node("reader.earlier", in: edited)
            let show = try XCTUnwrap(disclosure.target)
            XCTAssertEqual(disclosure.text, "Show turns 1–3")
            XCTAssertEqual(disclosure.label, "Show turns 1 through 3 in this chapter")
            XCTAssertEqual(edited.hit(.init(x: disclosure.rect.midX, y: disclosure.rect.midY)), show)
            XCTAssertEqual(engine.input(.activate(show)), .earlier(copy, try XCTUnwrap(copy.earlier)))
            copy.earlier = .init(first: 1, last: 3, revision: 58, state: .loading)
            engine.show(copy)
            XCTAssertNil(engine.input(.activate(show)))
            let loading = try draw(engine)
            let cancel = try XCTUnwrap(node("reader.earlier", in: loading).target)
            XCTAssertTrue(loading.nodes.contains { $0.text == "Loading turns…" })
            XCTAssertEqual(engine.input(.activate(cancel)), .earlier(copy, try XCTUnwrap(copy.earlier)))
            let turns = ["Checked the cover.", "Corrected a caption.", "Measured the trim."].enumerated().map {
                Scene.Reader.CompletedTurn(number: $0.offset + 1, generated: $0.offset != 1,
                    passage: .init(revision: 100 + UInt64($0.offset), text: $0.element, runs: []))
            }
            copy.earlier = .init(first: 1, last: 3, revision: 59, state: .expanded(turns))
            engine.show(copy)
            let open = try draw(engine)
            XCTAssertNil(engine.input(.activate(cancel)))
            let ids = ["chapter", "reader.earlier", "earlier.label.1", "earlier.body.1", "earlier.label.2",
                       "earlier.body.2", "earlier.label.3", "earlier.body.3", "speaker", "response", "reader.inspect"]
            let all = try ids.map { try node($0, in: open) }
            for (a, b) in zip(all, all.dropFirst()) { XCTAssertLessThanOrEqual(a.rect.maxY, b.rect.minY) }
            XCTAssertEqual(all[1].text, "Hide turns 1–3")
            XCTAssertTrue(all[2].text.contains("Summary"))
            XCTAssertFalse(all[4].text.contains("Summary"))
            XCTAssertEqual(open.nodes.filter { $0.passage === copy.responseText }.count, 1)
            XCTAssertTrue(turns.allSatisfy { copy.contains($0.passage) })
            XCTAssertEqual(open.selection, range)
            XCTAssertEqual(open.focus, editor.id)
            XCTAssertEqual(try node("composer.editor", in: open).target, editor)
            let hide = try XCTUnwrap(all[1].target)
            XCTAssertEqual(engine.input(.activate(hide)), .earlier(copy, try XCTUnwrap(copy.earlier)))
            copy.earlier = nil
            engine.show(copy)
            XCTAssertNil(engine.input(.activate(hide)))
            let retired = try draw(engine)
            XCTAssertTrue(retired.nodes.allSatisfy { !$0.id.hasPrefix("earlier.") && $0.id != "reader.earlier" })
            XCTAssertTrue(turns.allSatisfy { !copy.contains($0.passage) })
            XCTAssertEqual(retired.selection, range)
        }
    }

    func testFailureOffersExplicitRetryAndReturnCannotTransferToAnotherChapter() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 375, height: 560), surface: .reader)
        var copy = reader()
        copy.earlier = .init(first: 3, last: 3, revision: 51, state: .unavailable)
        engine.show(copy)
        let failed = try draw(engine)
        let retry = try node("reader.earlier", in: failed)
        XCTAssertEqual(retry.text, "Try again")
        XCTAssertEqual(retry.label, "Try loading turn 3 again")
        XCTAssertEqual(try node("response", in: failed).text, copy.latest)
        XCTAssertNil(engine.input(.focus(try XCTUnwrap(retry.target))))
        XCTAssertEqual(engine.input(.key(.enter)), .earlier(copy, try XCTUnwrap(copy.earlier)))
        copy.earlier = .init(first: 3, last: 3, revision: 52)
        copy.chapterText = .init(revision: 81, text: copy.chapter, runs: [])
        engine.show(copy)
        let refreshed = try draw(engine)
        XCTAssertEqual(try node("reader.earlier", in: refreshed).text, "Show turn 3")
        XCTAssertNil(refreshed.focus)
        XCTAssertNil(engine.input(.key(.enter)))
        XCTAssertNil(engine.input(.activate(try XCTUnwrap(retry.target))))
    }

    func testSameChapterReboundBeforeRedrawCannotInheritReturn() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 375, height: 560), surface: .reader)
        var copy = reader()
        copy.earlier = .init(first: 1, last: 3, revision: 85, state: .loading, binding: 84)
        engine.show(copy)
        let cancel = try XCTUnwrap(node("reader.earlier", in: draw(engine)).target)
        XCTAssertNil(engine.input(.focus(cancel)))
        // A retry still belongs to this visit and must remain reachable.
        copy.earlier = .init(first: 1, last: 3, revision: 86, state: .unavailable, binding: 84)
        engine.show(copy)
        let retry = try XCTUnwrap(node("reader.earlier", in: draw(engine)).target)
        XCTAssertEqual(engine.input(.key(.enter)), .earlier(copy, try XCTUnwrap(copy.earlier)))
        // A withdrawn grant may be reissued even before the next draw.
        // All content and the chapter passage remain identical.
        copy.earlier = .init(first: 1, last: 3, revision: 87, binding: 87)
        engine.show(copy)
        XCTAssertNil(try draw(engine).focus)
        XCTAssertNil(engine.input(.key(.enter)))
        XCTAssertNil(engine.input(.activate(retry)))
    }

    func testLatestWindowNamesItsBoundsAndKeepsHistoryAvailable() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 196, height: 540), surface: .reader)
        var copy = reader()
        let row = Scene.Reader.CompletedTurn(number: 8191, generated: true,
            passage: .init(revision: 21, text: "Proof printed.", runs: []))
        copy.earlier = .init(first: 8191, last: 8191, revision: 55, state: .expanded([row]), hasOlder: true)
        engine.show(copy)
        let current = try draw(engine)
        XCTAssertEqual(try node("reader.earlier", in: current).text, "Hide turn 8191")
        XCTAssertEqual(try node("earlier.older", in: current).text, "Older turns are in History.")
        XCTAssertEqual(try node("reader.inspect", in: current).target?.intent, .inspect)
        copy.earlier = nil
        engine.show(copy)
        XCTAssertFalse(try draw(engine).nodes.contains { $0.id.hasPrefix("earlier.") })
    }

    func testNewTurnsOpenAtTheirFirstLineThenFollowTheWheel() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 196, height: 330), surface: .reader)
        var copy = reader()
        engine.show(copy)
        _ = try draw(engine)
        let long = Scene.Passage(revision: 22, text: "Long account", runs: [])
        let row = Scene.Reader.CompletedTurn(number: 2, generated: true, passage: long)
        let next = Scene.Reader.CompletedTurn(number: 3, generated: true,
            passage: .init(revision: 24, text: "Waiting for the proof.", runs: []))
        copy.earlier = .init(first: 2, last: 3, revision: 81, state: .expanded([row, next]))
        engine.show(copy)
        let opened = try draw(engine)
        let first = try node("earlier.body.2", in: opened)
        XCTAssertEqual(first.rect.minY, first.visibleRect.minY, accuracy: 0.1)
        XCTAssertGreaterThan(first.visibleRect.height, 36)
        XCTAssertEqual(try node("reader.earlier", in: opened).text, "Hide turns 2–3")
        let point = CGPoint(x: first.rect.midX, y: first.visibleRect.midY)
        XCTAssertNil(engine.input(.scroll(point, 120)))
        let moved = try node("earlier.body.2", in: draw(engine))
        XCTAssertEqual(first.rect.minY - moved.rect.minY, 120, accuracy: 0.1)
        // An unrelated update or another row's correction must not send
        // someone partway through the paragraph back to its beginning.
        let later = Scene.Reader.CompletedTurn(number: 3, generated: true,
            passage: .init(revision: 29, text: "Updated the draft.", runs: []))
        copy.earlier = .init(first: 2, last: 3, revision: 82, state: .expanded([row, later]))
        engine.show(copy)
        // Changes below the visible paragraph leave the frame intact.
        XCTAssertNil(engine.draw(card: { _ in nil }, measure: { text, _, _ in
            text == "Long account" ? 990 : 18
        }))
        XCTAssertEqual(engine.reader?.earlier?.rows.last?.passage.text, "Updated the draft.")
        let refreshed = try node("earlier.body.2", in: XCTUnwrap(engine.last))
        XCTAssertEqual(refreshed.rect.minY, moved.rect.minY, accuracy: 0.1)
        copy.status = "Checking the printer"
        engine.show(copy)
        let live = try node("earlier.body.2", in: draw(engine))
        XCTAssertEqual(live.rect.minY - live.clip.minY, moved.rect.minY - moved.clip.minY, accuracy: 0.1)
    }
}
