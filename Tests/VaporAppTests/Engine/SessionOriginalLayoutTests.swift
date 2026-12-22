// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

// spec[verify summary.reader.disclosure] spec[verify summary.reader.recovery]
@MainActor
final class SessionOriginalLayoutTests: XCTestCase {
    private typealias Scene = VaporScene

    private var message: Scene.Reader {
        let reply = Scene.Passage(revision: 51, text: "Signed the proof.", runs: [])
        var reader = Scene.Reader(id: "proof", epoch: 2, title: "Cover proof", latest: reply.text,
                                  latestLabel: "Latest turn 3",
                                  composer: .init(epoch: 7, draft: "Wait for approval.", canSubmit: true, edit: 1))
        reader.speaker = "Codex"
        reader.hasWindowHeader = true
        reader.responseText = reply
        reader.responseIsSummary = true
        reader.sourceLabel = "Summary"
        return reader
    }

    private func frame(_ engine: Scene.Engine) throws -> Scene.Frame {
        try XCTUnwrap(engine.draw(card: { _ in nil }, measure: { text, _, width in
            if text == "Long reply" { return 1_200 }
            return width < 128 ? 40 : 20
        }))
    }

    func testSummaryJumpKeepsTheDisclosureAndItsHeadingTogether() throws {
        for width: CGFloat in [196, 320, 560] {
            for earlier in [false, true] {
                let engine = Scene.Engine()
                engine.resize(.init(width: width, height: 440), surface: .reader)
                var reader = message
                let paragraph = Scene.Passage(revision: 19, text: "Long reply", runs: [])
                reader.originals = [.init(parent: paragraph, turn: 3, revision: 22)]
                if earlier {
                    reader.completed = .init(number: 3, generated: true, passage: paragraph)
                } else {
                    reader.latest = paragraph.text
                    reader.responseText = paragraph
                }
                engine.show(reader)
                let latest = try frame(engine)
                let up = try XCTUnwrap(latest.nodes.first { $0.id == "reader.toSummary" }?.target)
                XCTAssertNil(engine.input(.activate(up)))
                let jumped = try frame(engine)
                let name = earlier ? "turn.summary.original" : "response.original"
                let label = earlier ? "turn.label" : "speaker"
                let down = try XCTUnwrap(jumped.nodes.first { $0.id == "reader.toLatest" })
                let action = try XCTUnwrap(jumped.nodes.first { $0.id == name })
                let title = try XCTUnwrap(jumped.nodes.first { $0.id == label })
                let body = try XCTUnwrap(jumped.nodes.first { $0.passage === paragraph })
                XCTAssertEqual(action.visibleRect, action.rect)
                XCTAssertGreaterThanOrEqual(action.rect.minY, down.rect.maxY)
                XCTAssertGreaterThanOrEqual(title.rect.minY, down.rect.maxY)
                XCTAssertFalse(title.rect.intersects(action.rect))
                XCTAssertGreaterThanOrEqual(body.rect.minY, max(action.rect.maxY, title.rect.maxY))
                XCTAssertEqual(jumped.hit(.init(x: action.rect.midX, y: action.rect.midY)), action.target)
            }
        }
    }

    func testKeyboardDisclosureStaysWithItsTurnWhenTheEditorArrives() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 340, height: 620), surface: .reader)
        var reader = message
        let editor = reader.composer
        reader.composer = nil
        let parent = try XCTUnwrap(reader.responseText)
        reader.originals = [.init(parent: parent, turn: 3, revision: 8)]
        engine.show(reader)
        let button = try XCTUnwrap(frame(engine).nodes.first { $0.id == "response.original" }?.target)
        XCTAssertNil(engine.input(.focus(button)))
        reader.composer = editor
        engine.show(reader)
        XCTAssertEqual(try frame(engine).focus, button.id)
        let loading = Scene.Original(parent: parent, turn: 3, revision: 9, state: .loading)
        reader.originals = [loading]
        engine.show(reader)
        XCTAssertEqual(try frame(engine).focus, button.id)
        XCTAssertEqual(engine.input(.key(.enter)), .original(reader, loading))
        let updated = Scene.Passage(revision: 80, text: parent.text, runs: [])
        reader.responseText = updated
        reader.originals = [.init(parent: updated, turn: 5, revision: 10)]
        engine.show(reader)
        let refreshed = try frame(engine)
        XCTAssertTrue(refreshed.nodes.contains { $0.id == button.id })
        XCTAssertNotEqual(refreshed.focus, button.id)
        XCTAssertNil(engine.input(.key(.enter)))
        XCTAssertNil(engine.input(.activate(button)))
    }

    // spec[verify session.live.revocation] spec[verify ui.focus.navigation]
    func testReturnOnHideCannotOpenANewGrantOverTheSameSummary() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 340, height: 620), surface: .reader)
        var reader = message
        let parent = try XCTUnwrap(reader.responseText)
        let reply = Scene.Passage(revision: 52, text: "Proof sent.", runs: [])
        reader.originals = [.init(parent: parent, turn: 3, revision: 53,
                                  state: .expanded(reply, media: 0), binding: 49)]
        engine.show(reader)
        let hide = try XCTUnwrap(frame(engine).nodes.first { $0.id == "response.original" }?.target)
        XCTAssertNil(engine.input(.focus(hide)))
        XCTAssertEqual(try frame(engine).focus, hide.id)
        reader.originals = [.init(parent: parent, turn: 3, revision: 54, binding: 54)]
        engine.show(reader)
        let replacement = try frame(engine)
        XCTAssertTrue(replacement.nodes.contains { $0.id == hide.id && $0.text == "Original" })
        XCTAssertNotEqual(replacement.focus, hide.id)
        XCTAssertNil(engine.input(.key(.enter)))
        XCTAssertNil(engine.input(.activate(hide)))
    }

    func testOriginalOpensBelowItsSummaryAtTheFirstLineAndKeepsTheEditor() throws {
        for width: CGFloat in [196, 320, 560] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 440), surface: .reader)
            var reader = message
            engine.show(reader)
            let baseline = try frame(engine)
            XCTAssertFalse(baseline.nodes.contains { $0.id == "response.original" })
            let parent = try XCTUnwrap(reader.responseText)
            let folded = Scene.Original(parent: parent, turn: 3, revision: 61)
            reader.originals = [folded]
            engine.show(reader)
            let offered = try frame(engine)
            let editor = try XCTUnwrap(offered.nodes.first { $0.id == "composer.editor" }?.target)
            let range = NSRange(location: 3, length: 4)
            XCTAssertNil(engine.input(.draft(editor, "Wait for approval.", range)))
            let start = try frame(engine)
            let button = try XCTUnwrap(start.nodes.first { $0.id == "response.original" })
            let target = try XCTUnwrap(button.target)
            XCTAssertEqual(button.visibleRect, button.rect)
            XCTAssertEqual(button.label, "Show original reply for turn 3")
            XCTAssertEqual(start.hit(.init(x: button.rect.midX, y: button.rect.midY)), target)
            for id in ["speaker", "response", "composer.editor", "reader.inspect"] {
                let other = try XCTUnwrap(start.nodes.first { $0.id == id })
                XCTAssertFalse(button.visibleRect.intersects(other.visibleRect))
            }
            XCTAssertEqual(engine.input(.activate(target)), .original(reader, folded))
            let loading = Scene.Original(parent: parent, turn: 3, revision: 62, state: .loading)
            reader.originals = [loading]
            engine.show(reader)
            XCTAssertNil(engine.input(.activate(target)))
            let waiting = try frame(engine)
            XCTAssertTrue(waiting.nodes.contains { $0.text == "Loading reply…" })
            let cancel = try XCTUnwrap(waiting.nodes.first { $0.id == button.id }?.target)
            XCTAssertEqual(engine.input(.activate(cancel)), .original(reader, loading))

            let text = Scene.Passage(revision: 70, text: "Long reply", runs: [])
            let shown = Scene.Original(parent: parent, turn: 3, revision: 63, state: .expanded(text, media: 1))
            reader.originals = [shown]
            engine.show(reader)
            XCTAssertNil(engine.input(.activate(cancel)))
            let opened = try frame(engine)
            let original = try XCTUnwrap(opened.nodes.first { $0.passage === text })
            XCTAssertEqual(original.rect.minY, original.visibleRect.minY, accuracy: 0.1)
            XCTAssertGreaterThan(original.visibleRect.height, 38)
            XCTAssertTrue(opened.nodes.contains { $0.text.contains("Attachments in History") })
            XCTAssertTrue(opened.nodes.contains { $0.passage === parent })
            XCTAssertTrue(reader.contains(text))
            XCTAssertEqual(opened.focus, editor.id)
            XCTAssertEqual(opened.selection, range)
            XCTAssertEqual(opened.nodes.first { $0.id == editor.id }?.target, editor)
            let hide = try XCTUnwrap(opened.nodes.first { $0.id == button.id }?.target)
            XCTAssertEqual(engine.input(.activate(hide)), .original(reader, shown))
            XCTAssertNil(engine.input(.scroll(.init(x: original.rect.midX, y: original.visibleRect.midY), 100)))
            let scrolled = try frame(engine)
            let moved = try XCTUnwrap(scrolled.nodes.first { $0.passage === text })
            XCTAssertEqual(original.rect.minY - moved.rect.minY, 100, accuracy: 0.1)

            reader.originals = []
            engine.show(reader)
            XCTAssertNil(engine.input(.activate(hide)))
            let closed = try frame(engine)
            XCTAssertFalse(closed.nodes.contains { $0.id.contains(".original") || $0.passage === text })
            XCTAssertFalse(reader.contains(text))
            XCTAssertEqual(closed.selection, range)
            XCTAssertEqual(engine.reader?.composer?.draft, "Wait for approval.")
        }
    }

    func testEarlierTurnAndPreviewHaveDistinctOriginalsAndDoNotRetargetAQueuedPress() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 710), surface: .reader)
        var reader = message
        let generated = try XCTUnwrap(reader.responseText)
        let excerpt = Scene.Passage(revision: 8, text: "New cover", runs: [])
        reader.completed = .init(number: 3, generated: true, passage: generated)
        reader.latest = excerpt.text
        reader.responseText = excerpt
        reader.responseIsSummary = false
        reader.sourceLabel = "Reply preview"
        let earlier = Scene.Original(parent: generated, turn: 3, revision: 4, state: .unavailable)
        let newer = Scene.Original(parent: excerpt, turn: 4, revision: 5)
        reader.originals = [earlier, newer]
        engine.show(reader)
        let first = try frame(engine)
        let retry = try XCTUnwrap(first.nodes.first { $0.id == "turn.summary.original" }?.target)
        let open = try XCTUnwrap(first.nodes.first { $0.id == "response.original" }?.target)
        XCTAssertTrue(first.nodes.contains { $0.text == "The original reply is unavailable." })
        XCTAssertNil(engine.input(.focus(retry)))
        XCTAssertEqual(engine.input(.key(.enter)), .original(reader, earlier))
        XCTAssertEqual(engine.input(.activate(open)), .original(reader, newer))
        let text = Scene.Passage(revision: 80, text: "New cover printed", runs: [])
        reader.originals = [.init(parent: generated, turn: 3, revision: 6),
                            .init(parent: excerpt, turn: 4, revision: 7, state: .expanded(text, media: 0))]
        engine.show(reader)
        XCTAssertNil(engine.input(.activate(retry)))
        XCTAssertNil(engine.input(.activate(open)))
        let expanded = try frame(engine)
        XCTAssertEqual(expanded.nodes.filter { $0.passage === text }.count, 1)
        XCTAssertTrue(expanded.nodes.contains { $0.passage === generated })
        XCTAssertFalse(expanded.nodes.contains { $0.passage === excerpt })
        XCTAssertFalse(expanded.nodes.contains { $0.text.contains("preview") })
        XCTAssertEqual(expanded.nodes.filter { $0.text.contains("Original reply") }.count, 1)
        let hide = try XCTUnwrap(expanded.nodes.first { $0.id == open.id }?.target)
        reader.responseText = .init(revision: 99, text: excerpt.text, runs: [])
        engine.show(reader)
        XCTAssertNil(engine.input(.activate(hide)))
        XCTAssertFalse(reader.contains(text))
        let replaced = try frame(engine)
        XCTAssertFalse(replaced.nodes.contains { $0.passage === text || $0.id == open.id })
        reader.originals = []
        reader.completed = nil
        engine.show(reader)
        XCTAssertNil(engine.input(.activate(retry)))
    }
}
