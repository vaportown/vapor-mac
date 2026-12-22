// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

@MainActor
final class SessionEngineTests: XCTestCase {
    private typealias Scene = VaporScene
    private let wide = CGSize(width: 1190, height: 670)
    private var conversation: Scene.Reader {
        .init(id: "local.book", epoch: 1, title: "The typesetter", status: "Ready",
              launchPrompt: "Review the new lettering.", chapter: "Proofs for the second edition",
              latest: "Checked the proof.", latestLabel: "Latest reply",
              composer: .init(epoch: 9, draft: "Café", canSubmit: true, edit: 1))
    }

    private func card(_ id: String) -> Scene.Card {
        .init(id: id, epoch: 23, title: id, project: "Press", status: "Ready", detail: "Four pages")
    }

    private func measure(_ text: String, _ style: Scene.Style, _ width: CGFloat) -> CGFloat { 20 }

    private func draw(_ engine: Scene.Engine) throws -> Scene.Frame {
        try XCTUnwrap(engine.draw(card: card, measure: measure))
    }

    private func target(_ id: String, _ frame: Scene.Frame) throws -> Scene.Target {
        try XCTUnwrap(frame.nodes.first { $0.id == id }?.target)
    }

    // spec[verify session.live.steer] spec[verify ui.action.check-before-repeat]
    func testSteeringIsExplicitAndSharesOneSendWithQueue() throws {
        XCTAssertFalse(Scene.ReplyLayout.fits(.init(width: 299, height: 620), steering: true))
        XCTAssertFalse(Scene.ReplyLayout.fits(.init(width: 320, height: 223), steering: true))
        XCTAssertTrue(Scene.ReplyLayout.fits(.init(width: 300, height: 224), steering: true))
        for width: CGFloat in [320, 560] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 224), surface: .reader)
            var row = conversation
            row.composer?.action = "Queue"
            row.composer?.queues = true
            engine.show(row)
            let first = try draw(engine)
            XCTAssertFalse(first.nodes.contains { $0.id == "composer.steer" })
            let field = try target("composer.editor", first)
            let cursor = NSRange(location: 2, length: 0)
            _ = engine.input(.draft(field, "Café", cursor))
            row.composer?.steers = true
            row.composer?.edit = 2
            engine.show(row)
            let frame = try draw(engine)
            XCTAssertEqual(frame.selection, cursor)
            XCTAssertEqual(try target("composer.editor", frame), field)
            let steer = try target("composer.steer", frame)
            let queue = try target("composer.send", frame)
            let action = try XCTUnwrap(frame.nodes.first { $0.target == steer })
            XCTAssertEqual(action.identifier, "vapor.session.input.steer")
            XCTAssertEqual(action.label, "Steer now")
            XCTAssertEqual(action.visibleRect, action.rect)
            let hint = try XCTUnwrap(frame.nodes.first { $0.id == "composer.wait" })
            XCTAssertLessThan(hint.rect.maxX, action.rect.minX)
            XCTAssertEqual(frame.hit(.init(x: action.rect.midX, y: action.rect.midY)), steer)
            XCTAssertLessThan(action.rect.maxX, try XCTUnwrap(frame.nodes.first { $0.target == queue }).rect.minX)
            XCTAssertEqual(engine.input(.submit(field)), .submit(row))
            XCTAssertNil(engine.input(.activate(steer)))
            engine.refused(row)
            _ = engine.input(.focus(steer))
            XCTAssertEqual(try draw(engine).focus, steer.id)
            row.composer?.edit = 3
            row.composer?.byteLimit = 80
            engine.show(row)
            XCTAssertNil(engine.input(.activate(steer)))
            let next = try draw(engine)
            XCTAssertNil(next.focus)
            XCTAssertNil(engine.input(.key(.enter)))
            XCTAssertLessThan(try XCTUnwrap(next.nodes.first { $0.id == "composer.bytes" }).rect.maxX, action.rect.minX)
            let fresh = try target("composer.steer", next)
            XCTAssertNil(engine.input(.activate(steer)))
            XCTAssertEqual(engine.input(.activate(fresh)), .steer(row))
            XCTAssertNil(engine.input(.submit(field)))
            XCTAssertNil(engine.input(.activate(try target("composer.send", next))))
            XCTAssertFalse(try draw(engine).nodes.contains { $0.id.hasPrefix("composer.") && $0.role == .button && $0.enabled })
        }
    }

    // spec[verify session.live.steer] spec[verify ui.focus.navigation]
    func testSteeringResizeRetainsOnlyTheMountedOffer() throws {
        let engine = Scene.Engine()
        var row = conversation
        row.hasWindowHeader = true
        row.composer?.action = "Queue"
        row.composer?.queues = true
        row.composer?.steers = true
        row.composer?.byteLimit = 80
        engine.show(row)
        let narrow = CGSize(width: 299, height: 460)
        engine.resize(narrow, surface: .reader)
        XCTAssertFalse(try draw(engine).nodes.contains { $0.role == .editor })
        engine.resize(.init(width: 320, height: 460), surface: .reader)
        let field = try target("composer.editor", draw(engine))
        let selection = NSRange(location: 2, length: 1)
        _ = engine.input(.draft(field, "Café", selection))
        for size in [narrow, .init(width: 560, height: 223), .init(width: 560, height: 180),
                     .init(width: 560, height: 460), narrow] {
            engine.resize(size, surface: .reader)
            let frame = try draw(engine)
            XCTAssertEqual(try target("composer.editor", frame), field)
            XCTAssertEqual(frame.focus, field.id)
            XCTAssertEqual(frame.selection, selection)
            let box = try XCTUnwrap(frame.nodes.first { $0.role == .editor }).rect
            let area = CGRect(origin: .zero, size: size)
            XCTAssertTrue(area.contains(box))
            var right = box.minX
            for key in ["composer.bytes", "composer.steer", "composer.send"] {
                let action = try XCTUnwrap(frame.nodes.first { $0.id == key })
                XCTAssertTrue(box.contains(action.rect))
                XCTAssertGreaterThan(action.rect.minX, right)
                XCTAssertLessThan(Scene.ReplyLayout.textBox(box).maxY, action.rect.minY)
                right = action.rect.maxX
            }
        }
        row.composer = .init(epoch: field.epoch + 1, draft: "Fresh", canSubmit: true, queues: true, steers: true)
        engine.show(row)
        XCTAssertFalse(try draw(engine).nodes.contains { $0.role == .editor })
        XCTAssertNil(engine.input(.submit(field)))
    }

    // spec[verify session.grid.scale]
    func testPublishedIndexFollowsReorderingAndRetiresReplacedActions() throws {
        var frames = Scene.FrameBuilder()
        let area = CGRect(origin: .zero, size: wide)
        var first = Scene.Node(id: "first", rect: area, clip: area, style: .button,
                               role: .button, label: "Café", target: .init(id: "first", epoch: 1, intent: .close))
        let second = Scene.Node(id: "second", rect: area, clip: area, style: .button, role: .button,
                                target: .init(id: "second", epoch: 2, intent: .inspect))
        let original = try XCTUnwrap(frames.publish([first, second], size: wide, focus: first.id))
        XCTAssertNil(frames.publish([first, second], size: wide, focus: first.id))
        XCTAssertEqual(frames.last?.revision, original.revision)
        let reordered = try XCTUnwrap(frames.publish([second, first], size: wide, focus: first.id))
        XCTAssertTrue(reordered.changed.isEmpty)
        XCTAssertTrue(reordered.removed.isEmpty)
        XCTAssertEqual(reordered.hit(CGPoint(x: 20, y: 20)), frames[first.id]?.target)
        XCTAssertEqual(frames[second.id]?.target, second.target)

        first.label = "Cafe\u{301}"
        let spelling = try XCTUnwrap(frames.publish([second, first], size: wide, focus: first.id))
        XCTAssertEqual(spelling.changed, [first.id])
        XCTAssertEqual(frames[first.id]?.label.utf16.count, 5)
        first.target = nil
        let removed = try XCTUnwrap(frames.publish([first], size: wide, focus: first.id))
        XCTAssertEqual(removed.removed, [second.id])
        XCTAssertNil(removed.focus)
        XCTAssertNil(frames[second.id])
        XCTAssertNil(frames[first.id]?.target)
        XCTAssertEqual(original.hit(CGPoint(x: 20, y: 20)), second.target)
    }

    func testOrderChangesKeepTheSameRowAtTheSamePixelAndDoNotInheritHits() throws {
        let engine = Scene.Engine()
        engine.resize(wide, columns: 2)
        var ids = (0..<2000).map(String.init)
        XCTAssertTrue(engine.replaceOrder(ids))
        let initial = try draw(engine)
        let pressed = try XCTUnwrap(initial.hit(.init(x: 48, y: 32)))
        XCTAssertEqual(engine.input(.activate(pressed)), .select(card("0")))
        XCTAssertNil(engine.input(.scroll(.init(x: 45, y: 150), 411)))
        let scrolled = try draw(engine)
        XCTAssertTrue(scrolled.removed.contains("card.0"))
        XCTAssertNil(engine.input(.activate(pressed)))
        ids.insert(contentsOf: ["new.1", "new.2"], at: 0)
        engine.replaceOrder(ids)
        XCTAssertNil(engine.input(.activate(pressed)))
        XCTAssertNil(engine.draw(card: card, measure: measure))
        XCTAssertEqual(engine.last, scrolled)
        XCTAssertFalse(engine.replaceOrder(["row", "row"]))
        XCTAssertTrue(engine.visible.isEmpty)
        XCTAssertNil(try draw(engine).hit(.init(x: 48, y: 32)))
        XCTAssertFalse(engine.replaceOrder([""]))
        XCTAssertTrue(engine.order.isEmpty)
    }

    func testKeyboardRevealDoesNotRetargetTheReaderOrChangeItsOwner() throws {
        let engine = Scene.Engine()
        engine.resize(wide)
        engine.show(conversation)
        engine.replaceOrder((0..<2001).map(String.init))
        _ = try draw(engine)
        XCTAssertNil(engine.input(.key(.end)))
        let end = try draw(engine)
        XCTAssertEqual(end.focus, "card.2000")
        XCTAssertEqual(engine.input(.key(.enter)), .select(card("2000")))
        XCTAssertEqual(engine.reader, conversation)
        XCTAssertEqual(engine.input(.key(.escape)), .close(conversation))
        XCTAssertGreaterThan(engine.offset, 0)
        _ = engine.input(.key(.home))
        let first = try draw(engine)
        XCTAssertEqual(first.focus, "card.0")
        XCTAssertEqual(engine.offset, 0)
        XCTAssertEqual(engine.input(.key(.backTab)), .moveOutside(backwards: true))
        XCTAssertNil(try draw(engine).focus)
        XCTAssertNil(engine.input(.key(.backTab)))
        XCTAssertEqual(try draw(engine).focus, "composer.send")
        XCTAssertEqual(engine.input(.key(.tab)), .moveOutside(backwards: false))
        XCTAssertNil(try draw(engine).focus)
        XCTAssertNil(engine.input(.key(.backTab)))
        XCTAssertEqual(try draw(engine).focus, "composer.send")
        _ = engine.input(.key(.backTab))
        XCTAssertEqual(try draw(engine).focus, "composer.editor")
        XCTAssertNil(engine.input(.key(.down)))
        XCTAssertEqual(engine.selected, "0")
        engine.resize(.init(width: 340, height: 580))
        let compact = try draw(engine)
        XCTAssertTrue(engine.visible.isEmpty)
        XCTAssertTrue(compact.removed.contains("card.0"))
        XCTAssertEqual(engine.reader?.id, conversation.id)
        engine.show(nil)
        XCTAssertEqual(try draw(engine).hit(CGPoint(x: 20, y: 50))?.intent, .select("0"))
    }

    func testTypingReusesGridAndOnlyMeasuresTheEditor() throws {
        let engine = Scene.Engine()
        engine.resize(wide)
        engine.replaceOrder((0..<100_000).map(String.init))
        var reader = conversation
        engine.show(reader)
        var reads = 0
        let frame = try XCTUnwrap(engine.draw { id in
            reads += 1
            return id == "3" ? nil : self.card(id)
        } measure: { _, _, _ in 20 })
        XCTAssertLessThan(reads, 24)
        let item = try target("composer.editor", frame)
        for i in 2...1001 {
            let update = "Proof \(i)"
            let selection = NSRange(location: update.utf16.count, length: 0)
            XCTAssertEqual(engine.input(.draft(item, update, selection)), .edit(reader, update))
            reader.composer?.draft = update
            reader.composer?.edit = UInt64(i)
            engine.show(reader)
            var measured: [Scene.Style] = []
            let next = try XCTUnwrap(engine.draw { _ in
                XCTFail("Typing must not request a grid record")
                return nil
            } measure: { _, style, _ in measured.append(style); return 20 })
            XCTAssertEqual(measured, [.editor])
            XCTAssertEqual(next.changed, ["composer.editor", "composer.send"])
            XCTAssertEqual(next.selection, selection)
            XCTAssertNil(engine.draw(card: card, measure: measure))
        }
        engine.invalidateCards(["1003"])
        XCTAssertFalse(engine.needsFrame)
        engine.invalidateCards(["3"])
        XCTAssertTrue(try draw(engine).changed.contains("card.3"))
    }

    // spec[verify session.summary.generated+2]
    func testWindowShowsContextAboveOneAttributedResultWithASeparateHistoryAction() throws {
        let engine = Scene.Engine()
        engine.resize(wide)
        var message = conversation
        message.speaker = "Codex"
        message.sourceLabel = "Summary"
        message.hasWindowHeader = true
        message.status = ""
        engine.show(message)
        let frame = try draw(engine)
        let items = Dictionary(uniqueKeysWithValues: frame.nodes.map { ($0.id, $0) })
        let context = try XCTUnwrap(items["chapter"])
        XCTAssertEqual(context.text, message.chapter)
        XCTAssertEqual(context.style, .context)
        XCTAssertLessThan(context.rect.maxY, try XCTUnwrap(items["speaker"]).rect.minY)
        XCTAssertLessThan(try XCTUnwrap(items["speaker"]).rect.maxY, try XCTUnwrap(items["response"]).rect.minY)
        XCTAssertNil(items["turn"])
        XCTAssertNil(items["reader.status"])
        XCTAssertEqual(items["speaker"]?.text, "Codex  ·  Summary")
        XCTAssertEqual(items["response"]?.text, message.latest)
        XCTAssertGreaterThan(try XCTUnwrap(items["prompt"]).rect.minX,
                             try XCTUnwrap(items["response"]).rect.minX)
        let inspect = try target("reader.inspect", frame)
        XCTAssertEqual(engine.input(.activate(inspect)), .inspect(message))
        message.hasWindowHeader = false
        engine.show(message)
        let full = try draw(engine)
        XCTAssertEqual(full.nodes.first { $0.id == "chapter" }?.text, message.chapter)
        XCTAssertEqual(full.nodes.first { $0.id == "response" }?.text, message.latest)
        message.hasWindowHeader = true
        message.latest = ""
        engine.show(message)
        let fallback = try draw(engine)
        XCTAssertEqual(fallback.nodes.first { $0.id == "chapter" }?.text, message.chapter)
        XCTAssertFalse(fallback.nodes.contains { $0.id == "response" })
        message.latest = message.chapter
        engine.show(message)
        let same = try draw(engine)
        XCTAssertEqual(same.nodes.filter { $0.text == message.latest }.map(\.id), ["response"])
    }

    // spec[verify session.timeline.live-history] spec[verify summary.final.fallback]
    func testSummaryGapNamesOnlyTheFirstMissingTurnAndLeavesTheReplyInPlace() throws {
        for width: CGFloat in [196, 320, 560] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 670), surface: .reader)
            var message = conversation
            message.hasWindowHeader = true
            message.speaker = "Codex"
            message.sourceLabel = "Summary"
            message.canCheckSummaries = true
            engine.show(message)
            let complete = try draw(engine)
            XCTAssertFalse(complete.nodes.contains { $0.id == "summary.gap" })
            let editor = try XCTUnwrap(complete.nodes.first { $0.id == "composer.editor" })
            message.summaryGap = 4
            engine.show(message)
            let behind = try draw(engine)
            let answer = try XCTUnwrap(behind.nodes.first { $0.id == "response" })
            let gap = try XCTUnwrap(behind.nodes.first { $0.id == "summary.gap" })
            let more = try XCTUnwrap(behind.nodes.first { $0.id == "reader.inspect" })
            XCTAssertEqual(gap.identifier, "vapor.reader.summary.gap")
            XCTAssertEqual(gap.label, "No summary yet for turn 4.")
            XCTAssertEqual(gap.label, gap.text)
            XCTAssertEqual(gap.role, .text)
            XCTAssertNil(gap.target)
            XCTAssertLessThan(answer.rect.maxY, gap.rect.minY)
            XCTAssertLessThan(gap.rect.maxY, more.rect.minY)
            XCTAssertEqual(answer.text, message.latest)
            XCTAssertEqual(behind.nodes.first { $0.id == "composer.editor" }, editor)
            message.preview = .init(turn: 4, request: nil, response: nil)
            engine.show(message)
            let live = try draw(engine)
            XCTAssertFalse(live.nodes.contains { $0.id == "summary.gap" })
            XCTAssertEqual(live.nodes.first { $0.id == "pending.status" }?.text, "Summarizing turn 4")
            message.preview = nil
            message.summaryGap = nil
            engine.show(message)
            let updated = try draw(engine)
            XCTAssertFalse(updated.nodes.contains { $0.id == "summary.gap" || $0.id == "pending.status" })
            XCTAssertEqual(updated.nodes.first { $0.id == "composer.editor" }, editor)
        }
    }

    func testCheckSummariesIsReachableBesideHistoryUntilAResultArrives() throws {
        for width: CGFloat in [196, 320, 560] {
            let engine = Scene.Engine()
            engine.resize(CGSize(width: width, height: 670), surface: .reader)
            var message = conversation
            message.hasWindowHeader = true
            message.chapter = ""
            message.latest = ""
            message.canCheckSummaries = true
            let offer = message.composer
            message.composer = nil
            engine.show(message)
            let frame = try draw(engine)
            let check = try XCTUnwrap(frame.nodes.first { $0.id == "reader.summaries" })
            let history = try XCTUnwrap(frame.nodes.first { $0.id == "reader.inspect" })
            let action = try XCTUnwrap(check.target)
            XCTAssertEqual(check.role, .button)
            XCTAssertEqual(check.identifier, "vapor.reader.summaries")
            XCTAssertEqual(check.label, "Check summaries on this Mac")
            XCTAssertEqual(frame.hit(CGPoint(x: check.rect.midX, y: check.rect.midY)), action)
            XCTAssertFalse(check.rect.intersects(history.rect))
            XCTAssertEqual(check.rect.minY == history.rect.minY, width >= 320)
            XCTAssertNil(engine.input(.key(.tab)))
            XCTAssertEqual(try draw(engine).focus, history.id)
            XCTAssertNil(engine.input(.key(.tab)))
            XCTAssertEqual(try draw(engine).focus, check.id)
            message.composer = offer
            engine.show(message)
            let ready = try draw(engine)
            let editor = try XCTUnwrap(ready.nodes.first { $0.id == "composer.editor" })
            let retained = try XCTUnwrap(ready.nodes.first { $0.id == check.id })
            XCTAssertLessThan(retained.rect.maxY, editor.rect.minY)
            XCTAssertEqual(ready.focus, check.id)
            XCTAssertEqual(engine.input(.key(.enter)), .summaries(message))
            message.canCheckSummaries = false
            message.latest = "Proof sent."
            engine.show(message)
            XCTAssertNil(engine.input(.activate(action)))
            let updated = try draw(engine)
            XCTAssertTrue(updated.removed.contains(check.id))
            XCTAssertEqual(updated.nodes.first { $0.id == editor.id }?.text, "Café")
        }
    }

    func testComposerIncludesItsActionAndNeverObstructsTheInputOrCorrection() throws {
        for width: CGFloat in [196, 220, 320, 400, 540, 816] {
            for height: CGFloat in [224, 308, 602, 920] {
                let area = CGRect(x: 63, y: 17, width: width, height: height)
                var transcript = Scene.Conversation()
                var message = conversation
                message.hasWindowHeader = true
                message.composer?.byteLimit = 83
                message.composer?.draft = "Café\nline"
                message.composer?.note = "Keep the reply on one line."
                message.composer?.canSubmit = false
                var nodes = [Scene.Node]()
                transcript.place(message, in: area, submitted: false, measure: { _, style, _ in
                    style == .editor ? 500 : 20
                }, into: &nodes)
                let items = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
                let box = try XCTUnwrap(items["composer.editor"]).rect
                let send = try XCTUnwrap(items["composer.send"])
                XCTAssertTrue(area.contains(box))
                XCTAssertTrue(box.contains(send.rect))
                XCTAssertFalse(send.enabled)
                XCTAssertEqual(items["composer.bytes"]?.text, "10/83")
                let editor = Scene.ReplyLayout.textBox(box)
                XCTAssertGreaterThanOrEqual(editor.height, 20)
                XCTAssertLessThan(editor.maxY, send.rect.minY)
                let correction = try XCTUnwrap(items["composer.note"]).rect
                XCTAssertGreaterThan(correction.minY, box.maxY)
                XCTAssertTrue(area.contains(correction))
            }
        }
    }

    func testDisabledQueueActionConsumesTheHitAndNeverTargetsTheEditorUnderneath() throws {
        let engine = Scene.Engine()
        engine.resize(wide)
        var message = conversation
        message.composer?.action = "Queue"
        message.composer?.queues = true
        message.composer?.canSubmit = false
        engine.show(message)
        let frame = try draw(engine)
        let field = try XCTUnwrap(frame.nodes.first { $0.id == "composer.editor" })
        let action = try XCTUnwrap(frame.nodes.first { $0.id == "composer.send" })
        XCTAssertEqual(action.label, "Queue")
        XCTAssertTrue(frame.nodes.contains { $0.id == "composer.wait" })
        XCTAssertNil(frame.hit(CGPoint(x: action.rect.midX, y: action.rect.midY)))
        XCTAssertEqual(frame.hit(CGPoint(x: field.rect.minX + 13, y: field.rect.minY + 16)), field.target)
    }

    func testReaderTargetsRejectPriorDraftPermissionAndSession() throws {
        let engine = Scene.Engine()
        engine.resize(wide, surface: .reader)
        var reader = conversation
        engine.show(reader)
        let initial = try draw(engine)
        let send = try target("composer.send", initial)
        let edit = try target("composer.editor", initial)
        let close = try target("reader.close", initial)
        let inspect = try target("reader.inspect", initial)
        let decomposed = "Cafe\u{301}"
        XCTAssertNil(engine.input(.draft(edit, "bad", NSRange(location: .max, length: .max))))
        XCTAssertEqual(engine.input(.draft(edit, decomposed, NSRange(location: 5, length: 0))), .edit(reader, decomposed))
        reader.composer?.draft = decomposed
        reader.composer?.edit = 2
        engine.show(reader)
        XCTAssertNil(engine.input(.activate(send)))
        XCTAssertTrue(try draw(engine).changed.contains("composer.editor"))
        reader.composer?.draft = "Café"
        reader.composer?.edit = 3
        engine.show(reader)
        XCTAssertNil(engine.selection)
        XCTAssertNil(engine.input(.activate(send)))
        XCTAssertEqual(engine.input(.submit(edit)), .submit(reader))
        XCTAssertNil(engine.input(.submit(edit)))
        let disabled = try draw(engine)
        let rect = try XCTUnwrap(disabled.nodes.first { $0.id == send.id }?.rect)
        XCTAssertNil(disabled.hit(.init(x: rect.midX, y: rect.midY)))
        engine.refused(reader)
        XCTAssertEqual(try draw(engine).hit(.init(x: rect.midX, y: rect.midY))?.edit, 3)
        var next = Scene.Reader(id: "other", epoch: reader.epoch, title: "Other", composer: reader.composer)
        engine.show(next)
        XCTAssertNil(engine.input(.draft(edit, "bad", .init(location: 3, length: 0))))
        XCTAssertNil(engine.input(.submit(edit)))
        XCTAssertNil(engine.input(.activate(close)))
        XCTAssertNil(engine.input(.activate(inspect)))
        let session = try draw(engine)
        let secondSend = try target("composer.send", session)
        let secondEdit = try target("composer.editor", session)
        next.composer = nil
        engine.show(next)
        XCTAssertNil(engine.input(.activate(secondSend)))
        XCTAssertNil(engine.input(.submit(secondEdit)))
        engine.appearanceChanged()
        let invalidated = try draw(engine)
        XCTAssertTrue(invalidated.removed.isSuperset(of: ["composer.send", "composer.editor"]))
        XCTAssertEqual(invalidated.changed, Set(invalidated.nodes.map(\.id)))
    }

    // spec[verify session.timeline.live-history] spec[verify session.timeline.chapter-reader]
    func testReadPastFiveLinesOfTheOpeningRequestAndWrapTheChapterName() throws {
        for width: CGFloat in [320, 760] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 510), surface: .reader)
            var reader = conversation
            reader.hasWindowHeader = true
            reader.speaker = "Codex"
            reader.launchPrompt = (1...30).map { "Check illustration \($0)." }.joined(separator: "\n")
            reader.chapterTitle = "Print proofs for every library in the county"
            let point = CGPoint(x: 80, y: 110)
            var promptMeasures = 0
            func render() throws -> Scene.Frame {
                engine.show(reader)
                let next = engine.draw(card: card, measure: { _, style, _ in
                    if style == .request {
                        promptMeasures += 1
                        return 600
                    }
                    return style == .title && width < 400 ? 40 : 20
                })
                return try XCTUnwrap(next ?? engine.last)
            }
            let end = try render()
            let title = try XCTUnwrap(end.nodes.first { $0.id == "chapter.title" })
            XCTAssertEqual(title.maxLines, 0)
            XCTAssertEqual(title.visibleRect.height, width < 400 ? 40 : 20)
            let chapter = try XCTUnwrap(end.nodes.first { $0.id == "chapter" })
            XCTAssertLessThanOrEqual(title.rect.maxY, chapter.rect.minY)
            XCTAssertTrue(end.nodes.contains { $0.id == "reader.inspect" })
            XCTAssertTrue(end.nodes.contains { $0.id == "response" && $0.text == reader.latest })
            _ = engine.input(.scroll(point, -10_000))
            let start = try render()
            let prompt = try XCTUnwrap(start.nodes.first { $0.id == "prompt" })
            XCTAssertEqual(prompt.maxLines, 0)
            XCTAssertEqual(prompt.rect.height, 600)
            XCTAssertEqual(prompt.visibleRect.minY, prompt.rect.minY)
            XCTAssertEqual(prompt.text, reader.launchPrompt)
            _ = engine.input(.scroll(point, 150))
            let middle = try XCTUnwrap(render().nodes.first { $0.id == "prompt" })
            XCTAssertEqual(middle.rect.minY, prompt.rect.minY - 150)
            XCTAssertLessThan(middle.visibleRect.height, middle.rect.height)
            XCTAssertEqual(promptMeasures, 1)
            reader.launchPrompt = ""
            reader.chapterTitle = nil
            let withdrawn = try render()
            XCTAssertFalse(withdrawn.nodes.contains { ["prompt", "bubble", "chapter.title"].contains($0.id) })
            XCTAssertTrue(withdrawn.nodes.contains { $0.id == "response" && $0.text == reader.latest })
        }
    }

    // spec[verify session.timeline.chapter-reader] spec[verify session.timeline.live-history]
    func testReturnToTheSummaryAboveALongReplyWithoutChangingTheDraft() throws {
        for width: CGFloat in [196, 320, 560] {
            let engine = Scene.Engine()
            engine.resize(.init(width: width, height: 500), surface: .reader)
            var message = conversation
            message.hasWindowHeader = true
            message.speaker = "Codex"
            message.canCheckSummaries = true
            message.chapterText = .init(revision: 15, text: message.chapter, runs: [])
            message.sourceLabel = "Reply preview"
            message.responseText = .init(revision: 16, text: message.latest, runs: [])
            var layouts = 0
            func render() throws -> Scene.Frame {
                try XCTUnwrap(engine.draw(card: card, measure: { text, _, _ in
                    layouts += 1
                    return text == message.latest ? 1050 : 20
                }))
            }

            engine.show(message)
            let end = try render()
            let editor = try target("composer.editor", end)
            let range = NSRange(location: 2, length: 1)
            XCTAssertNil(engine.input(.draft(editor, "Café", range)))
            let start = try render()
            let measured = layouts
            XCTAssertFalse(start.nodes.contains { $0.id == "chapter" })
            let link = try XCTUnwrap(start.nodes.first { $0.id == "reader.toSummary" })
            XCTAssertEqual(link.label, "Go to summary")
            XCTAssertEqual(link.visibleRect, link.rect)
            let up = try XCTUnwrap(link.target)
            XCTAssertEqual(start.hit(.init(x: link.rect.midX, y: link.rect.midY)), up)
            for id in ["reader.inspect", "reader.summaries", "composer.editor"] {
                let other = try XCTUnwrap(start.nodes.first { $0.id == id })
                XCTAssertFalse(link.visibleRect.intersects(other.visibleRect))
            }
            XCTAssertNil(engine.input(.activate(up)))
            let earlier = try render()
            let summary = try XCTUnwrap(earlier.nodes.first { $0.id == "chapter" })
            XCTAssertEqual(summary.visibleRect, summary.rect)
            XCTAssertEqual(earlier.focus, editor.id)
            XCTAssertEqual(earlier.selection, range)
            XCTAssertEqual(try target("composer.editor", earlier), editor)
            let down = try target("reader.toLatest", earlier)
            XCTAssertNil(engine.input(.activate(down)))
            let latest = try render()
            XCTAssertEqual(latest.nodes, start.nodes)
            XCTAssertEqual(latest.selection, range)
            XCTAssertEqual(engine.reader?.composer?.draft, "Café")
            XCTAssertEqual(layouts, measured)

            XCTAssertNil(engine.input(.focus(up)))
            XCTAssertNil(engine.input(.key(.enter)))
            XCTAssertEqual(try render().focus, down.id)
            XCTAssertNil(engine.input(.key(.enter)))
            XCTAssertEqual(try render().focus, up.id)
            XCTAssertEqual(layouts, measured)

            // A queued press cannot navigate to a new chapter with the same name.
            message.chapterText = .init(revision: 30, text: message.chapter, runs: [])
            engine.show(message)
            XCTAssertNil(engine.input(.activate(up)))
            let replacement = try render()
            XCTAssertFalse(replacement.nodes.contains { $0.id == "chapter" })
            XCTAssertNotEqual(try target("reader.toSummary", replacement), up)
            message.chapterText = nil
            message.chapter = ""
            engine.show(message)
            let withdrawn = try render()
            XCTAssertFalse(withdrawn.nodes.contains { $0.id == "reader.toSummary" || $0.id == "reader.toLatest" })
            XCTAssertTrue(withdrawn.nodes.contains { $0.id == "reader.inspect" })
            XCTAssertEqual(withdrawn.selection, range)
        }
    }

    func testOnlyAGeneratedResultCanOfferTheJumpAndWithdrawingItCancelsAQueuedJump() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 500), surface: .reader)
        var message = conversation
        message.hasWindowHeader = true
        message.chapter = ""
        message.speaker = "Codex"
        message.responseText = .init(revision: 17, text: message.latest, runs: [])
        func render() throws -> Scene.Frame {
            engine.show(message)
            return try XCTUnwrap(engine.draw(card: card, measure: { _, style, _ in style == .body ? 1000 : 20 }))
        }
        let original = try render()
        XCTAssertFalse(original.nodes.contains { $0.id == "reader.toSummary" })
        message.responseIsSummary = true
        message.sourceLabel = "Summary"
        let end = try render()
        let up = try target("reader.toSummary", end)
        XCTAssertNil(engine.input(.activate(up)))
        message.responseText = .init(revision: 18, text: message.latest, runs: [])
        let replaced = try render()
        XCTAssertFalse(replaced.nodes.contains { $0.id == "reader.toLatest" })
        XCTAssertEqual(try target("reader.toSummary", replaced).edit, 18)
        XCTAssertNil(engine.input(.activate(try target("reader.toSummary", replaced))))
        let top = try render()
        let reply = try XCTUnwrap(top.nodes.first { $0.id == "response" })
        XCTAssertEqual(reply.visibleRect.minY, reply.rect.minY)
        XCTAssertTrue(top.nodes.contains { $0.id == "speaker" && $0.text == "Codex  ·  Summary" })
        XCTAssertNil(engine.input(.scroll(.init(x: 110, y: 120), 5000)))
        let scrolled = try render()
        XCTAssertEqual(scrolled.nodes, replaced.nodes)
        XCTAssertNil(engine.input(.scroll(.init(x: 110, y: 120), -5000)))
        XCTAssertFalse(try render().nodes.contains { $0.id == "reader.toLatest" })
    }

    func testJumpShowsSummaryTextUnderAWrappedTitleInAShortWindow() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 196, height: 224), surface: .reader)
        var message = conversation
        message.hasWindowHeader = true
        message.speaker = "Codex"
        message.chapterTitle = String(repeating: "Print proof ", count: 8)
        message.chapterText = .init(revision: 6, text: message.chapter, runs: [])
        engine.show(message)
        func render() throws -> Scene.Frame {
            try XCTUnwrap(engine.draw(card: card, measure: { _, style, _ in
                switch style {
                case .title: 85
                case .body: 600
                case .context: 100
                default: 20
                }
            }))
        }
        XCTAssertNil(engine.input(.activate(try target("reader.toSummary", render()))))
        let jump = try render()
        let summary = try XCTUnwrap(jump.nodes.first { $0.id == "chapter" })
        XCTAssertEqual(summary.visibleRect.minY, summary.rect.minY)
        XCTAssertGreaterThanOrEqual(summary.visibleRect.height, 20)
        XCTAssertTrue(jump.nodes.contains { $0.id == "reader.toLatest" })
        XCTAssertNil(engine.input(.scroll(.init(x: 98, y: 57), -95)))
        let above = try render()
        XCTAssertEqual(above.nodes.first { $0.id == "chapter.title" }?.text, message.chapterTitle)
    }

    func testShortRepliesAndOriginalsDoNotOfferExtraNavigation() throws {
        let engine = Scene.Engine()
        engine.resize(wide, surface: .reader)
        var message = conversation
        message.hasWindowHeader = true
        let result = Scene.Passage(revision: 20, text: "The cover is ready.", runs: [])
        message.completed = .init(number: 3, generated: true, passage: result)
        engine.show(message)
        XCTAssertFalse(try draw(engine).nodes.contains { $0.id == "reader.toSummary" || $0.id == "reader.toLatest" })
        engine.appearanceChanged()
        func longReply() throws -> Scene.Frame {
            try XCTUnwrap(engine.draw(card: card, measure: { text, _, _ in text == message.latest ? 1800 : 20 }))
        }
        let tail = try longReply()
        let go = try target("reader.toSummary", tail)
        XCTAssertNil(engine.input(.activate(go)))
        let chapter = try longReply()
        XCTAssertEqual(chapter.nodes.first { $0.id == "turn.summary" }?.text, result.text)
        XCTAssertEqual(chapter.nodes.first { $0.id == "turn.label" }?.text, "Turn 3  ·  Summary")
        message.completed = .init(number: 3, generated: false, passage: result)
        engine.show(message)
        XCTAssertNil(engine.input(.scroll(.init(x: 100, y: 140), 5000)))
        XCTAssertFalse(try longReply().nodes.contains { $0.id == "reader.toSummary" || $0.id == "reader.toLatest" })
    }

    func testReaderScrollIsClippedIndependentAndAnchoredWhenANewResultArrives() throws {
        let engine = Scene.Engine()
        engine.resize(wide)
        engine.replaceOrder((0..<100).map(String.init))
        var reader = conversation
        engine.show(reader)
        let point = CGPoint(x: wide.width - 100, y: 104)
        var height: CGFloat = 1800
        func render() throws -> Scene.Frame {
            try XCTUnwrap(engine.draw(card: self.card, measure: { _, style, _ in
                style == .body ? height : 20
            }))
        }
        let latest = try render()
        XCTAssertTrue(latest.nodes.contains { $0.id == "reader.inspect" })
        _ = engine.input(.scroll(point, -400))
        let back = try render()
        XCTAssertFalse(back.nodes.contains { $0.id == "reader.inspect" })
        XCTAssertEqual(engine.offset, 0)
        let anchor = try XCTUnwrap(back.nodes.first { $0.id == "response" }?.rect.minY)
        reader.latest += " End of pass"
        height += 500
        engine.show(reader)
        let revised = try render()
        XCTAssertEqual(revised.nodes.first { $0.id == "response" }?.rect.minY, anchor)
        _ = engine.input(.scroll(point, -5000))
        let beginning = try render()
        XCTAssertTrue(beginning.nodes.contains { $0.id == "prompt" })
        let entry = try XCTUnwrap(beginning.nodes.first { $0.id == "composer.editor" })
        XCTAssertEqual(beginning.hit(.init(x: entry.rect.midX, y: entry.rect.midY))?.intent, .edit)
        _ = engine.input(.scroll(point, .infinity))
        XCTAssertFalse(engine.needsFrame)
    }

    // spec[verify session.timeline.live-history] spec[verify session.timeline.chapter-reader]
    func testAChapterThatArrivesAboveTheReplyDoesNotMoveTheTextBeingRead() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 320, height: 510), surface: .reader)
        var reader = conversation
        reader.hasWindowHeader = true
        reader.speaker = "Codex"
        reader.chapter = ""
        let original = reader.latest
        reader.responseText = .init(revision: 41, text: original, runs: [])
        func render() throws -> Scene.Frame {
            engine.show(reader)
            let next = engine.draw(card: card, measure: { text, style, _ in
                switch style {
                case .body where text == original: 1_800
                case .context: 134
                default: 20
                }
            })
            // A change entirely above the viewport need not repaint.
            return try XCTUnwrap(next ?? engine.last)
        }
        func position(_ frame: Scene.Frame, id: String = "response") throws -> CGFloat {
            let row = try XCTUnwrap(frame.nodes.first { $0.id == id })
            return row.visibleRect.minY - row.rect.minY
        }
        let bottom = try render()
        XCTAssertTrue(bottom.nodes.contains { $0.id == "reader.inspect" })
        let point = CGPoint(x: 80, y: 110)
        _ = engine.input(.scroll(point, -440))
        let reading = try position(render())
        XCTAssertGreaterThan(reading, 400)
        reader.chapterTitle = "Print run"
        reader.chapter = "The cover is ready."
        XCTAssertEqual(try position(render()), reading)
        _ = engine.input(.scroll(point, 37))
        XCTAssertEqual(try position(render()), reading + 37)
        // A withdrawn chapter cannot leave space, stale links or a jump.
        reader.chapterTitle = nil
        reader.chapter = ""
        XCTAssertEqual(try position(render()), reading + 37)
        // A newer reply takes over the response row. Its predecessor is
        // still visible as a completed turn, with entirely new actions.
        reader.completed = .init(number: 3, generated: true, passage: .init(revision: 42, text: original, runs: []))
        reader.latest = "Sent."
        reader.responseText = .init(revision: 43, text: reader.latest, runs: [])
        let newer = try render()
        XCTAssertEqual(try position(newer, id: "turn.summary"), reading + 37)
        XCTAssertFalse(newer.nodes.contains { $0.id == "reader.inspect" })
        _ = engine.input(.scroll(point, -10_000))
        XCTAssertTrue(try render().nodes.contains { $0.id == "prompt" })
        reader.chapter = "Confirmed the page order."
        XCTAssertTrue(try render().nodes.contains { $0.id == "prompt" })
        _ = engine.input(.scroll(point, 10_000))
        XCTAssertTrue(try render().nodes.contains { $0.id == "reader.inspect" })
        reader.chapter = ""
        XCTAssertTrue(try render().nodes.contains { $0.id == "reader.inspect" })
    }

    func testMenuAnchorStaysInsideTheVisiblePartOfTheButton() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 726, height: 395))
        engine.replaceOrder((0..<20).map(String.init))
        _ = try draw(engine)
        engine.hover("0")
        let initial = try draw(engine)
        let button = try XCTUnwrap(initial.nodes.first { $0.target?.intent == .action("menu") })
        let distance = button.rect.midY - engine.layout.grid.minY
        _ = engine.input(.scroll(.init(x: 100, y: 100), distance))
        engine.hover("0")
        let frame = try draw(engine)
        let clipped = try XCTUnwrap(frame.nodes.first { $0.id == button.id })
        XCTAssertLessThan(clipped.visibleRect.height, button.rect.height)
        let target = try XCTUnwrap(clipped.target)
        guard case let .menu(row, point) = engine.input(.activate(target)) else {
            return XCTFail("A visible menu must open from the keyboard")
        }
        XCTAssertEqual(row.id, "0")
        XCTAssertTrue(clipped.visibleRect.contains(point))
        XCTAssertEqual(frame.hit(point), target)
        engine.hover(nil)
        XCTAssertNil(engine.input(.activate(target)))
    }

    func testClippedRowsAndHugeWheelDeltasDoNotProducePhantomTargets() throws {
        let engine = Scene.Engine()
        engine.resize(.init(width: 726, height: 395))
        engine.replaceOrder((0..<1500).map(String.init))
        _ = try draw(engine)
        let point = CGPoint(x: 100, y: 100)
        for delta: CGFloat in [12, 11, 42, 1, -3, 369, 3600, -300, .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
            _ = engine.input(.scroll(point, delta))
            let frame = try draw(engine)
            XCTAssertLessThanOrEqual(engine.visible.count, 10)
            for node in frame.nodes where node.role == .button {
                let box = node.visibleRect
                XCTAssertFalse(box.isEmpty)
                XCTAssertEqual(frame.hit(.init(x: box.midX, y: box.midY)), node.target)
                XCTAssertTrue(engine.layout.grid.contains(box))
            }
        }
        XCTAssertEqual(engine.offset, 0)
        engine.resize(.init(width: CGFloat.nan, height: CGFloat.infinity))
        XCTAssertEqual(try draw(engine).size, .zero)
        XCTAssertTrue(engine.visible.isEmpty)
    }
}
