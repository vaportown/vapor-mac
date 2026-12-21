// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

final class MarkdownLinkTests: XCTestCase {
    @MainActor static func registerCaptureFonts() {
        // XCTest runs outside Vapor.app, with its own main bundle.
        if ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] != nil {
            let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/VaporApp/Resources/Fonts")
            for face in [VaporFontRegistry.regularPostScriptName, VaporFontRegistry.boldPostScriptName] {
                let url = fonts.appendingPathComponent(face + ".ttf")
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                XCTAssertNotNil(NSFont(name: face, size: 13))
            }
        }
    }

    private func links(_ source: String) -> [MarkdownWebLink] {
        MarkdownReading.project(source).flatMap { entry in
            entry.block.runs.flatMap { run in MarkdownWebLink.matches(run).map { $0.1 } }
        }
    }

    // spec[verify markdown.core.one] spec[verify markdown.link.target-shown]
    func testWebLinksKeepPunctuationQueriesAndAuthoredDestinations() {
        let bare = "https://example.invalid/doc_(draft)?part=1&style=short#notes"
        let marked = "https://example.invalid/notes."
        let angle = "https://example.invalid/a%20b"
        let source = "Read (\(bare)), [notes](\(marked)), and <\(angle)>."
        let result = links(source)
        XCTAssertEqual(result.map(\.url.absoluteString), [bare, marked, angle])
        XCTAssertTrue(result.allSatisfy { $0.reference == nil })
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.link.target-shown]
    func testOnlyExactLabelsReplaceAppendedDestinations() throws {
        let target = "https://example.invalid/saved"
        let body = "🌦️\n\nPlease [read notes](\(target)) and [résumé](\(target))."
        let entry = try XCTUnwrap(MarkdownReading.project(body).last)
        let captions = entry.captions.sorted { $0.key < $1.key }.map(\.value)
        XCTAssertEqual(captions.map(\.name), ["read notes", "résumé"])
        XCTAssertEqual(captions.map { $0.link.url.absoluteString }, [target, target])
        XCTAssertTrue(entry.block.runs.map(\.text).joined().contains(target))
        for input in ["![alt](\(target))", "[https://other.invalid](\(target))", "[ ](\(target))",
                      "[label](file:///path)", "`[literal](\(target))`", "[bad](\(target)"] {
            XCTAssertTrue(MarkdownReading.project(input).allSatisfy { $0.captions.isEmpty }, input)
        }
    }

    // spec[verify markdown.link.person-opens] spec[verify markdown.remote.no-fetch]
    func testRepositoryReferencesCarryTheAddressAndACopyableIdentifier() throws {
        let root = "https://github.com/vaportown/vapor"
        for (path, value) in [("releases/tag/v1.2.3", "v1.2.3"), ("pull/13", "vaportown/vapor#13"),
                              ("issues/5", "vaportown/vapor#5"), ("commit/abc123456789", "abc123456789")] {
            let target = "\(root)/\(path)?tab=review#details"
            let link = try XCTUnwrap(links(target).first)
            XCTAssertEqual(link.url.absoluteString, target)
            XCTAssertEqual(link.reference?.value, value)
            XCTAssertTrue(link.reference?.label.contains("vaportown/vapor") == true)
        }
        for root in ["https://github.com.invalid", "http://github.com", "https://github.com:8888"] {
            let link = try XCTUnwrap(links(root + "/vaportown/vapor/pull/13").first)
            XCTAssertNil(link.reference)
        }
        for path in ["pull/13/other", "pull/0", "issues/not-a-number", "commit/a", "releases/tag/..",
                     "releases/tag/v1%2Fv2"] {
            let link = try XCTUnwrap(links("\(root)/\(path)").first)
            XCTAssertNil(link.reference)
        }
    }

    // spec[verify markdown.link.target-shown] spec[verify markdown.remote.no-fetch]
    func testMissionReferencesKeepTheWholeDestinationIncludingTheJobAndLine() {
        for (path, name) in [
            ("github.com/team/demo/actions/runs/49701884592", "team/demo run 49701884592"),
            ("github.com/team/demo/actions/runs/77/job/11#step:4:2", "team/demo job 11"),
            ("github.com/team/demo/pull/7/files?diff=split#diff-1", "team/demo#7"),
            ("github.com/team/demo", "team/demo"),
            ("gitlab.com/group/child/demo/-/merge_requests/42", "group/child/demo!42"),
            ("gitlab.com/group/demo/-/pipelines/17", "group/demo pipeline 17"),
            ("codeberg.org/team/demo/pulls/8", "team/demo#8"),
            ("bitbucket.org/team/demo/pull-requests/6", "team/demo#6"),
        ] {
            let target = "https://" + path
            let link = links("Published (\(target)).").first
            XCTAssertEqual(link?.reference?.label, name, target)
            XCTAssertEqual(link?.url.absoluteString, target)
        }
    }

    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.text.invisible-shown]
    func testOnlyVisibleWebAddressesInProseReceiveActions() {
        for input in ["file:///path", "custom://external", "http:///empty", "https://user@example.invalid/path",
                      "https://example.invalid:65536", "https://example.invalid/\u{202e}abc", "https://bad%zz.invalid",
                      "https://example.invalid/" + String(repeating: "a", count: 2_048),
                      "[go](javascript:alert)", "`https://example.invalid`",
                      "    https://example.invalid", "<a href=\"https://example.invalid\">"] {
            XCTAssertTrue(links(input).isEmpty)
        }
    }

    // spec[verify markdown.rich.shared]
    func testAllAddressesInAnOrdinaryReleaseListAreInteractive() throws {
        let urls = (1...25).map { "https://github.com/team/demo/actions/runs/\($0)" }
        let entry = try XCTUnwrap(MarkdownReading.project(urls.joined(separator: " ")).first)
        let spans = MarkdownParagraph.project(entry.block.runs, block: entry.block)
        XCTAssertEqual(spans.compactMap(\.link?.url.absoluteString), urls)
    }

    // spec[verify markdown.budget.degrade]
    func testTooManyLinksKeepTheCompleteProse() throws {
        let input = String(repeating: "https://example.invalid/ ", count: 100) + "End"
        let entry = try XCTUnwrap(MarkdownReading.project(input).first)
        let run = try XCTUnwrap(entry.block.runs.first)
        XCTAssertEqual(run.text, input)
        XCTAssertEqual(MarkdownWebLink.matches(run).count, MarkdownWebLink.limit)
    }

    @MainActor private func elements(in host: NSView) -> [NSObject] {
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        var nodes = [NSObject]()
        var seen = Set<ObjectIdentifier>()
        func walk(_ node: NSObject) {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return }
            nodes.append(node)
            for child in SnapshotRenderer.accessibilityChildren(of: node) { walk(child) }
        }
        walk(host)
        return nodes
    }

    @MainActor private func contains(_ text: String, in nodes: [NSObject]) -> Bool {
        nodes.contains { node in
            node.responds(to: NSSelectorFromString("accessibilityValue"))
                && node.value(forKey: "accessibilityValue") as? String == text
        }
    }

    @MainActor private func press(_ name: String, in nodes: [NSObject]) throws {
        let button = try XCTUnwrap(nodes.first { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown." + name }, name)
        XCTAssertEqual((button as AnyObject).accessibilityPerformPress?(), true, name)
    }

    @MainActor private func paragraph(_ root: NSView) -> MarkdownLinkView? {
        if let text = root as? MarkdownLinkView { return text }
        for child in root.subviews {
            if let text = paragraph(child) { return text }
        }
        return nil
    }

    // spec[ref summary.final.fallback] spec[ref summary.reader.disclosure] spec[ref session.live.revocation]
    @MainActor func testLiveReplyOnlyKeepsItsParagraphWithinOneVisibleFallbackConversation() throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(policy) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("A hidden reply is required") }
        VaporFonts.register()
        let fixture = try ReaderScrollFixture(linkedReply: true)
        let flags = ["history-session-summaries-v2", "history-reply-excerpt-v1", "history-chapters-v1",
                     "history-turn-original-v1"]
        let features = DaemonFeatures(version: nil, features: flags, host: "studio")
        let full = try XCTUnwrap(SessionChapterRequest(task: fixture.tasks[0], features: features, local: true))
        let first = fixture.replies[0]
        let next = fixture.replies[1]
        var another = fixture.tasks[0]
        another.hostId = "remote"
        let replacement = try XCTUnwrap(SessionSummaryRequest(tasks: [another],
            features: DaemonFeatures(version: nil, features: flags, host: "remote"), local: true))
        let sameReply: [String: Any] = [
            "task_id": another.id, "session_id": try XCTUnwrap(another.sessionId),
            "trail_session_id": try XCTUnwrap(replacement.tasks.first?.trailID), "source": "supplied_digests",
            "chapter": ["first_turn": 1, "last_turn": 99, "summary": "Checked."],
            "latest_turn": ["turn": 99, "exchange_id": "e99", "summary": "Completed."], "pending_from": 100,
            "reply_excerpt": ["turn": 100, "exchange_id": "e100", "summary": try XCTUnwrap(first.replyExcerpt)]
        ]
        let bytes = try JSONSerialization.data(withJSONObject: ["host_id": "remote", "sessions": [sameReply]])
        let rebound = try XCTUnwrap(replacement.read(bytes).first)
        XCTAssertEqual(first.replyTurn, rebound.replyTurn)
        XCTAssertNotEqual(first.hostID, rebound.hostID)
        let frame = CGRect(x: 0, y: 0, width: 320, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = [URL]()
        func panel(_ row: SessionSummary?, request: SessionChapterRequest? = nil) -> some View {
            VStack { if let reply = LastReply(row, request: request) { reply } }
                .environment(\.originalReadRevision, nil)
                .environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        }
        let view = NSHostingView(rootView: panel(first))
        view.sizingOptions = []
        window.contentView = view
        view.frame = frame
        func wait(_ number: Int?, original: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
            let end = ContinuousClock.now + .seconds(2)
            var ready = 0
            repeat {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                let nodes = elements(in: view)
                let visible = paragraph(view)
                let text = number.map { visible?.string.contains("Passed step \($0).") == true } ?? (visible == nil)
                let source = nodes.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.session.original" }
                let oldAction = nodes.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.open" }
                ready = text && source == original && !oldAction ? ready + 1 : 0
                if ready == 2 { return }
            } while ContinuousClock.now < end
            XCTFail("Expected only the current authorized reply", file: file, line: line)
        }
        wait(100)
        let active = try XCTUnwrap(paragraph(view))
        active.selectAll(nil)
        view.rootView = panel(next)
        wait(101)
        XCTAssertTrue(paragraph(view) === active)
        XCTAssertEqual(active.selectedRange().length, 0)
        view.rootView = panel(first)
        wait(100)
        XCTAssertTrue(paragraph(view) === active)
        let earlierAction = try XCTUnwrap(active.openLink)
        view.rootView = panel(rebound)
        wait(100)
        let other = try XCTUnwrap(paragraph(view))
        XCTAssertFalse(active === other)
        XCTAssertNil(active.window)
        XCTAssertNil(active.openLink)
        XCTAssertNil(active.revealLink)
        earlierAction(try XCTUnwrap(URL(string: "https://example.invalid/status")))
        view.rootView = panel(nil)
        wait(nil)
        XCTAssertNil(other.window)
        view.rootView = panel(first, request: full)
        wait(100, original: true)
        let authorized = try XCTUnwrap(paragraph(view))
        view.rootView = panel(first)
        wait(100)
        XCTAssertNil(authorized.window)
        XCTAssertFalse(paragraph(view) === active)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(window.isVisible || window.isKeyWindow)
    }

    // spec[ref summary.final.fallback] spec[ref markdown.link.person-opens] spec[ref markdown.source.utf8]
    @MainActor func testLiveLinkedExcerptRetainsTextButRetiresThePreviousActionAndRange() throws {
        let app = NSApplication.shared
        let policy = app.activationPolicy()
        _ = app.setActivationPolicy(.prohibited)
        defer { _ = app.setActivationPolicy(policy) }
        guard app.activationPolicy() == .prohibited else { return XCTFail("A hidden excerpt is required") }
        let first = "https://example.invalid/old"
        let second = "https://example.invalid/new"
        let frame = CGRect(x: 0, y: 0, width: 340, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = [URL]()
        func reply(_ source: String, turn: Int = 1) -> some View {
            VaporMarkdown.replyExcerpt(source, size: 13, row: Data("turn.\(turn)".utf8))
                .environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        }
        let host = NSHostingView(rootView: reply("Café " + first))
        host.sizingOptions = []
        host.frame = frame
        window.contentView = host

        func settled(_ condition: ([NSObject]) -> Bool, file: StaticString = #filePath, line: UInt = #line) -> [NSObject] {
            let end = ContinuousClock.now + .seconds(2)
            var nodes = elements(in: host)
            while !condition(nodes), ContinuousClock.now < end {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                nodes = elements(in: host)
            }
            XCTAssertTrue(condition(nodes), file: file, line: line)
            return nodes
        }
        func reveal(_ address: String) throws -> [NSObject] {
            let previous = opened
            let nodes = elements(in: host)
            try press("link", in: nodes)
            let shown = settled { contains(address, in: $0) }
            XCTAssertEqual(opened, previous)
            return shown
        }
        _ = settled { _ in paragraph(host)?.chips.first?.link.url.absoluteString == first }
        let view = try XCTUnwrap(paragraph(host))
        let interrupted = try XCTUnwrap(view.revealLink)
        let previousOpen = try XCTUnwrap(view.openLink)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func copy(_ source: String) {
            view.selectAll(nil)
            board.clearContents()
            XCTAssertTrue(view.writeSelection(to: board, type: .string))
            XCTAssertEqual(board.string(forType: .string).map { Data($0.utf8) }, Data(source.utf8))
        }
        _ = try reveal(first)
        XCTAssertTrue(window.makeFirstResponder(view))
        copy("Café " + first)
        // A different reply can repeat all bytes, including the link.
        // A previous selection and disclosure must still lose authority.
        host.rootView = reply("Café " + first, turn: 2)
        _ = settled { !contains(first, in: $0) && view.selectedRange().length == 0 }
        XCTAssertTrue(paragraph(host) === view)
        XCTAssertTrue(window.firstResponder === view)
        interrupted(try XCTUnwrap(URL(string: first)))
        previousOpen(try XCTUnwrap(URL(string: first)))
        let currentOpen = try XCTUnwrap(view.openLink)
        currentOpen(try XCTUnwrap(URL(string: second)))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(contains(first, in: elements(in: host)))
        _ = try reveal(first)
        copy("Café " + first)
        let decomposed = "Cafe\u{301} " + first
        host.rootView = reply(decomposed, turn: 2)
        _ = settled { !contains(first, in: $0) && view.selectedRange().length == 0 }
        XCTAssertTrue(paragraph(host) === view)
        copy(decomposed)
        let rect = try XCTUnwrap(view.rects(for: 0).first)
        let point = CGPoint(x: rect.midX, y: rect.midY)
        XCTAssertEqual(view.hit(point)?.index, 0)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                            timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                            eventNumber: 1, clickCount: 1, pressure: 0))
        }
        view.mouseDown(with: try event(.leftMouseDown))
        host.rootView = reply("Done " + second)
        _ = settled { _ in paragraph(host)?.chips.first?.link.url.absoluteString == second }
        XCTAssertTrue(paragraph(host) === view)
        XCTAssertEqual(view.selectedRange().length, 0)
        view.mouseUp(with: try event(.leftMouseUp))
        interrupted(try XCTUnwrap(URL(string: first)))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
        let current = elements(in: host)
        XCTAssertFalse(contains(first, in: current) || contains(second, in: current))
        XCTAssertFalse(current.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.open" })
        copy("Done " + second)
        try press("open", in: reveal(second))
        XCTAssertEqual(opened.map(\.absoluteString), [second])
        let long = String(repeating: "Reflow ", count: 120) + first
        host.rootView = reply(long, turn: 3)
        _ = settled { _ in paragraph(host)?.chips.first?.link.url.absoluteString == first && view.bounds.height > 54 }
        let previousHeight = view.bounds.height
        copy(long)
        host.rootView = reply("Done " + second, turn: 4)
        _ = settled { _ in paragraph(host)?.chips.first?.link.url.absoluteString == second && view.bounds.height < previousHeight }
        XCTAssertTrue(paragraph(host) === view)
        XCTAssertEqual(view.selectedRange().length, 0)
        copy("Done " + second)
        let oldLink = try XCTUnwrap(elements(in: host).first {
            ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.link"
        })
        let oldReveal = try XCTUnwrap(view.revealLink)
        let oldOpen = try XCTUnwrap(view.openLink)
        let url = try XCTUnwrap(URL(string: second))
        func tryOldActions() {
            _ = (oldLink as AnyObject).accessibilityPerformPress?()
            oldReveal(url)
            oldOpen(url)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
            let nodes = elements(in: host)
            XCTAssertFalse(contains(second, in: nodes))
            XCTAssertFalse(nodes.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.open" })
            XCTAssertEqual(opened, [url])
        }
        host.rootView = reply("No links", turn: 5)
        _ = settled { nodes in
            paragraph(host) == nil && !nodes.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.link" }
        }
        XCTAssertFalse(window.firstResponder === view)
        tryOldActions()
        // The same address returns in the same position on a later turn.
        host.rootView = reply("Done " + second, turn: 6)
        _ = settled { nodes in
            paragraph(host)?.chips.first?.link.url == url &&
                nodes.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.link" }
        }
        tryOldActions()
        try press("open", in: reveal(second))
        XCTAssertEqual(opened, [url, url])
        XCTAssertEqual(app.activationPolicy(), .prohibited)
        XCTAssertFalse(window.isVisible)
    }

    // spec[verify markdown.link.person-opens] spec[ref session.live.revocation]
    @MainActor func testHiddenReplyRejectsActionsEvenWhileTheReaderIsRetained() throws {
        let reading = MarkdownReading()
        let source = "Update https://example.invalid/update"
        let row = Data("same turn".utf8)
        _ = reading.read(source, row: row)
        let link = try XCTUnwrap(reading.excerpt()?.compactMap(\.link).first)
        var opened = [URL]()
        let handler = OpenURLAction { opened.append($0); return .handled }
        let old = reading.projections
        let selection = reading.disclosure(for: old)
        let open = reading.openLink(for: old, using: handler)
        selection.wrappedValue = link
        XCTAssertEqual(selection.wrappedValue, link)

        // A transition may leave the reader alive after its window has gone.
        reading.stop(old)
        selection.wrappedValue = link
        open(link.url)
        XCTAssertNil(selection.wrappedValue)
        XCTAssertTrue(opened.isEmpty)
        _ = reading.read(source, row: row)
        reading.start(old)
        let current = reading.projections
        XCTAssertNotEqual(current, old)
        open(link.url)
        selection.wrappedValue = link
        XCTAssertNil(selection.wrappedValue)
        XCTAssertTrue(opened.isEmpty)
        let fresh = reading.disclosure(for: current)
        XCTAssertNil(fresh.wrappedValue)
        fresh.wrappedValue = link
        reading.stop(old)
        XCTAssertEqual(fresh.wrappedValue, link)
        reading.openLink(for: current, using: handler)(link.url)
        XCTAssertEqual(opened, [link.url])
    }

    // spec[verify markdown.link.person-opens] spec[verify markdown.link.target-shown]
    @MainActor func testSavedForumReleasesRevealTargetsAndOpenOnlyOnConfirmation() throws {
        _ = NSApplication.shared
        let first = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        let second = "https://github.com/vaportown/vapor/releases/tag/v2"
        let notes = "https://example.invalid/notes"
        let source = "Mac release " + first + " Host release " + second + " `" + first + "`\n\nPlease [read notes](\(notes))."
        let names = ["vaportown/vapor-mac v1.2.3", "vaportown/vapor v2", "read notes"]
        for width in [CGFloat(298), 720] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 530),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var opened = [URL]()
            func post(_ text: String) -> some View {
                ForumPostBody(source: text)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled })
            }
            let host = NSHostingView(rootView: post(source))
            window.contentView = host
            let body = elements(in: host)
            let links = body.filter { ($0 as AnyObject).accessibilityRole?() == .link }
            // AppKit exposes the label of a native text link across releases.
            // Its identifier is optional and can omit the destination entirely.
            XCTAssertEqual(links.compactMap { ($0 as AnyObject).accessibilityLabel?() }, names)
            XCTAssertTrue(contains("Please read notes.", in: body))
            XCTAssertTrue(opened.isEmpty)

            func reveal(_ name: String, _ address: String) throws -> [NSObject] {
                let available = elements(in: host)
                let link = try XCTUnwrap(available.first {
                    ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.link"
                        && ($0 as AnyObject).accessibilityLabel?() == name
                }, name)
                XCTAssertEqual((link as AnyObject).accessibilityPerformPress?(), true, name)
                let deadline = ContinuousClock.now + .seconds(2)
                var controls = elements(in: host)
                while !contains(address, in: controls), ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    controls = elements(in: host)
                }
                XCTAssertTrue(contains(address, in: controls), address)
                XCTAssertTrue(opened.isEmpty)
                return controls
            }
            try press("dismiss", in: reveal(names[0], first))
            try press("dismiss", in: reveal(names[1], second))
            try press("open", in: reveal(names[2], notes))
            XCTAssertEqual(opened.map(\.absoluteString), [notes])
            opened.removeAll()
            try press("open", in: reveal(names[0], first))
            XCTAssertEqual(opened.map(\.absoluteString), [first])
            opened.removeAll()
            _ = try reveal(names[1], second)
            host.rootView = post("Updated post.")
            let changed = elements(in: host)
            XCTAssertTrue(contains("Updated post.", in: changed))
            XCTAssertFalse(contains(second, in: changed))
            XCTAssertFalse(changed.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.open" })
            XCTAssertTrue(opened.isEmpty)
            XCTAssertFalse(window.isVisible)
        }
    }

    #if DEBUG
    private func mission(result: String, revision: Int) throws -> VaporMission {
        let data: [String: Any] = [
            "id": "daily", "host": "studio", "revision": revision, "status": "active", "balance_microfuel": 360_000_000,
            "pending_wake": false, "goals": [], "last_result": result,
            "brief": [
                "title": "Report the day’s developer news on vapor.town/news", "project": "demo", "cwd": "/work/demo",
                "instructions": String(repeating: "Check each source and verify the published links. ", count: 36),
                "work_class": "taste", "daily_microfuel": 200_000_000, "estimate_microfuel": 10,
                "capacity_microfuel": 400_000_000, "wake": ["kind": "manual"]
            ]
        ]
        return try MissionWire.decode(VaporMission.self, from: JSONSerialization.data(withJSONObject: data))
    }

    // spec[verify markdown.link.target-shown] spec[verify markdown.link.person-opens]
    // spec[verify markdown.remote.no-fetch] spec[verify ui.design.site-and-app]
    @MainActor func testMissionChipsOpenThePreviewedURLAndKeepSelectionAcrossWrappedLines() throws {
        _ = NSApplication.shared
        Self.registerCaptureFonts()
        let pull = "https://github.com/team/demo/pull/453"
        let action = "https://github.com/team/demo/actions/runs/49701884592"
        let news = "https://vapor.town/news/hcp-terraform-auto-apply-after-outage?mode=compact#changes"
        let source = "Published three developer briefs in \(pull) (merged). Verified the deployment at \(action). \(news) Read the **summary** and run \u{60}swift test\u{60}. The next pass starts at 19:45."
        for width in [CGFloat(298), 478, 720] {
            let frame = NSRect(x: 0, y: 0, width: width, height: 750)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: width == 720 ? .aqua : .darkAqua)
            defer { window.close() }
            let model = MissionWorkspaceModel(client: VaporClient(mode: .local(.defaultLocal)), host: "studio")
            model.current = try mission(result: source, revision: 1)
            model.screen = .detail
            let previews = MarkdownLinkPreviews { request in
                switch request.kind {
                case .run: return Data(#"{"name":"Production deploy","run_number":441,"conclusion":"success","head_branch":"main"}"#.utf8)
                case .pull: return Data(#"{"title":"Publish this week's articles","state":"closed","merged":true,"user":{"login":"sam"}}"#.utf8)
                default: return nil
                }
            }
            var opened = [URL]()
            let page = MissionPageView(journey: model, fromGrid: true)
                .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
                .environment(\.markdownLinkPreviews, previews)
                .environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled })
            let host = NSHostingView(rootView: page)
            window.contentView = host
            host.frame = frame
            func paragraph(_ node: NSView) -> MarkdownLinkView? {
                if let view = node as? MarkdownLinkView { return view }
                for child in node.subviews {
                    if let view = paragraph(child) { return view }
                }
                return nil
            }
            func settle() {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
            }
            func capture(_ name: String) throws {
                guard let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] else { return }
                settle()
                settle()
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("markdown-\(Int(width))-\(name).png"))
            }
            settle()
            let preview = try XCTUnwrap(paragraph(host))
            XCTAssertEqual(preview.chips.map(\.link.url.absoluteString), [pull, action, news])
            XCTAssertFalse(preview.rects(for: 0).isEmpty)
            XCTAssertTrue(preview.string.hasPrefix("Excerpt · "))
            XCTAssertTrue(opened.isEmpty)
            try capture("folded")
            let excerpt = try SnapshotRenderer.element(in: host, id: "vapor.mission.result", enabled: true)
            XCTAssertEqual(excerpt.accessibilityPerformPress?(), true)
            settle()
            let view = try XCTUnwrap(paragraph(host))
            let menus = try XCTUnwrap(view.menus)
            XCTAssertEqual(view.chips.map(\.link.url.absoluteString), [pull, action, news])
            XCTAssertTrue(view.string.contains("vapor.town/news/hcp-terraform-auto-apply-after-outage?mode=compact#changes"))
            XCTAssertFalse(view.string.contains("https://"))
            XCTAssertEqual((view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName, "IBMPlexSans")
            XCTAssertNil(menus.hoverCard)
            XCTAssertTrue(opened.isEmpty)
            try capture("body")
            for request in view.chips.compactMap(\.request) { XCTAssertNil(previews.cached(request)) }
            func middle(_ index: Int) throws -> CGPoint {
                let rects = view.rects(for: index)
                let rect = try XCTUnwrap(rects.last)
                XCTAssertTrue(rects.allSatisfy { $0.minX >= -0.5 && $0.maxX <= view.bounds.maxX + 0.5 && $0.maxY <= view.bounds.maxY + 0.5 })
                let point = CGPoint(x: rect.midX, y: rect.midY)
                XCTAssertEqual(view.hit(point)?.index, index)
                let target = host.hitTest(view.convert(point, to: host.superview))
                XCTAssertTrue(target === view, "Hit \(String(describing: target)) at \(point)")
                return point
            }
            func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: 0))
            }
            func click(_ point: CGPoint) throws {
                view.mouseDown(with: try event(.leftMouseDown, point))
                view.mouseUp(with: try event(.leftMouseUp, point))
                settle()
            }
            let pullPoint = try middle(0)
            let actionPoint = try middle(1)
            let newsPoint = try middle(2)
            if width < 500 { XCTAssertGreaterThan(view.rects(for: 2).count, 1) }
            XCTAssertNil(view.hit(CGPoint(x: 0, y: 0)))
            try click(pullPoint)
            XCTAssertEqual(menus.hoverCard?.interactive, true)
            XCTAssertTrue(opened.isEmpty)
            try capture("confirm")
            XCTAssertTrue(menus.handleHardwareKey(.escape))
            settle()

            view.rightMouseDown(with: try event(.rightMouseDown, pullPoint))
            settle()
            XCTAssertTrue(opened.isEmpty)
            XCTAssertEqual(menus.hoverCard?.interactive, true)
            // Moving to the card can cross the paragraph and another chip.
            let pinned = menus.hoverCard?.id
            view.mouseMoved(with: try event(.mouseMoved, .zero))
            view.mouseMoved(with: try event(.mouseMoved, actionPoint))
            XCTAssertEqual(menus.hoverCard?.id, pinned)
            try press("open", in: elements(in: host))
            settle()
            XCTAssertEqual(opened.map(\.absoluteString), [pull])
            opened.removeAll()

            view.mouseDown(with: try event(.leftMouseDown, pullPoint))
            view.mouseUp(with: try event(.leftMouseUp, newsPoint))
            XCTAssertTrue(opened.isEmpty)
            XCTAssertNil(menus.hoverCard)

            view.mouseDown(with: try event(.leftMouseDown, pullPoint))
            view.mouseDragged(with: try event(.leftMouseDragged, actionPoint))
            view.mouseUp(with: try event(.leftMouseUp, actionPoint))
            XCTAssertGreaterThan(view.selectedRange().length, 0)
            XCTAssertTrue(opened.isEmpty)
            view.selectAll(nil)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            XCTAssertTrue(view.writeSelection(to: board, type: .string))
            XCTAssertEqual(board.string(forType: .string), source.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "\u{60}", with: ""))
            view.setSelectedRange(NSRange(location: 0, length: 0))

            for (point, url) in [(actionPoint, action), (newsPoint, news), (pullPoint, pull)] {
                view.mouseMoved(with: try event(.mouseMoved, point))
                settle()
                XCTAssertEqual(menus.hoverCard?.interactive, false)
                XCTAssertTrue(contains(url, in: elements(in: host)), url)
                if url == action {
                    let deadline = ContinuousClock.now + .seconds(3)
                    while !contains("Production deploy", in: elements(in: host)), ContinuousClock.now < deadline { settle() }
                    let shown = elements(in: host)
                    XCTAssertTrue(contains("Production deploy", in: shown))
                    XCTAssertTrue(contains("success", in: shown))
                    XCTAssertEqual(try middle(1), actionPoint)
                    try capture("hover")
                }
                XCTAssertTrue(opened.isEmpty)
                try click(point)
                XCTAssertEqual(opened.map(\.absoluteString), [url])
                XCTAssertNil(menus.hoverCard)
                opened.removeAll()
            }

            view.mouseMoved(with: try event(.mouseMoved, actionPoint))
            settle()
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 90))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
            XCTAssertNil(menus.hoverCard)
            view.mouseMoved(with: try event(.mouseMoved, pullPoint))
            model.current = try mission(result: "An updated result.", revision: 2)
            settle()
            XCTAssertNil(paragraph(host))
            XCTAssertTrue(opened.isEmpty)
            XCTAssertFalse(window.isVisible)
        }
    }

    #endif

    // spec[verify markdown.link.person-opens]
    @MainActor func testReviewKeyboardCopiesOnlyTheFocusedCurrentAddressOrReference() throws {
        let address = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        let focus = MarkdownLinkActions.Keyboard()
        var active = true, dismissed = false
        var copies: [String] = []
        let panel = MarkdownLinkActions(link: try XCTUnwrap(MarkdownWebLink(address)), dismiss: { dismissed = true },
                                        isCurrent: { active }, keyboard: focus, copy: { copies.append($0) })
        let open = OpenURLAction { _ in XCTFail("Copy cannot open a destination"); return .discarded }
        func key(_ code: UInt16, shift: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
            XCTAssertTrue(panel.handleKeyDown(event, open: open))
        }
        XCTAssertNil(focus.focus)
        try key(48)
        try key(36)
        XCTAssertNil(focus.focus)
        focus.presented = true
        try key(48, shift: true)
        XCTAssertEqual(focus.focus, .dismiss)
        try key(48, shift: true)
        XCTAssertEqual(focus.focus, .copy("v1.2.3"))
        try key(49)
        XCTAssertEqual(focus.copied, "v1.2.3")
        try key(48, shift: true)
        XCTAssertEqual(focus.focus, .copy(address))
        try key(76)
        XCTAssertEqual(focus.copied, address)
        XCTAssertFalse(dismissed)
        active = false
        try key(36)
        XCTAssertTrue(dismissed)
        XCTAssertEqual(copies, ["v1.2.3", address])
    }

    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.link.person-opens]
    @MainActor func testOnlyWebLinksOfferCopyAndOpenActions() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 298, height: 460),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let first = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        var opened = [URL]()
        var copied = [String]()
        let destination = try XCTUnwrap(URL(string: first))
        var selected: MarkdownWebLink?
        let reveal = MarkdownLinkActions.reveal(Binding(get: { selected }, set: { selected = $0 }))
        reveal(try XCTUnwrap(URL(string: "file:///preview")))
        XCTAssertNil(selected)
        reveal(destination)
        let page = MarkdownLinkActions(link: try XCTUnwrap(selected), dismiss: { selected = nil },
                                       copy: { copied.append($0) })
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled })
        let host = NSHostingView(rootView: page)
        window.contentView = host
        let controls = elements(in: host)
        XCTAssertTrue(contains(first, in: controls))
        try press("copyReference", in: controls)
        try press("copyLink", in: controls)
        XCTAssertEqual(copied, ["v1.2.3", first])
        XCTAssertTrue(opened.isEmpty)
        try press("open", in: controls)
        XCTAssertEqual(opened, [destination])
        XCTAssertNil(selected)
        XCTAssertFalse(window.isVisible)
    }
}
