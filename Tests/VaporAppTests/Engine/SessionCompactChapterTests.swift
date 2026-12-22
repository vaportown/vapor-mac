// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

// spec[verify session.timeline.chapter-reader] spec[verify session.timeline.live-history]
@MainActor
final class SessionCompactChapterTests: XCTestCase {
    private typealias Scene = VaporScene

    private func reader(long: Bool = false) -> Scene.Reader {
        let chapter = Scene.Passage(revision: 41, text: "Checked the cover.", runs: [])
        let latest = Scene.Passage(revision: 42, text: long ? "Long proof" : "Proof ready.", runs: [])
        var result = Scene.Reader(id: "proof", epoch: 5, title: "Field guide",
                                  chapter: long ? "" : chapter.text, latest: latest.text,
                                  composer: .init(epoch: 9, draft: "Which blue?", canSubmit: true, edit: 7))
        result.hasWindowHeader = true
        result.speaker = "Codex"
        result.sourceLabel = "Summary"
        result.responseIsSummary = true
        result.chapterText = long ? nil : chapter
        result.responseText = latest
        result.earlier = .init(first: 1, last: 3, revision: 57, binding: 57)
        return result
    }

    private func paint(_ engine: Scene.Engine) -> Scene.Frame? {
        engine.draw(card: { _ in nil }, measure: { text, _, _ in
            text == "Long proof" ? 990 : 18
        })
    }

    private func draw(_ engine: Scene.Engine, file: StaticString = #filePath, line: UInt = #line) throws -> Scene.Frame {
        try XCTUnwrap(paint(engine), file: file, line: line)
    }

    private func node(_ id: String, _ frame: Scene.Frame,
                      file: StaticString = #filePath, line: UInt = #line) throws -> Scene.Node {
        try XCTUnwrap(frame.nodes.first { $0.id == id }, id, file: file, line: line)
    }

    func testShortReaderKeepsCancelAndRetryOnTheKeyboard() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 224), surface: .reader)
        var copy = reader()
        engine.show(copy)
        let show = try XCTUnwrap(node("reader.earlier", draw(engine)).target)
        XCTAssertNil(engine.input(.focus(show)))
        XCTAssertEqual(engine.input(.key(.enter)), .earlier(copy, try XCTUnwrap(copy.earlier)))
        for (revision, state, text) in [(58, Scene.Earlier.State.loading, "Cancel"), (59, .unavailable, "Try again")] {
            copy.earlier = .init(first: 1, last: 3, revision: UInt64(revision), state: state, binding: 57)
            engine.show(copy)
            let frame = try draw(engine)
            let control = try node(show.id, frame)
            XCTAssertEqual(control.text, text)
            XCTAssertEqual(control.visibleRect, control.rect)
            XCTAssertEqual(frame.focus, show.id)
            XCTAssertFalse(try node("earlier.status", frame).visibleRect.isEmpty)
            XCTAssertNil(engine.input(.activate(show)))
        }
        XCTAssertEqual(engine.input(.key(.enter)), .earlier(copy, try XCTUnwrap(copy.earlier)))
    }

    func testSameRangeWithNewPermissionNeverInheritsTheEarlierScrollTarget() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 224), surface: .reader)
        var copy = reader()
        engine.show(copy)
        let initial = try node("reader.earlier", draw(engine))
        let show = try XCTUnwrap(initial.target)
        XCTAssertNil(engine.input(.focus(show)))
        copy.earlier = .init(first: 1, last: 3, revision: 85, binding: 85)
        engine.show(copy)
        let next = try draw(engine)
        XCTAssertNil(next.focus)
        XCTAssertNil(engine.input(.activate(show)))
        XCTAssertEqual(try node("reader.earlier", next).rect, initial.rect)
    }

    func testSummaryJumpIncludesTheTurnControlOnlyWhenTwoLinesStillFit() throws {
        for height: CGFloat in [224, 320] {
            let engine = Scene.Engine()
            engine.resize(.init(width: 320, height: height), surface: .reader)
            engine.show(reader(long: true))
            let up = try XCTUnwrap(node("reader.toSummary", draw(engine)).target)
            XCTAssertNil(engine.input(.focus(up)))
            XCTAssertNil(engine.input(.key(.enter)))
            let top = try draw(engine)
            XCTAssertEqual(top.focus, "reader.toLatest")
            XCTAssertGreaterThanOrEqual(try node("response", top).visibleRect.height, 38)
            if height == 320 {
                let show = try node("reader.earlier", top)
                XCTAssertEqual(show.visibleRect, show.rect)
                XCTAssertNil(engine.input(.key(.tab)))
                XCTAssertEqual(try draw(engine).focus, show.id)
            } else {
                XCTAssertFalse(top.nodes.contains { $0.id == "reader.earlier" })
            }
        }
    }

    func testWorkingLabelDoesNotHideASummaryJumpThatFitsWithTheEditor() throws {
        for correction in [false, true] {
            let engine = Scene.Engine()
            var copy = reader(long: true)
            copy.status = "Working"
            copy.canCheckSummaries = true
            let draft = correction ? "Which\nblue?" : "Which blue?"
            copy.composer?.draft = draft
            copy.composer?.canSubmit = !correction
            copy.composer?.note = correction ? "Keep the reply on one line." : ""
            let selection = NSRange(location: 6, length: 4)
            engine.resize(.init(width: 320, height: 224), surface: .reader)
            engine.show(copy)
            let editor = try XCTUnwrap(node("composer.editor", draw(engine)).target)
            XCTAssertNil(engine.input(.draft(editor, draft, selection)))
            for height: CGFloat in [224, 229, 230, 236, 237, 250, 320] {
                let context = "height \(height), correction \(correction)"
                engine.resize(.init(width: 320, height: height), surface: .reader)
                let live = try draw(engine)
                func check(_ frame: Scene.Frame) throws {
                    XCTAssertEqual(frame.focus, editor.id, context)
                    XCTAssertEqual(frame.selection, selection, context)
                    let box = try node(editor.id, frame)
                    XCTAssertEqual(box.text, draft, context)
                    XCTAssertEqual(try node("composer.send", frame).enabled, !correction, context)
                    let actions = frame.nodes.filter { $0.role == .button }
                    for (index, action) in actions.enumerated() {
                        XCTAssertEqual(action.visibleRect, action.rect, context)
                        if action.id != "composer.send" { XCTAssertLessThanOrEqual(action.rect.maxY, box.rect.minY, context) }
                        for next in actions.dropFirst(index + 1) {
                            XCTAssertFalse(action.rect.intersects(next.rect), context)
                        }
                    }
                }
                try check(live)
                XCTAssertEqual(live.nodes.contains { $0.id == "reader.status" }, height >= 230, context)
                XCTAssertEqual(live.nodes.contains { $0.id == "composer.note" }, correction, context)
                let up = live.nodes.first { $0.id == "reader.toSummary" }
                if correction && (230..<237).contains(height) {
                    XCTAssertNil(up, context)
                    continue
                }
                XCTAssertNil(engine.input(.activate(try XCTUnwrap(up?.target, context))))
                let top = try draw(engine)
                try check(top)
                let down = try node("reader.toLatest", top)
                let summary = try node("response", top)
                XCTAssertGreaterThanOrEqual(summary.visibleRect.height, 38, context)
                XCTAssertGreaterThanOrEqual(summary.rect.minY, down.rect.maxY, context)
                XCTAssertNil(engine.input(.activate(try XCTUnwrap(down.target))))
                let tail = try draw(engine)
                try check(tail)
                XCTAssertEqual(try node("reader.toSummary", tail).rect, up?.rect, context)
            }
        }
    }

    func testWheelWhileLoadingKeepsThePlaceInTheLongReply() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 400), surface: .reader)
        var copy = reader(long: true)
        copy.earlier = .init(first: 1, last: 3, revision: 58, state: .loading, binding: 57)
        engine.show(copy)
        let tail = try draw(engine)
        let at = try node("response", tail).visibleRect
        let point = CGPoint(x: at.midX, y: at.midY)
        XCTAssertNil(engine.input(.scroll(point, -2_000)))
        XCTAssertEqual(try node("reader.earlier", draw(engine)).text, "Cancel")
        XCTAssertNil(engine.input(.scroll(point, 250)))
        let moved = try draw(engine)
        XCTAssertFalse(moved.nodes.contains { $0.id == "reader.earlier" })
        let turns = (1...3).map { turn in
            Scene.Reader.CompletedTurn(number: turn, generated: true,
                passage: .init(revision: UInt64(turn), text: "Proof \(turn)", runs: []))
        }
        copy.earlier = .init(first: 1, last: 3, revision: 59, state: .expanded(turns), binding: 57)
        engine.show(copy)
        // The new rows remain above the viewport. No visible pixels changed.
        XCTAssertNil(paint(engine))
        XCTAssertEqual(engine.reader?.earlier?.rows, turns)
        let updated = try XCTUnwrap(engine.last)
        XCTAssertEqual(try node("response", updated).rect, try node("response", moved).rect)
        XCTAssertFalse(updated.nodes.contains { $0.id == "reader.earlier" })
    }
}
