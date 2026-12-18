// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import VaporApp
import VaporMacCore
@testable import VaporUI

@MainActor final class PanelLibraryTests: XCTestCase {
    let subject = FieldSubject(kind: .mission, id: "brief", host: "east", project: "demo")
    let kept = String(repeating: "a", count: 32)
    let proposal = String(repeating: "b", count: 32)

    private func item(id: String, revision: UInt64, kept: Bool, markdown: String = "Summary") -> PanelLibrary.Item {
        .init(id: id, revision: revision, title: "Saturn", url: "https://example.org/space.pdf",
              format: "pdf", markdown: markdown, summary: "Rings", kept: kept,
              proposal_for: kept ? nil : self.kept, proposal_revision: kept ? nil : 7)
    }

    func testClosingArticleWithdrawsTheTabAndCancelsAnUnfinishedShare() throws {
        @MainActor final class Reads { var count = 0 }
        let scope = FieldSubject(kind: .session, id: "conversation", host: "east", project: "demo")
        let saved = item(id: kept, revision: 1, kept: true)
        for delayed in [false, true] {
            let publisher = NearbyReading.Publisher()
            publisher.attach(UUID(), subject: scope)
            let reads = Reads()
            let recheck = PausedPanelRead()
            let source = PanelLibrary(links: true, reading: publisher) { _, action, _, _ in
                switch action {
                case .read, .confirmLink:
                    reads.count += 1
                    if delayed, reads.count == 2 { await recheck.pause() }
                    return try JSONEncoder().encode(saved)
                case .status: return Data(#"{"enabled":false}"#.utf8)
                case .list: return Data(#"{"mode":"lexical","hits":[]}"#.utf8)
                default: throw CancellationError()
                }
            }
            let host = NSHostingView(rootView: LinksPanel(source: source, subject: scope, target: kept)
                .environment(\.accessibilityEnabled, true))
            host.sizingOptions = []
            let rect = NSRect(x: 0, y: 0, width: 560, height: 420)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame = rect
            defer { window.contentView = nil }
            func press(_ id: String) throws {
                let button = try SnapshotRenderer.element(in: host, id: "vapor.links." + id, enabled: true)
                XCTAssertTrue(button.accessibilityPerformPress?() == true)
            }
            try press("share")
            XCTAssertNil(publisher.offer)
            try press("send")
            if delayed { recheck.waitForStart() }
            else {
                _ = try SnapshotRenderer.element(in: host, id: "vapor.links.withdraw", enabled: true)
                XCTAssertNotNil(publisher.offer)
            }
            try press("back")
            _ = try SnapshotRenderer.element(in: host, text: "No links in this view.")
            if delayed { recheck.resume() }
            XCTAssertEqual(reads.count, 2)
            XCTAssertNil(publisher.offer)
        }
    }

    func testOnlyTheReviewedSavedBytesCanBecomeANearbyTab() async throws {
        let scope = FieldSubject(kind: .session, id: "conversation", host: "east", project: "demo")
        let publisher = NearbyReading.Publisher()
        let visit = UUID()
        publisher.attach(visit, subject: scope)
        let reviewed = item(id: kept, revision: 1, kept: true, markdown: "é")
        func source(_ remote: PanelLibrary.Item) -> PanelLibrary {
            PanelLibrary(links: true, reading: publisher) { selected, action, _, _ in
                XCTAssertEqual(selected, scope)
                XCTAssertEqual(action, .confirmLink)
                return try JSONEncoder().encode(remote)
            }
        }
        for changed in [item(id: kept, revision: 1, kept: true, markdown: "e\u{301}"),
                        item(id: kept, revision: 2, kept: true, markdown: "é"),
                        item(id: proposal, revision: 1, kept: false)] {
            do {
                _ = try await source(changed).share(scope, reviewed: reviewed, visit: visit)
                XCTFail("A changed article reached the phone.")
            } catch {}
            XCTAssertNil(publisher.offer)
        }
        let offer = try await source(reviewed).share(scope, reviewed: reviewed, visit: visit)
        XCTAssertEqual(publisher.offer, offer)
        XCTAssertEqual(offer.site, "example.org")
        XCTAssertTrue(offer.pdf)
        publisher.detach(visit)
        XCTAssertNil(publisher.offer)
    }

    // spec[verify library.reader.search] spec[verify library.reader.open]
    func testPageDenialWithdrawsLinkReviewAndRejectsLateReadsAndReceipts() throws {
        @MainActor final class Calls {
            var offsets: [Int] = []
            var reads: [String] = []
            var policies = 0
        }
        let rows = (1...24).map { item(id: String(format: "%032x", $0), revision: 1, kept: true, markdown: "") }
            + [item(id: proposal, revision: 1, kept: false, markdown: "")]
        let hits = try rows.map { row in
            let bytes = try JSONEncoder().encode(row)
            return #"{"item":\#(String(decoding: bytes, as: UTF8.self)),"headings":[],"excerpt":""}"#
        }
        let results = Data(#"{"mode":"lexical","hits":[\#(hits.joined(separator: ","))]}"#.utf8)
        let selected = item(id: proposal, revision: 1, kept: false, markdown: "New text")
        let original = item(id: kept, revision: 7, kept: true, markdown: "Saved text")
        for code in [401, 403, 404, 503] {
            let calls = Calls()
            let page = PausedPanelRead()
            let later = PausedPanelRead()
            let opening = code == 403
            let removing = code == 404
            let source = PanelLibrary(links: true) { _, action, _, bytes in
                if action == .status {
                    calls.policies += 1
                    return Data(#"{"enabled":false}"#.utf8)
                }
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                switch action {
                case .list:
                    let filter = try XCTUnwrap(body["filter"] as? [String: Any])
                    let offset = try XCTUnwrap(filter["offset"] as? Int)
                    calls.offsets.append(offset)
                    if offset == 0 {
                        return calls.offsets.count == 1 ? results : Data(#"{"mode":"lexical","hits":[]}"#.utf8)
                    }
                    await page.pause()
                    throw VaporClientError.httpError(statusCode: code, message: "")
                case .read:
                    let id = try XCTUnwrap(body["id"] as? String)
                    calls.reads.append(id)
                    if opening { await later.pause() }
                    return try JSONEncoder().encode(id == selected.id ? selected : original)
                case .forget where removing:
                    await later.pause()
                    return Data(#"{"removed":true}"#.utf8)
                default:
                    XCTFail("Unexpected link action")
                    throw CancellationError()
                }
            }
            let panel = LinksPanel(source: source, subject: subject, target: nil)
            try openDuringPageRead(panel, prefix: "vapor.links", first: rows[0].id, last: selected.id, page: page) { host in
                @MainActor func press(_ id: String) throws {
                    let control = try SnapshotRenderer.element(in: host, id: "vapor.links." + id, enabled: true)
                    XCTAssertTrue(control.accessibilityPerformPress?() == true)
                }
                if removing {
                    try press("forget")
                    try press("confirm")
                } else if !opening {
                    try press("review")
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.links.confirm", enabled: true)
                }
                if opening || removing { later.waitForStart() }
                page.resume()
                if code == 503 {
                    try press("cancel")
                    try press("back")
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + selected.id, inScroll: true)
                    // The failed footer needs another layout pass for its second line.
                    try SnapshotRenderer.scrollNoteLibrary(in: host) { true }
                    XCTAssertEqual(calls.offsets, [0, 25])
                    _ = try SnapshotRenderer.element(in: host, text: "Retry", inScroll: true, enabled: true)
                } else {
                    _ = try SnapshotRenderer.element(in: host, text: "Couldn’t verify the saved links. Refresh to check this host.")
                    if opening || removing { later.resume() }
                    try SnapshotRenderer.rejectChapterText(["Saturn", "Review…", "Forget…", "New text", "Apply changes"], in: host)
                    XCTAssertEqual(calls.policies, 1)
                    XCTAssertEqual(calls.offsets, [0, 25])
                    try press("refresh")
                    _ = try SnapshotRenderer.element(in: host, text: "No links in this view.")
                    XCTAssertEqual(calls.offsets, [0, 25, 0])
                }
                XCTAssertEqual(calls.reads, opening ? [selected.id] : [selected.id, original.id])
            }
        }
    }

    // spec[verify library.reader.search] spec[verify library.reader.open]
    func testBackKeepsSecondLinkPageAndScrollPosition() throws {
        @MainActor final class Reads { var offsets: [Int] = [] }
        let reads = Reads()
        let rows = (1...37).map { item(id: String(format: "%032x", $0), revision: 1, kept: true, markdown: "") }
        let selected = item(id: rows[25].id, revision: 1, kept: true, markdown: "First\u{c}Second")
        let source = PanelLibrary(links: true) { [self] key, action, _, bytes in
            XCTAssertEqual(key, subject)
            if action == .status { return Data(#"{"enabled":false}"#.utf8) }
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if action == .read {
                XCTAssertEqual(body["id"] as? String, selected.id)
                return try JSONEncoder().encode(selected)
            }
            XCTAssertEqual(action, .list)
            let filter = try XCTUnwrap(body["filter"] as? [String: Any])
            let offset = try XCTUnwrap(filter["offset"] as? Int)
            reads.offsets.append(offset)
            let hits = try rows.dropFirst(offset).prefix(25).map { item in
                let encoded = try JSONEncoder().encode(item)
                return #"{"item":\#(String(decoding: encoded, as: UTF8.self)),"headings":[],"page":2,"excerpt":"Details"}"#
            }
            return Data(#"{"mode":"lexical","hits":[\#(hits.joined(separator: ","))]}"#.utf8)
        }
        try checkPanelBack(LinksPanel(source: source, subject: subject, target: nil), width: 620,
                           prefix: "vapor.links", first: rows[0].id, appended: selected.id, detail: "Page 2 of 2")
        XCTAssertEqual(reads.offsets, [0, 25, 0])
    }

    // spec[verify library.reader.search]
    func testMeaningSearchPinsItsTextFallbackAndCanAdvancePastAFullOverlap() throws {
        try exerciseMeaningSearch(firstMode: "lexical", denied: 404)
    }

    // spec[verify library.reader.search]
    func testSemanticSearchRetriesSameOffsetAfterATemporaryTextFallback() throws {
        try exerciseMeaningSearch(firstMode: "semantic", denied: 403)
    }

    private func exerciseMeaningSearch(firstMode: String, denied: Int) throws {
        @MainActor final class Reads {
            var offsets: [Int] = []
            var meaning: [Bool] = []
        }
        let reads = Reads()
        let semantic = firstMode == "semantic"
        let rows = (1...50).map { item(id: String(format: "%032x", $0), revision: 1, kept: true, markdown: "") }
        let source = PanelLibrary(links: true) { _, action, _, bytes in
            if action == .status { return Data(#"{"enabled":false}"#.utf8) }
            if action == .list { return Data(#"{"mode":"lexical","hits":[]}"#.utf8) }
            XCTAssertEqual(action, .search)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let filter = try XCTUnwrap(body["filter"] as? [String: Any])
            XCTAssertEqual(filter["q"] as? String, "rings")
            reads.offsets.append(try XCTUnwrap(filter["offset"] as? Int))
            reads.meaning.append(try XCTUnwrap(body["semantic"] as? Bool))
            let number = reads.offsets.count
            if number > 3 { throw VaporClientError.httpError(statusCode: denied, message: "") }
            let mode = number == 2 ? "lexical" : firstMode
            let hits = try rows.dropFirst(number == 3 ? 25 : 0).prefix(25).map { row in
                let data = try JSONEncoder().encode(row)
                return #"{"item":\#(String(decoding: data, as: UTF8.self)),"headings":[],"excerpt":"Details"}"#
            }
            return Data(#"{"mode":"\#(mode)","hits":[\#(hits.joined(separator: ","))]}"#.utf8)
        }
        let host = NSHostingView(rootView: LinksPanel(source: source, subject: subject, target: nil)
            .environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let rect = NSRect(x: 0, y: 0, width: 620, height: 410)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            if let result = view as? T { return result }
            for child in view.subviews {
                if let result = find(type, in: child) { return result }
            }
            return nil
        }
        func press(_ label: String, line: UInt = #line) throws {
            let control = try SnapshotRenderer.element(in: host, text: label, enabled: true)
            XCTAssertTrue(control.accessibilityPerformPress?() == true, label, line: line)
        }
        try press("Meaning")
        let field = try XCTUnwrap(find(NSTextField.self, in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("rings", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(window.makeFirstResponder(nil))
        try press("Search")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + rows[0].id, inScroll: true)
        let scroll = try XCTUnwrap(find(VaporOverlayScrollView.self, in: host))
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        func move(_ y: CGFloat) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
        }
        func wait(until ready: () -> Bool, line: UInt = #line) {
            let end = ContinuousClock.now + .seconds(4)
            while !ready(), ContinuousClock.now < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(ready(), "Clip \(clip.bounds) in document \(document.bounds), requested \(reads.offsets)", line: line)
        }
        wait { document.bounds.height > 1_200 }
        let height = document.bounds.height
        move(height - clip.bounds.height)
        wait { reads.offsets.count >= 2 && (!semantic || document.bounds.height > height + 8) }
        move(document.bounds.height - clip.bounds.height)
        XCTAssertEqual(reads.offsets, [0, 25])
        try press(semantic ? "Retry" : "More links")
        wait { document.bounds.height > height * 1.5 }
        move(height - 100)
        _ = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + rows[25].id, inScroll: true)
        move(document.bounds.height - clip.bounds.height)
        _ = try SnapshotRenderer.element(in: host, text: "Couldn’t verify the saved links. Refresh to check this host.")
        wait { document.bounds.height <= clip.bounds.height }
        XCTAssertEqual(reads.offsets, semantic ? [0, 25, 25, 50] : [0, 25, 50, 75])
        XCTAssertEqual(reads.meaning, [true, semantic, semantic, semantic])
    }

    // spec[verify library.reader.open]
    func testDeniedOriginalReadWithdrawsTheProposalAndItsListing() throws {
        @MainActor final class Reads { var lists = 0 }
        let reads = Reads()
        let suggestion = item(id: proposal, revision: 1, kept: false, markdown: "")
        let source = PanelLibrary(links: true) { _, action, _, bytes in
            if action == .status { return Data(#"{"enabled":false}"#.utf8) }
            if action == .list {
                reads.lists += 1
                if reads.lists > 1 { return Data(#"{"mode":"lexical","hits":[]}"#.utf8) }
                let row = try JSONEncoder().encode(suggestion)
                return Data(#"{"mode":"lexical","hits":[{"item":\#(String(decoding: row, as: UTF8.self)),"headings":[],"excerpt":""}]}"#.utf8)
            }
            XCTAssertEqual(action, .read)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if body["id"] as? String == suggestion.id { return try JSONEncoder().encode(suggestion) }
            XCTAssertEqual(body["id"] as? String, suggestion.proposal_for)
            throw VaporClientError.httpError(statusCode: 401, message: "")
        }
        let host = NSHostingView(rootView: LinksPanel(source: source, subject: subject, target: nil)
            .environment(\.accessibilityEnabled, true))
        let rect = NSRect(x: 0, y: 0, width: 620, height: 410)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        let row = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + suggestion.id, enabled: true)
        XCTAssertTrue(row.accessibilityPerformPress?() == true)
        _ = try SnapshotRenderer.element(in: host, text: "Couldn’t open the saved links. Check this host or refresh.")
        let back = try SnapshotRenderer.element(in: host, id: "vapor.links.back", enabled: true)
        XCTAssertTrue(back.accessibilityPerformPress?() == true)
        _ = try SnapshotRenderer.element(in: host, text: "No links in this view.")
        XCTAssertEqual(reads.lists, 2)
    }

    // spec[verify library.reader.open]
    func testForgettingALinkFetchesFreshRows() throws {
        @MainActor final class State { var removed = false }
        let state = State()
        let selected = item(id: kept, revision: 1, kept: true, markdown: "")
        let next = item(id: proposal, revision: 1, kept: true, markdown: "")
        let source = PanelLibrary(links: true) { _, action, _, _ in
            switch action {
            case .status: return Data(#"{"enabled":false}"#.utf8)
            case .list:
                let row = try JSONEncoder().encode(state.removed ? next : selected)
                return Data(#"{"mode":"lexical","hits":[{"item":\#(String(decoding: row, as: UTF8.self)),"headings":[],"excerpt":""}]}"#.utf8)
            case .read: return try JSONEncoder().encode(selected)
            case .forget:
                XCTAssertFalse(state.removed)
                state.removed = true
                return Data(#"{"removed":true}"#.utf8)
            default: throw CancellationError()
            }
        }
        let host = NSHostingView(rootView: LinksPanel(source: source, subject: subject, target: nil)
            .environment(\.accessibilityEnabled, true))
        let rect = NSRect(x: 0, y: 0, width: 360, height: 400)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        for action in ["item." + selected.id, "forget", "confirm"] {
            let control = try SnapshotRenderer.element(in: host, id: "vapor.links." + action, enabled: true)
            XCTAssertTrue(control.accessibilityPerformPress?() == true)
        }
        _ = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + next.id, enabled: true)
        XCTAssertTrue(state.removed)
    }

    // spec[verify library.reader.summary]
    func testQuotedSentencesStayDistinctFromGeneratedSummariesWhenExpanded() async {
        let run = "https://github.com/team/demo/actions/runs/12345678901"
        // A cut at the old 220-character boundary would link to a different run.
        let start = "Excerpt · " + String(repeating: "Read the report. ", count: 9)
        let quote = start + String(repeating: "x", count: 224 - start.count - run.count) + " " + run
        XCTAssertEqual(quote.count, 225)
        let compact = LinksPanel.summary(quote, expanded: false)
        XCTAssertEqual(compact.prose.prefix, "Excerpt · ")
        XCTAssertEqual(compact.prose.prefix + compact.prose.source, quote)
        XCTAssertEqual(compact.toggle, "Full excerpt")
        let full = LinksPanel.summary(quote, expanded: true)
        XCTAssertEqual(full.prose, compact.prose)
        let row = await MarkdownPreview.shared.render(.init(compact.prose.source))
        XCTAssertEqual(row?.spans.compactMap(\.link?.url.absoluteString), [run])
        XCTAssertEqual(full.toggle, "Collapse excerpt")
        let generated = LinksPanel.summary("The author reviews an excerpt.", expanded: false)
        XCTAssertEqual(generated.prose.prefix, "✦ ")
        XCTAssertEqual(generated.prose.source, "The author reviews an excerpt.")
        XCTAssertNil(generated.toggle)
    }

    // spec[verify library.capture.prompt-links+2] spec[ref library.capture.per-writing-limit]
    func testStatusDoesNotEnableSavingAndSelectedAddressStaysOnStdin() async throws {
        let scope = FieldSubject(kind: .session, id: "draft", host: "east", project: "paper")
        let saved = item(id: kept, revision: 7, kept: true)
        let source = PanelLibrary(links: true) { key, action, file, bytes in
            XCTAssertEqual(key, scope)
            XCTAssertNil(file)
            switch action {
            case .status, .off, .on:
                XCTAssertTrue(bytes.isEmpty)
                return Data("{\"enabled\":\(action == .on)}".utf8)
            case .choices:
                return Data("{\"urls\":[\"\(saved.url)\"]}".utf8)
            case .save:
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(body["url"] as? String, saved.url)
                XCTAssertEqual(Set(body.keys), ["subject", "url"])
                return try JSONEncoder().encode(saved)
            default: throw CancellationError()
            }
        }
        let start = try await source.policy(scope)
        XCTAssertFalse(start.enabled)
        let on = try await source.policy(scope, change: true)
        XCTAssertTrue(on.enabled)
        let choices = try await source.choices(scope)
        let receipt = try await source.save(scope, choice: XCTUnwrap(choices.first))
        XCTAssertEqual(receipt.id, saved.id)
        let off = try await source.policy(scope, change: false)
        XCTAssertFalse(off.enabled)
        XCTAssertFalse(PanelLibrary.Item.validAddress("https://private@example.org"))
    }

    // spec[verify library.capture.prompt-links+2]
    func testPrivateNoteAndSharedPromptKeepSeparateChoicesForTheSameURL() async throws {
        let scope = FieldSubject(kind: .session, id: "draft", host: "east", project: "paper")
        let saved = item(id: kept, revision: 7, kept: true)
        let source = PanelLibrary(links: true, host: "east", writingPolicy: true) { _, action, _, bytes in
            if action == .choices {
                return try JSONSerialization.data(withJSONObject: ["urls": [saved.url], "private_urls": [saved.url]])
            }
            XCTAssertEqual(action, .save)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["private"] as? Bool, true)
            return try JSONEncoder().encode(saved)
        }
        let choices = try await source.choices(scope)
        XCTAssertEqual(choices.map(\.personal), [false, true])
        _ = try await source.save(scope, choice: XCTUnwrap(choices.last))
    }

    func testRepliesOnlyPolicyRequiresAnExplicitUpgradeOnTheSameHost() async throws {
        let source = PanelLibrary(links: true, host: "east", writingPolicy: true) { _, action, _, data in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["host_id"] as? String, "east")
            XCTAssertEqual(body["scope"] as? String, "writing")
            switch action {
            case .status:
                XCTAssertNil(body["revision"])
                return Data(#"{"enabled":true,"scope":"replies","host_id":"east","revision":3}"#.utf8)
            case .on:
                XCTAssertEqual(body["revision"] as? Int, 3)
                return Data(#"{"enabled":true,"scope":"writing","host_id":"east","revision":4}"#.utf8)
            case .off:
                XCTAssertEqual(body["revision"] as? Int, 4)
                return Data(#"{"enabled":false,"scope":"off","host_id":"east","revision":5}"#.utf8)
            default: throw CancellationError()
            }
        }
        let before = try await source.policy(subject)
        XCTAssertEqual(before.scope, .replies)
        let writing = try await source.policy(subject, change: true, revision: before.revision)
        XCTAssertEqual(writing.scope, .writing)
        let off = try await source.policy(subject, change: false, revision: writing.revision)
        XCTAssertEqual(off.scope, .off)
        let other = FieldSubject(kind: .session, id: "abc", host: "west", project: "paper")
        for (target, revision) in [(subject, nil as UInt64?), (other, before.revision)] {
            do {
                _ = try await source.policy(target, change: true, revision: revision)
                XCTFail("A change needs a matching host and a revision")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
        }
    }

    // spec[verify library.reader.search]
    func testOffsetOverlapKeepsDistinctPassagesOnTheSamePageAndInTheSameLink() {
        let row = item(id: kept, revision: 7, kept: true, markdown: "")
        func hit(_ page: Int, _ text: String) -> PanelLibrary.Hit {
            .init(item: row, headings: ["Planets"], page: page, excerpt: text)
        }
        let first = PanelLibrary.Result(hits: [hit(2, "Rings")], mode: "lexical")
        let next = PanelLibrary.Result(hits: [hit(2, "Rings"), hit(2, "Moons"), hit(3, "Rings")], mode: "lexical")
        let combined = first.appending(next)
        XCTAssertEqual(combined.hits.map(\.excerpt), ["Rings", "Moons", "Rings"])
        XCTAssertEqual(combined.hits.map(\.page), [2, 2, 3])
        XCTAssertEqual(combined.appending(next).hits.count, 3)
    }

    // spec[verify library.reader.search] spec[verify library.reader.markdown]
    func testFilteredSearchIsLocalAndSurfacesFallbackAndExactPDFPage() async throws {
        let row = try JSONEncoder().encode(item(id: kept, revision: 7, kept: true, markdown: ""))
        let source = PanelLibrary(links: true) { _, action, file, bytes in
            XCTAssertEqual(action, .search)
            XCTAssertNil(file)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["subject"] as? [String: String], ["host_id": "east", "kind": "mission", "id": "brief"])
            XCTAssertEqual(body["semantic"] as? Bool, true)
            let filter = try XCTUnwrap(body["filter"] as? [String: Any])
            XCTAssertEqual(filter["format"] as? String, "pdf")
            XCTAssertEqual(filter["kept"] as? Bool, true)
            XCTAssertEqual(filter["q"] as? String, "icy rings")
            XCTAssertEqual(filter["offset"] as? Int, 25)
            return Data("""
            {"mode":"lexical","hits":[{"item":\(String(decoding: row, as: UTF8.self)),
             "page":2,"headings":["Planets"],"excerpt":"Icy rings"}]}
            """.utf8)
        }
        let filter = PanelLibrary.Filter(q: "icy rings", format: "pdf", kept: true, offset: 25)
        let result = try await source.find(subject, filter: filter, semantic: true)
        XCTAssertEqual(result.mode, "lexical")
        XCTAssertEqual(result.hits.first?.page, 2)
        XCTAssertEqual(result.hits.first?.headings, ["Planets"])
    }

    // spec[verify library.reader.markdown] spec[verify markdown.link.target-shown]
    func testSearchNeverOffersAPartialPullRequestAtTheExcerptBoundary() async throws {
        let row = item(id: kept, revision: 1, kept: true, markdown: "")
        let guide = "https://example.invalid/guide"
        let pull = "https://github.com/team/demo/pull/123"
        let start = guide + " e\u{301} "
        for length in [239, 240, 241] {
            let address = length == 239 ? pull : String(pull.dropLast(2))
            let count = length - start.unicodeScalars.count - address.unicodeScalars.count - 1
            let text = start + String(repeating: "a", count: count) + " " + address
            XCTAssertEqual(text.unicodeScalars.count, length)
            XCTAssertLessThan(text.count, length)
            let hit = PanelLibrary.Hit(item: row, headings: [], page: nil, excerpt: text)
            for mode in ["semantic", "lexical"] {
                let input = MarkdownPreview.Input(hit.excerpt, end: hit.excerptEnd(mode: mode))
                let result = await MarkdownPreview.shared.render(input)
                let expected = mode == "semantic" && length < 240 ? [guide, pull] : [guide]
                XCTAssertEqual(result?.spans.compactMap(\.link?.url.absoluteString), expected, "\(mode) \(length)")
            }
        }
    }

    func testMustReviewTheExactOriginalAndReceiveTheProposedBytes() async throws {
        let proposed = item(id: proposal, revision: 3, kept: false, markdown: "New\n\n[source](https://example.org)")
        let saved = item(id: kept, revision: 7, kept: true)
        let stale = item(id: kept, revision: 8, kept: true)
        let reply = item(id: kept, revision: 8, kept: true, markdown: proposed.markdown)
        XCTAssertTrue(proposed.replaces(saved))
        XCTAssertFalse(proposed.replaces(stale))
        XCTAssertFalse(stale.confirms(proposed))
        let source = PanelLibrary(links: true) { _, action, _, bytes in
            XCTAssertEqual(action, .keep)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["id"] as? String, proposed.id)
            XCTAssertEqual(body["revision"] as? Int, 3)
            XCTAssertNil(body["markdown"])
            return try JSONEncoder().encode(reply)
        }
        do {
            _ = try await source.apply(subject, item: proposed, original: stale, forget: false)
            XCTFail("A stale proposal must not be applied.")
        } catch {}
        let result = try await source.apply(subject, item: proposed, original: saved, forget: false)
        XCTAssertEqual(result?.markdown, proposed.markdown)
        XCTAssertEqual(result?.revision, 8)
    }

    // spec[verify library.reader.open] spec[verify library.reader.chip]
    func testPinCarriesOnlyTheIDAndRepeatedOpeningUsesOneTab() throws {
        let data = Data(#"{"host_id":"east","kind":"mission","id":"brief","tabs":[],"revision":1}"#.utf8)
        let panel = try ConversationPanel.read(data, for: subject)
        let next = try XCTUnwrap(panel.pinningLink(kept))
        XCTAssertEqual(next.focus, next.tabs.first?.id)
        XCTAssertEqual(next.tabs.first?.title, "Links")
        XCTAssertEqual(next.tabs.first?.target, kept)
        XCTAssertEqual(next, next.pinningLink(kept))
        XCTAssertNil(panel.pinningLink("https://example.org"))
        XCTAssertNil(panel.pinningLink("../../source"))
    }

    // spec[verify app.music.project]
    func testTakeReadsOnlyTheVerifiedProjectBeforePreview() async throws {
        let projectID = "f_" + String(repeating: "0", count: 26)
        let audioID = "f_" + String(repeating: "1", count: 26)
        let project = Data(#"{"version":1,"score":"v19.Night-Bus/tempo=92/A=bass:1--1","credits":[]}"#.utf8)
        let hash = SHA256.hash(data: project).map { String(format: "%02x", $0) }.joined()
        let body = Data("""
        {"host_id":"east","kind":"mission","id":"brief","tabs":[{"id":"take-\(hash)","app":"music",
        "title":"Take","target":"\(projectID):\(audioID)"}],"revision":3}
        """.utf8)
        let tab = try XCTUnwrap(try ConversationPanel.read(body, for: subject).tabs.first)
        let source = PanelLibrary(links: false) { _, action, id, _ in
            XCTAssertEqual(id, projectID)
            if action == .meta {
                return Data("""
                {"id":"\(projectID)","bytes":\(project.count),"sha256":"\(hash)",
                "name":"track.vmusic","mime":"application/octet-stream"}
                """.utf8)
            }
            XCTAssertEqual(action, .cat)
            return project
        }
        let take = try await MusicTake.load(source, subject, tab: tab)
        XCTAssertEqual(take.title, "Night Bus")
        XCTAssertEqual(take.project, project)
        let invalid = PanelFile(id: projectID, name: "track.vmusic.txt", mime: "application/octet-stream",
                                bytes: project.count, sha256: hash)
        XCTAssertFalse(invalid.accepts(id: projectID, project: true))
        XCTAssertFalse(invalid.matches(Data(repeating: 0, count: project.count)))
        XCTAssertFalse(PanelFile.validID("f_../../name"))
        for score in ["http://example.org", "v19.Name/tempo=118", "v19.Name/A=x?y", "v19./A="] {
            let malformed = Data("{\"version\":1,\"score\":\"\(score)\",\"credits\":[]}".utf8)
            XCTAssertThrowsError(try MusicTake(bytes: malformed, audioID: audioID))
        }
    }

    func testPlayerLinkIncludesOnlyTheSelectedScoreAndStaysInThePlayer() throws {
        let audioID = "f_" + String(repeating: "1", count: 26)
        func link(_ score: String) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 1, "score": score,
                "credits": [["section": 0, "part": "keys", "source": "self-reported", "model": "Private"]]
            ])
            return try MusicTake(bytes: data, audioID: audioID).playerLink
        }
        let score = "v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-"
        XCTAssertEqual(try link(score), "https://vapor.town/music/" + score)
        for invalid in ["v19.Name/../../A=x", "v19.Name/./A=x", "v19.Name/../\u{301}/A=x",
                        "v19.Name/A=x\\..\\..", "v19.Name/A=x\\\u{301}"] {
            XCTAssertNil(try link(invalid))
        }
        for delimiter in ["%", "?", "#", " ", "\u{FEFF}"] {
            XCTAssertThrowsError(try link("v19.Name/A=x" + delimiter + "\u{301}y"))
        }
    }

    private func wav(frames: Int) -> Data {
        let size = frames * 4
        var audio = Data(repeating: 0, count: 44 + size)
        audio.replaceSubrange(0..<4, with: "RIFF".utf8)
        audio.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
        audio.replaceSubrange(36..<40, with: "data".utf8)
        for (index, value) in [(4, 36 + size), (16, 16), (20, 0x20001), (24, 44100), (28, 176400), (32, 0x100004), (40, size)] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { audio.replaceSubrange(index..<index + 4, with: $0) }
        }
        return audio
    }

    func testMusicPlaysTheFullEffectsTailWithoutRaisingTheFilesPreviewLimit() async throws {
        let frames = (240 + 4) * 44_100
        let id = "f_" + String(repeating: "1", count: 26)
        let project = Data(#"{"version":1,"score":"v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-","credits":[]}"#.utf8)
        let take = try MusicTake(bytes: project, audioID: id)
        let audio = wav(frames: frames)
        let hash = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        func file(bytes: Int) -> PanelFile {
            PanelFile(id: id, name: "take.wav", mime: "audio/wav", bytes: bytes, sha256: hash)
        }
        XCTAssertFalse(file(bytes: audio.count).playable)
        XCTAssertNil(SelectedMediaSource.openVerifiedMedia(audio, ext: "wav"))
        let meta = try JSONEncoder().encode(file(bytes: audio.count))
        let source = PanelLibrary(links: false) { _, action, requested, _ in
            XCTAssertEqual(requested, id)
            if action == .meta { return meta }
            XCTAssertEqual(action, .cat)
            return audio
        }
        let stream = try await take.preview(source, subject)
        XCTAssertEqual(try stream.read(offset: Int64(audio.count - 4), upTo: 4), audio.suffix(4))
        XCTAssertFalse(file(bytes: audio.count + 4).accepts(id: id, project: false))
        XCTAssertNil(SelectedMediaSource.openMusic(wav(frames: frames + 1)))
    }

    func testOnlyTheDeclaredPCMContainerEntersThePrivatePlayer() throws {
        var audio = wav(frames: 1)
        XCTAssertTrue(MusicTake.isWAV(audio))
        let snapshot = try XCTUnwrap(SelectedMediaSource.openVerifiedMedia(audio, ext: "wav"))
        XCTAssertEqual(try snapshot.read(offset: 0, upTo: audio.count), audio)
        audio[22] = 1
        XCTAssertFalse(MusicTake.isWAV(audio))
        XCTAssertFalse(MusicTake.isWAV(audio.prefix(44)))
    }
}
#endif
