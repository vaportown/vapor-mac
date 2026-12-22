// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionReadingTests: XCTestCase {
    // spec[verify session.timeline.live-history] spec[verify session.summary.generated+2]
    // spec[verify session.live.revocation] spec[verify markdown.source.utf8]
    func testCompletedSummaryStaysAboveANewerReplyAndItsLinksExpireBeforeRepaint() throws {
        let fixture = try ReaderScrollFixture()
        let store = fixture.store
        let task = fixture.tasks[0]
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        model.syncSelection(store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        XCTAssertTrue(bindings.select(try XCTUnwrap(bindings.card(task))))
        let features = DaemonFeatures(version: "fixture", features: [
            "history-session-summaries-v2", "history-reply-excerpt-v1"
        ], host: "studio")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let trail = try XCTUnwrap(batch.tasks.first?.trailID)
        let session = try XCTUnwrap(task.sessionId)
        func summary(_ latest: String, chapter: String = "The cover fits.", title: String? = nil,
                     reply: String? = "Uploaded the proof.") throws -> SessionSummary {
            var context: [String: Any] = ["first_turn": 1, "last_turn": 3, "summary": chapter]
            context["title"] = title
            var row: [String: Any] = [
                "task_id": task.id, "session_id": session, "trail_session_id": trail, "source": "supplied_digests",
                "chapter": context,
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": latest], "pending_from": 4
            ]
            if let reply {
                row["reply_excerpt"] = ["turn": 5, "exchange_id": "e5", "summary": reply]
            } else {
                row["pending_turn"] = ["turn": 4, "exchange_id": "e4", "request": "Sign it.", "response": "Signing."]
            }
            let data = try JSONSerialization.data(withJSONObject: ["host_id": batch.hostID, "sessions": [row]])
            return try XCTUnwrap(batch.read(data).first)
        }
        let engine = VaporScene.Engine()
        engine.resize(CGSize(width: 320, height: 640), surface: .reader)
        let cache = store.summaries
        @MainActor func draw(_ summary: SessionSummary?) throws -> VaporScene.Frame {
            cache.installFixture([summary].compactMap { $0 }, store: store)
            var reader = try XCTUnwrap(bindings.reader())
            reader.hasWindowHeader = true
            engine.show(reader)
            return try XCTUnwrap(engine.draw(card: { _ in nil }, typeset: { passage, _, _ in
                var text = VaporScene.Typeset(height: 20)
                for i in passage.runs.indices where passage.runs[i].address != nil {
                    text.links[i] = [CGRect(x: 0, y: 0, width: 70, height: 18)]
                }
                return text
            }, measure: { _, _, _ in 20 }))
        }
        let url = "https://press.invalid/K"
        let corrected = "https://press.invalid/\u{212a}"
        let original = try summary("Signed [the proof](\(url)).")
        let frame = try draw(original)
        let ids = ["chapter", "turn.label", "turn.summary", "speaker", "response"]
        let rows = frame.nodes.filter { ids.contains($0.id) }
        XCTAssertEqual(rows.map(\.id), ids)
        XCTAssertEqual(rows.map(\.text), ["The cover fits.", "Turn 3  ·  Summary", "Signed the proof.",
                                           "\(task.provider.displayName)  ·  Reply preview", "Uploaded the proof."])
        let gap = try XCTUnwrap(frame.nodes.first { $0.id == "summary.gap" })
        XCTAssertEqual(gap.text, "No summary yet for turn 4.")
        XCTAssertEqual(gap.label, gap.text)
        XCTAssertLessThan(try XCTUnwrap(rows.last).rect.maxY, gap.rect.minY)
        let digest = try XCTUnwrap(rows.first { $0.id == "turn.summary" }?.passage)
        let reply = try XCTUnwrap(rows.last?.passage)
        let target = try XCTUnwrap(frame.nodes.first { $0.link?.passage === digest }?.target)
        XCTAssertTrue(bindings.permits(digest, target: target))
        XCTAssertEqual(engine.input(.activate(target)), .review(target))
        XCTAssertTrue(digest.copy(NSRange(location: 7, length: 9)).utf8.elementsEqual(url.utf8))
        XCTAssertTrue(bindings.reader()?.contains(digest) == true)
        cache.installFixture([try summary("Signed [the proof](\(corrected)).")], store: store)
        XCTAssertFalse(bindings.permits(digest))
        XCTAssertFalse(bindings.permits(digest, target: target))
        XCTAssertTrue(bindings.permits(reply))
        cache.installFixture([original], store: store)
        XCTAssertFalse(bindings.permits(digest))

        let sameChapter = try draw(summary("Cover ready.", chapter: "Cover ready.", title: "Cover ready."))
        XCTAssertEqual(sameChapter.nodes.filter { $0.text == "Cover ready." }.map(\.id), ["turn.summary"])
        let sameReply = try draw(summary("Uploaded the proof."))
        XCTAssertEqual(sameReply.nodes.filter { $0.text == "Uploaded the proof." }.map(\.id), ["turn.summary", "response"])
        XCTAssertEqual(sameReply.nodes.first { $0.id == "turn.label" }?.text, "Turn 3  ·  Summary")
        let status = try draw(summary("Summary unavailable. Turn failed."))
        XCTAssertEqual(status.nodes.first { $0.id == "turn.label" }?.text, "Turn 3")
        let restored = try draw(original)
        let fresh = try XCTUnwrap(restored.nodes.first { $0.id == "turn.summary" }?.passage)
        XCTAssertFalse(digest === fresh)
        XCTAssertTrue(bindings.permits(fresh))
        cache.installFixture([], store: store)
        cache.installFixture([original], store: store)
        XCTAssertFalse(bindings.permits(fresh))
        XCTAssertFalse(bindings.permits(reply))
        let pending = try summary("Cover ready.", reply: nil)
        let preview = try draw(pending)
        XCTAssertFalse(preview.nodes.contains { $0.id == "summary.gap" })
        XCTAssertFalse(preview.nodes.contains { $0.id == "turn.summary" })
        let temporary = try XCTUnwrap(preview.nodes.first { $0.id == "pending.response" }?.passage)
        let expired = try draw(pending.withoutPreview())
        XCTAssertFalse(bindings.permits(temporary))
        XCTAssertEqual(expired.nodes.first { $0.id == "summary.gap" }?.text, gap.text)
        XCTAssertEqual(expired.nodes.filter { $0.text == "Cover ready." }.map(\.id), ["response"])
        let withdrawn = try draw(nil)
        XCTAssertFalse(withdrawn.nodes.contains { $0.id == "summary.gap" })
        XCTAssertFalse(withdrawn.nodes.contains { $0.passage != nil })
    }

    // spec[verify summary.pending.original] spec[verify session.title.regenerated]
    // spec[verify session.live.revocation] spec[verify summary.final.fallback]
    func testPendingOriginalsAreScopedToTheCurrentTurnAndWithdrawBeforeTheNextFrame() throws {
        let fixture = try ReaderScrollFixture()
        let store = fixture.store
        let task = fixture.tasks[0]
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        model.syncSelection(store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        XCTAssertTrue(bindings.select(try XCTUnwrap(bindings.card(task))))
        let features = DaemonFeatures(version: "fixture", features: ["history-session-summaries-v2"], host: "studio")
        let batch = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let trail = try XCTUnwrap(batch.tasks.first?.trailID)
        func summary(activity: Bool = false, title: String = "Proof corrections", latest: String = "Press ready.",
                     pending: String? = nil) throws -> SessionSummary {
            var row: [String: Any] = [
                "task_id": task.id, "session_id": try XCTUnwrap(task.sessionId), "trail_session_id": trail,
                "source": activity ? "indexed_activity" : "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 1, "title": title, "summary": "The cover fits."],
                "latest_turn": ["turn": 1, "exchange_id": "e1", "summary": latest]
            ]
            if let pending {
                let number = activity ? 1 : 2
                row["pending_from"] = number
                row["pending_turn"] = ["turn": number, "exchange_id": "e\(number)",
                                       "request": "Which proof?", "response": pending]
            }
            let data = try JSONSerialization.data(withJSONObject: ["host_id": batch.hostID, "sessions": [row]])
            return try XCTUnwrap(batch.read(data).first)
        }
        let cache = store.summaries
        let text = "See [the proof](https://press.invalid/first)."
        cache.installFixture([try summary(activity: true, pending: text)], store: store)
        let first = try XCTUnwrap(bindings.reader())
        XCTAssertNil(first.chapterTitle)
        XCTAssertFalse(first.canCheckSummaries)
        XCTAssertTrue(first.chapter.isEmpty && first.latest.isEmpty)
        XCTAssertEqual(first.preview?.turn, 1)
        XCTAssertEqual(first.preview?.response?.text, "See the proof.")
        let next = try summary(pending: text)
        cache.installFixture([next], store: store)
        XCTAssertFalse(bindings.permits(try XCTUnwrap(first.preview?.response)))
        let second = try XCTUnwrap(bindings.reader())
        XCTAssertEqual(second.epoch, first.epoch)
        XCTAssertEqual(second.chapterTitle, "Proof corrections")
        XCTAssertEqual(second.latest, "Press ready.")
        let heading = try XCTUnwrap(second.titleText)
        let context = try XCTUnwrap(second.chapterText)
        let result = try XCTUnwrap(second.responseText)
        XCTAssertEqual(heading.text, second.chapterTitle)
        XCTAssertTrue([heading, context, result].allSatisfy { bindings.permits($0) })
        let request = try XCTUnwrap(second.preview?.request)
        let reply = try XCTUnwrap(second.preview?.response)
        XCTAssertEqual(request.text, "Which proof?")
        XCTAssertEqual(reply.runs.compactMap(\.address), ["https://press.invalid/first"])
        XCTAssertTrue(bindings.permits(request))
        XCTAssertTrue(bindings.permits(reply))
        XCTAssertTrue(bindings.reader()?.preview?.response === reply)
        cache.installFixture([next.withoutPreview()], store: store)
        cache.installFixture([next], store: store)
        XCTAssertFalse(bindings.permits(request))
        XCTAssertFalse(bindings.permits(reply))
        XCTAssertFalse(bindings.reader()?.preview?.response === reply)
        cache.installFixture([try summary(title: first.title, latest: "Summary unavailable. Turn failed.")], store: store)
        XCTAssertFalse(bindings.permits(heading))
        XCTAssertFalse(bindings.permits(result))
        XCTAssertTrue(bindings.permits(context))
        let revised = try XCTUnwrap(bindings.reader())
        XCTAssertNil(revised.preview)
        XCTAssertNil(revised.chapterTitle)
        XCTAssertNotEqual(revised.sourceLabel, "Summary")
        cache.installFixture([], store: store)
        XCTAssertFalse(bindings.permits(context))
        let withdrawn = try XCTUnwrap(bindings.reader())
        XCTAssertFalse(withdrawn.canCheckSummaries)
        XCTAssertNil(withdrawn.chapterTitle)
        XCTAssertTrue(withdrawn.chapter.isEmpty && withdrawn.latest.isEmpty)
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.link.target-shown]
    func testSameTurnCorrectionRevokesTheOldAddressBeforeTheNextFrame() throws {
        let fixture = try ReaderScrollFixture()
        let store = fixture.store
        let task = fixture.tasks[0]
        let features = DaemonFeatures(version: "fixture",
            features: ["history-session-summaries-v2", "history-reply-excerpt-v1"], host: "studio")
        let request = try XCTUnwrap(SessionSummaryRequest(tasks: [task], features: features, local: true))
        let trail = try XCTUnwrap(request.tasks.first?.trailID)
        let session = try XCTUnwrap(task.sessionId)
        let url = "https://press.invalid/K"
        let corrected = "https://press.invalid/\u{212a}"
        XCTAssertEqual(url, corrected)
        XCTAssertFalse(url.utf8.elementsEqual(corrected.utf8))
        func summary(_ chapter: String, _ latest: String, reply: String?) throws -> SessionSummary {
            var row: [String: Any] = [
                "task_id": task.id, "session_id": session, "trail_session_id": trail, "source": "supplied_digests",
                "chapter": ["first_turn": 1, "last_turn": 3, "summary": "Chapter \(chapter)"],
                "latest_turn": ["turn": 3, "exchange_id": "e3", "summary": "Proof \(latest)"]
            ]
            if let reply {
                row["pending_from"] = 4
                row["reply_excerpt"] = ["turn": 4, "exchange_id": "e4", "summary": "Reply \(reply)"]
            }
            let data = try JSONSerialization.data(withJSONObject: ["host_id": request.hostID, "sessions": [row]])
            return try XCTUnwrap(request.read(data).first)
        }
        let cache = store.summaries
        let passages = SessionPassages()
        var revision: UInt64 = 0
        var reader = VaporScene.Reader(id: task.hostIdentity, epoch: 1, title: "Proof")
        for preview in [false, true] {
            let original = try summary(url, url, reply: preview ? url : nil)
            cache.installFixture([original], store: store)
            passages.update(&reader, from: cache.summary(task), in: cache) { revision += 1; return revision }
            let chapter = try XCTUnwrap(reader.chapterText)
            let answer = try XCTUnwrap(reader.responseText)
            XCTAssertEqual(answer.runs.compactMap(\.address), [url])
            XCTAssertTrue(passages.permits(answer, owner: 1, summary: cache.summary(task)))
            let edit = try summary(url, preview ? url : corrected, reply: preview ? corrected : nil)
            cache.installFixture([edit], store: store)
            let current = try XCTUnwrap(cache.summary(task))
            XCTAssertTrue((current.replyExcerpt ?? current.latest.summary).utf8.elementsEqual(
                (preview ? "Reply \(corrected)" : "Proof \(corrected)").utf8))
            XCTAssertFalse(passages.permits(answer, owner: 1, summary: current))
            XCTAssertTrue(passages.permits(chapter, owner: 1, summary: current))
            cache.installFixture([try summary(corrected, url, reply: preview ? url : nil)], store: store)
            cache.installFixture([original], store: store)
            XCTAssertFalse(passages.permits(chapter, owner: 1, summary: cache.summary(task)))
            XCTAssertFalse(passages.permits(answer, owner: 1, summary: cache.summary(task)))
        }
    }

    // spec[verify markdown.core.one] spec[verify markdown.source.utf8]
    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.budget.degrade]
    func testOnlySupportedProseRunsCanRequestReview() throws {
        let address = "https://press.invalid:8443/guide//cover?mark=%2F#trim"
        let source = "📰 Check **Cafe\u{301}** against the [printer’s proof](\(address)).\n\n" +
            "Compare \u{60}https://private.invalid\u{60} with https://press.invalid/ink."
        let projected = try XCTUnwrap(ReaderMarkdown.read(source))
        let labels = projected.filter { $0.address != nil }
        XCTAssertEqual(labels.map(\.text), ["printer’s proof", "press.invalid/ink"])
        XCTAssertEqual(labels.compactMap(\.address), [address, "https://press.invalid/ink"])
        XCTAssertTrue(projected.contains { $0.code && $0.address == nil && $0.text.contains("private.invalid") })
        XCTAssertTrue(projected.contains { $0.strong && $0.text.utf8.elementsEqual("Cafe\u{301}".utf8) })
        XCTAssertTrue(projected.map(\.text).joined().contains("\n\n"))
        for unsafe in ["[local](file:///Users/test/proof)", "custom://press.invalid",
                       "https://person@press.invalid/page", "http://press.invalid:65536",
                       "\u{60}https://press.invalid/code\u{60}", "    https://press.invalid/indented",
                       "<a href=\"https://press.invalid/raw\">", "https://press.invalid/\u{202e}abc"] {
            XCTAssertTrue(ReaderMarkdown.read(unsafe)?.compactMap(\.address).isEmpty ?? true)
        }
        XCTAssertNil(ReaderMarkdown.read("Just a plain reply."))
        XCTAssertNil(ReaderMarkdown.read(address + String(repeating: "📰", count: 2_048)))
        XCTAssertNil(ReaderMarkdown.read(String(repeating: "**heavy** plain ", count: 100)))
    }

    // spec[verify markdown.link.person-opens] spec[verify markdown.link.target-shown]
    // spec[verify markdown.remote.no-fetch] spec[ref session.live.revocation]
    func testReviewIsLocalAndBoundToOneDisplayedReplyEvenBeforeTheNextFrame() throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected an offscreen test") }
        let caption = "the complete list of differences between the test phone and the previous release on the desktop"
        let fixture = try ReaderScrollFixture(linkedReply: true, firstCaption: caption)
        let store = fixture.store
        XCTAssertFalse(store.allowConnections)
        store.isMainWindowOpen = true
        defer { store.isMainWindowOpen = false }
        let model = MainWindowModel(defaults: nil)
        model.syncSelection(store)
        let bindings = SessionBindings(store: store, model: model)
        defer { bindings.detach() }
        XCTAssertTrue(bindings.select(try XCTUnwrap(bindings.card(fixture.tasks[0]))))
        let engine = VaporScene.Engine()
        let box = CGRect(x: 0, y: 0, width: 320, height: 410)
        let window = NSWindow(contentRect: box, styleMask: .borderless, backing: .buffered, defer: false)
        let view = VaporSceneView(frame: box)
        window.isReleasedWhenClosed = false
        window.contentView = view
        let menus = VaporOverlayCoordinator()
        menus.hostHandle.view = view
        defer {
            menus.dismiss()
            view.reset()
            XCTAssertFalse(window.isVisible || window.isKeyWindow)
            window.close()
        }
        engine.resize(box.size, surface: .reader)
        var opened = [URL]()
        let open = OpenURLAction { url in opened.append(url); return .handled }
        let url = try XCTUnwrap(URL(string: "https://example.invalid/status"))
        func paint() throws {
            engine.show(try XCTUnwrap(bindings.reader()))
            view.apply(try view.readerFrame(engine))
        }
        func review() throws -> SessionLinkReview {
            let item = try XCTUnwrap(view.slots.values.first { $0.node.id.hasPrefix("response.link.") })
            let target = try XCTUnwrap(item.node.target)
            XCTAssertEqual(engine.input(.activate(target)), .review(target))
            return try XCTUnwrap(SessionLinkReview.present(target, in: view, bindings: bindings,
                                                           overlays: menus, open: open))
        }
        func key(_ code: UInt16, flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                                      windowNumber: window.windowNumber, context: nil, characters: "",
                                                      charactersIgnoringModifiers: "", isARepeat: repeated, keyCode: code))
            return menus.handleKeyDown(event)
        }
        func mountReview() throws -> NSView {
            let card = try XCTUnwrap(menus.hoverCard)
            var appeared = false
            let host = NSHostingView(rootView: card.content.onAppear { appeared = true })
            host.frame = view.bounds
            view.addSubview(host)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let deadline = ContinuousClock.now + .seconds(2)
            while !appeared, ContinuousClock.now < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            XCTAssertTrue(appeared)
            return host
        }
        store.summaries.installFixture([fixture.replies[0]], store: store)
        try paint()
        XCTAssertTrue(window.makeFirstResponder(view))
        let keyboard = try review()
        XCTAssertTrue(try key(48))
        XCTAssertTrue(try key(36))
        XCTAssertTrue(keyboard.current)
        let controls = try mountReview()
        for code: UInt16 in [36, 76, 49] {
            XCTAssertTrue(try key(code))
            XCTAssertTrue(try key(code, repeated: true))
        }
        XCTAssertTrue(try key(48))
        XCTAssertTrue(try key(36, flags: .command))
        XCTAssertTrue(try key(36, repeated: true))
        XCTAssertTrue(try key(49, repeated: true))
        XCTAssertTrue(try key(48, flags: .shift))
        XCTAssertTrue(keyboard.current)
        XCTAssertTrue(try key(49))
        XCTAssertFalse(keyboard.current)
        XCTAssertNil(menus.hoverCard)
        controls.removeFromSuperview()
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertTrue(opened.isEmpty)
        let first = try review()
        let earlier = first.action(open)
        let chapter = try XCTUnwrap(engine.reader?.chapterText)
        let reply = try XCTUnwrap(engine.reader?.responseText)
        XCTAssertTrue(first.current)
        XCTAssertEqual(menus.hoverCard?.interactive, true)
        let editor = VaporScene.Target(id: "composer.editor", epoch: 47, intent: .edit)
        let submit = VaporScene.Input.submit(editor)
        XCTAssertFalse(first.intercepts(.draft(editor, "我", NSRange(location: 1, length: 0))))
        XCTAssertTrue(first.intercepts(submit))
        XCTAssertTrue(first.intercepts(.key(.enter)))
        XCTAssertTrue(first.intercepts(.activate(.init(id: "composer.send", epoch: 47, intent: .send))))
        earlier(try XCTUnwrap(URL(string: "https://other.invalid/")))
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(first.current)

        // The next turn repeats the exact destination. There has been no
        // refresh, frame, menu dismissal or intervening pointer movement.
        store.summaries.installFixture([fixture.replies[1]], store: store)
        XCTAssertFalse(first.current)
        XCTAssertFalse(bindings.permits(reply))
        XCTAssertTrue(bindings.permits(chapter))
        earlier(url)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(first.intercepts(submit))
        XCTAssertTrue(first.intercepts(.key(.escape)))
        XCTAssertNil(menus.hoverCard)
        XCTAssertFalse(first.intercepts(submit))
        try paint()
        XCTAssertTrue(engine.reader?.chapterText === chapter)
        XCTAssertFalse(engine.reader?.responseText === reply)
        let second = try review()
        let confirmed = second.action(open)
        let confirmation = try mountReview()
        XCTAssertTrue(try key(48))
        XCTAssertTrue(try key(36))
        XCTAssertFalse(second.current)
        XCTAssertNil(menus.hoverCard)
        confirmation.removeFromSuperview()
        XCTAssertFalse(try key(36, repeated: true))
        confirmed(url)
        XCTAssertEqual(opened, [url])

        let scrolled = try review()
        XCTAssertFalse(scrolled.intercepts(.scroll(.zero, 14)))
        XCTAssertNil(menus.hoverCard)

        // At the very top of the viewport only the last portion of the
        // wrapped caption survives. Both AX and the menu must move with it.
        let point = CGPoint(x: box.midX, y: box.midY)
        _ = engine.input(.scroll(point, -100_000))
        try paint()
        let original = try XCTUnwrap(view.slots.values.first { $0.node.role == .link && $0.node.label == caption })
        let target = try XCTUnwrap(original.node.target)
        let parts = try XCTUnwrap(original.node.link?.fragments)
        let clip = original.node.clip
        let lastY = try XCTUnwrap(parts.map(\.minY).max())
        let last = try XCTUnwrap(parts.first { $0.minY == lastY })
        XCTAssertGreaterThan(Set(parts.map(\.minY)).count, 1)
        XCTAssertLessThan(last.maxY, clip.maxY)
        let delta = last.minY - clip.minY + floor(last.height / 2)
        _ = engine.input(.scroll(point, delta))
        try paint()
        let surviving = try XCTUnwrap(view.slots[target.id])
        let fragments = try XCTUnwrap(surviving.node.link?.fragments)
        let expected = last.offsetBy(dx: 0, dy: -delta).intersection(clip)
        XCTAssertFalse(expected.isEmpty)
        XCTAssertLessThan(expected.height, last.height)
        XCTAssertEqual(fragments.first, expected)
        XCTAssertTrue(fragments.allSatisfy { $0.minY == clip.minY })
        var reviewAtEdge: SessionLinkReview?
        view.onInput = { [weak view] input in
            guard let view, case let .review(live)? = engine.input(input) else { return XCTFail("Expected a live link") }
            reviewAtEdge = SessionLinkReview.present(live, in: view, bindings: bindings, overlays: menus, open: open)
        }
        let edgeAction = try XCTUnwrap(surviving.element)
        XCTAssertTrue(edgeAction.accessibilityPerformPress())
        XCTAssertEqual(reviewAtEdge?.current, true)
        XCTAssertEqual(menus.hoverCard?.anchorRect, expected)
        _ = engine.input(.scroll(point, last.height))
        try paint()
        XCTAssertNil(view.slots[target.id])
        XCTAssertFalse(edgeAction.accessibilityPerformPress())
        XCTAssertEqual(reviewAtEdge?.current, false)
        reviewAtEdge?.dismiss()
        view.onInput = nil
        _ = engine.input(.scroll(point, 100_000))
        try paint()
        XCTAssertEqual(opened, [url])

        let removed = try review()
        let held = removed.action(open)
        let withdrawn = try mountReview()
        XCTAssertTrue(try key(48))
        store.summaries.installFixture([], store: store)
        XCTAssertFalse(removed.current)
        XCTAssertTrue(try key(49))
        XCTAssertNil(menus.hoverCard)
        withdrawn.removeFromSuperview()
        XCTAssertEqual(opened, [url])
        held(url)
        removed.dismiss()
        try paint()
        XCTAssertFalse(view.slots.values.contains { $0.node.role == .link })
        store.summaries.installFixture([fixture.replies[1]], store: store)
        try paint()
        let restored = try review()
        held(url)
        XCTAssertTrue(restored.current)
        let oldOwner = restored.action(open)
        // A withdrawal and a byte-identical republication can share a tick.
        // The earlier review, selection, and target must remain retired.
        let was = try XCTUnwrap(engine.reader?.responseText)
        let expired = try XCTUnwrap(view.slots.values.first { $0.node.id.hasPrefix("response.link.") }?.element)
        store.summaries.installFixture([], store: store)
        store.summaries.installFixture([fixture.replies[1]], store: store)
        XCTAssertFalse(restored.current)
        XCTAssertFalse(bindings.permits(was))
        oldOwner(url)
        restored.dismiss()
        try paint()
        XCTAssertFalse(engine.reader?.responseText === was)
        XCTAssertFalse(expired.accessibilityPerformPress())
        let current = try review()
        let currentOpen = current.action(open)
        oldOwner(url)
        XCTAssertTrue(current.current)
        model.filter = "a different project"
        XCTAssertFalse(current.current)
        currentOpen(url)
        bindings.detach()
        view.reset()
        earlier(url)
        oldOwner(url)
        currentOpen(url)
        XCTAssertEqual(opened, [url])
    }
}
