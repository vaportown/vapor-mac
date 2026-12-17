// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporMacCore
@testable import VaporUI

@MainActor
final class FieldReadingPositionTests: XCTestCase {
    private let subject = FieldSubject(kind: .session, id: "reading", host: "dêsk", project: "books")
    private let post = ForumPost(id: "p", threadId: "t", project: "books", authorLabel: "Reader",
                                 bodyMd: String(repeating: "café on the shelf\n", count: 160), createdAt: 1)
    private let frame = NSRect(x: 0, y: 0, width: 460, height: 240)

    private func passage(_ revision: String = "1", id: UUID = UUID(), in sourcePost: ForumPost? = nil) throws -> SavedForumQuote {
        let post = sourcePost ?? self.post
        let text = String(post.bodyMd.prefix(4))
        let source = try XCTUnwrap(FieldQuoteSource(post: post, subject: subject))
        let selection = try XCTUnwrap(FieldQuoteSelection.make(post: post, subject: subject,
            range: NSRange(location: 0, length: text.utf16.count), comment: "", requestId: id, source: source,
            revision: String(repeating: revision, count: 32)))
        return SavedForumQuote(selection: selection, text: text)
    }

    private actor Reads {
        var count = 0
        private var replies: [Int: CheckedContinuation<Data, Never>] = [:]
        func request() async -> Data {
            count += 1
            let number = count
            // Deliberately deliver old replies even after cancellation, but
            // never leave a suspended reader behind after a failed assertion.
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                replies.removeValue(forKey: number)?.resume(returning: Data())
            }
            defer { timeout.cancel() }
            return await withCheckedContinuation { replies[number] = $0 }
        }
        func respond(_ items: [SavedForumQuote], to number: Int? = nil, next: Int64? = nil) throws {
            struct Page: Encodable { let items: [SavedForumQuote]; let next_before: Int64? }
            let data = try JSONEncoder().encode(Page(items: items, next_before: next))
            try XCTUnwrap(replies.removeValue(forKey: number ?? count)).resume(returning: data)
        }
    }

    // spec[verify field.forum.discussions]
    func testHostBytesAndSkippedGenerationsEndAnAuthorizedRead() async throws {
        let reads = Reads()
        let saved = try passage()
        func reader(_ host: String) -> some View {
            let owner = FieldSubject(kind: .session, id: subject.id, host: host, project: subject.project)
            let access = FieldQuoteAccess(host: host) { _, _ in await reads.request() }
            return FieldPassageContext(subject: owner, post: post, quote: saved, access: access,
                fromThisSession: true, back: {}, thread: {}).modifier(FieldQuoteVisibility())
                .frame(width: frame.width, height: frame.height)
        }
        let host = NSHostingView(rootView: reader("dêsk"))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = frame
        func text() -> NSTextView? { scroll(host)?.documentView as? NSTextView }
        try await wait(window) { await reads.count == 1 }
        try await reads.respond([saved])
        try await wait(window) { text() != nil }
        text()?.setSelectedRange(NSRange(location: 18, length: 4))
        host.rootView = reader("de\u{302}sk")
        try await wait(window) { await reads.count == 2 }
        XCTAssertNil(text())
        host.rootView = reader("dêsk")
        try await wait(window) { await reads.count == 3 }
        try await reads.respond([saved], to: 2)
        XCTAssertNil(text())
        try await reads.respond([saved])
        try await wait(window) { text()?.selectedRange() == NSRange(location: 0, length: 4) }
        text()?.setSelectedRange(NSRange(location: 18, length: 4))
        advance()
        try await wait(window) { await reads.count == 4 }
        advance()
        try await wait(window) { await reads.count == 5 }
        try await reads.respond([saved], to: 4)
        try await reads.respond([])
        advance()
        try await wait(window) { await reads.count == 6 }
        try await reads.respond([saved])
        try await wait(window) { text()?.selectedRange() == NSRange(location: 0, length: 4) }
    }

    func testSourceSpellingChangesRequireANewReceipt() async throws {
        let reads = Reads()
        let saved = try passage()
        let access = FieldQuoteAccess(host: "dêsk") { _, _ in await reads.request() }
        func reader(_ source: ForumPost, _ quote: SavedForumQuote) -> some View {
            FieldPassageContext(subject: subject, post: source, quote: quote, access: access,
                fromThisSession: true, back: {}, thread: {})
                .frame(width: frame.width, height: frame.height)
                .environment(\.accessibilityEnabled, true)
        }
        let host = NSHostingView(rootView: reader(post, saved))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = frame
        try await wait(window) { await reads.count == 1 }
        try await reads.respond([saved])
        func text() -> NSTextView? { scroll(host)?.documentView as? NSTextView }
        try await wait(window) { text() != nil }
        let original = try XCTUnwrap(text())
        XCTAssertTrue(original.string.utf8.elementsEqual(post.bodyMd.utf8))
        original.setSelectedRange(NSRange(location: 18, length: 4))
        let replacement = ForumPost(id: post.id, threadId: post.threadId, project: post.project,
                                    authorLabel: post.authorLabel, bodyMd: post.bodyMd.decomposedStringWithCanonicalMapping,
                                    createdAt: post.createdAt)
        XCTAssertEqual(replacement, post)
        XCTAssertFalse(replacement.bodyMd.utf8.elementsEqual(post.bodyMd.utf8))
        host.rootView = reader(replacement, saved)
        try await wait(window) { await reads.count == 2 }
        XCTAssertNil(scroll(host))
        try await reads.respond([saved])
        try await wait(window) { self.find(host, "The saved passage is unavailable in this revision.") != nil }
        XCTAssertNil(scroll(host))

        let revised = try passage("2", in: replacement)
        host.rootView = reader(replacement, revised)
        try await wait(window) { await reads.count == 3 }
        XCTAssertNil(scroll(host))
        try await reads.respond([revised])
        try await wait(window) { text()?.selectedRange() == NSRange(location: 0, length: 5) }
        let reopened = try XCTUnwrap(text())
        XCTAssertTrue(reopened.string.utf8.elementsEqual(replacement.bodyMd.utf8))
    }

    private func wait(_ window: NSWindow, _ condition: () async -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The Field reader did not reach the expected state", line: line)
        throw CocoaError(.coderValueNotFound)
    }

    private func scroll(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? VaporOverlayScrollView { return scroll }
        for child in view.subviews { if let found = scroll(child) { return found } }
        return nil
    }

    private func advance() {
        // Advance the visibility modifier while it stays active, without waiting for its timer.
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func find(_ root: AnyObject, _ label: String) -> AnyObject? {
        var seen: Set<ObjectIdentifier> = []
        func visit(_ item: AnyObject) -> AnyObject? {
            guard let object = item as? NSObject, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
            if item.accessibilityLabel?() == label || item.accessibilityIdentifier?() == label
                || (object.responds(to: NSSelectorFromString("accessibilityValue"))
                    && object.value(forKey: "accessibilityValue") as? String == label) { return item }
            for key in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                guard object.responds(to: NSSelectorFromString(key)), let children = object.value(forKey: key) as? NSArray else { continue }
                for child in children { if let found = visit(child as AnyObject) { return found } }
            }
            return nil
        }
        return visit(root)
    }

    func testPassageResumesOnlyAfterAnIdenticalAuthorizedRead() async throws {
        let reads = Reads()
        let access = FieldQuoteAccess(host: "dêsk") { _, _ in await reads.request() }
        let id = UUID()
        let saved = try passage(id: id)
        let host = NSHostingView(rootView: FieldPassageContext(subject: subject, post: post, quote: saved,
            access: access, fromThisSession: true, back: {}, thread: {}).modifier(FieldQuoteVisibility())
            .frame(width: frame.width, height: frame.height)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = frame
        func text() -> NSTextView? { scroll(host)?.documentView as? NSTextView }
        try await wait(window) { await reads.count == 1 }
        try await reads.respond([saved])
        try await wait(window) {
            (text()?.frame.height ?? 0) > 600 && (self.scroll(host)?.contentView.bounds.height ?? 0) > 120
        }
        let original = try XCTUnwrap(text())
        let selection = NSRange(location: 18 * 24, length: 4)
        original.setSelectedRange(selection)
        scroll(host)?.contentView.scroll(to: NSPoint(x: 0, y: 320))
        XCTAssertEqual(scroll(host)?.contentView.bounds.minY, 320)
        advance()
        try await wait(window) { await reads.count == 2 }
        XCTAssertNil(text(), "An outstanding permission check withdraws the text")
        try await reads.respond([saved])
        try await wait(window) { text()?.selectedRange() == selection && self.scroll(host)?.contentView.bounds.minY == 320 }
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
        try await wait(window) { text() == nil }
        advance()
        try await wait(window) { await reads.count == 3 }
        try await reads.respond([saved])
        try await wait(window) { text()?.selectedRange() == NSRange(location: 0, length: 4) }
        advance()
        try await wait(window) { await reads.count == 4 }
        try await reads.respond([passage("2", id: id)])
        try await wait(window) { self.find(host, "The saved passage is unavailable in this revision.") != nil }
        XCTAssertNil(text())
    }

    // spec[verify field.forum.discussions]
    func testOlderPassagesRecheckEveryPageBeforeRestoringTheReadingPosition() async throws {
        let reads = Reads()
        let access = FieldQuoteAccess(host: "dêsk") { _, _ in await reads.request() }
        let first = try (0..<12).map { _ in try passage() }
        let older = try (0..<12).map { _ in try passage() }
        let host = NSHostingView(rootView: FieldSavedPassages(subject: subject, access: access,
            snapshot: ForumSnapshot(posts: [post]), fromSession: .constant(false), open: { _ in XCTFail("Unexpected open") })
            .modifier(FieldQuoteVisibility()).frame(width: frame.width, height: frame.height))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = frame
        try await wait(window) { await reads.count == 1 }
        try await reads.respond(first, next: 2)
        try await wait(window) { (self.scroll(host)?.documentView?.frame.height ?? 0) > 500 }
        let list = try XCTUnwrap(scroll(host))
        let height = try XCTUnwrap(list.documentView?.frame.height)
        list.contentView.scroll(to: NSPoint(x: 0, y: height - list.contentView.bounds.height - 10))
        list.reflectScrolledClipView(list.contentView)
        try await wait(window) { await reads.count == 2 }
        try await reads.respond(older)
        try await wait(window) { (list.documentView?.frame.height ?? 0) > height * 1.5 }
        list.contentView.scroll(to: NSPoint(x: 0, y: height + 20))
        let y = list.contentView.bounds.minY
        advance()
        try await wait(window) { await reads.count == 3 }
        XCTAssertNil(scroll(host))
        try await reads.respond(first, next: 2)
        try await wait(window) { await reads.count == 4 }
        XCTAssertNil(scroll(host), "Only the first page has been reauthorized")
        try await reads.respond(older)
        try await wait(window) { self.scroll(host)?.contentView.bounds.minY == y }
        advance()
        try await wait(window) { await reads.count == 5 }
        try await reads.respond(first, next: 2)
        try await wait(window) { await reads.count == 6 }
        try await reads.respond(Array(older.reversed()))
        try await wait(window) { (self.scroll(host)?.documentView?.frame.height ?? 0) > height * 1.5 }
        XCTAssertEqual(scroll(host)?.contentView.bounds.minY, 0)
    }

    func testSavedListResumesOnlyForAnUnchangedPage() async throws {
        let reads = Reads()
        let access = FieldQuoteAccess(host: "dêsk") { _, _ in await reads.request() }
        let items = try (0..<16).map { _ in try passage() }
        let host = NSHostingView(rootView: FieldSavedPassages(subject: subject, access: access,
            snapshot: ForumSnapshot(posts: [post]), fromSession: .constant(false), open: { _ in })
            .modifier(FieldQuoteVisibility()).frame(width: frame.width, height: frame.height)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.frame = frame
        try await wait(window) { await reads.count == 1 }
        try await reads.respond(items)
        try await wait(window) {
            (self.scroll(host)?.documentView?.frame.height ?? 0) > 600
                && (self.scroll(host)?.contentView.bounds.height ?? 0) > 120
        }
        try await wait(window) { self.find(host, "vapor.field.quote.forget")?.accessibilityPerformPress?() == true }
        try await wait(window) { self.find(host, "vapor.field.quote.remove") != nil }
        scroll(host)?.contentView.scroll(to: NSPoint(x: 0, y: 300))
        XCTAssertEqual(scroll(host)?.contentView.bounds.minY, 300)
        advance()
        try await wait(window) { await reads.count == 2 }
        XCTAssertNil(scroll(host))
        try await reads.respond(items)
        try await wait(window) { self.scroll(host)?.contentView.bounds.minY == 300 }
        XCTAssertNil(find(host, "vapor.field.quote.remove"))
        advance()
        try await wait(window) { await reads.count == 3 }
        try await reads.respond(items.reversed())
        try await wait(window) { (self.scroll(host)?.documentView?.frame.height ?? 0) > 600 }
        XCTAssertEqual(scroll(host)?.contentView.bounds.minY, 0)
    }
}
