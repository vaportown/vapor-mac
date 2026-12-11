// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporMacCore
@testable import VaporUI

@MainActor
final class FieldQuoteTests: XCTestCase {
    private let body = "📚 café and café"
    private let revision = String(repeating: "1", count: 32)
    private let subject = FieldSubject(kind: .session, id: "reading", host: "desk", project: "books")

    private func post() -> ForumPost {
        ForumPost(id: "p", threadId: "t", project: "books", authorLabel: "Reader", bodyMd: body, createdAt: 1)
    }

    func testSelectionUsesTheDisplayedOccurrenceAndSourceReceipt() throws {
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: subject))
        let range = (body as NSString).range(of: "café", options: .backwards)
        let id = UUID()
        func capture(_ range: NSRange) -> FieldQuoteSelection? {
            FieldQuoteSelection.make(post: post(), subject: subject, range: range, comment: "Later", requestId: id,
                                     source: source, revision: revision)
        }
        let selected = try XCTUnwrap(capture(range))
        XCTAssertEqual(selected.sourceRevision, revision)
        let saved = SavedForumQuote(selection: selected, text: "café")
        XCTAssertEqual(saved.selectedRange(post: post(), subject: subject, revision: revision), range)
        XCTAssertNil(saved.selectedRange(post: post(), subject: subject, revision: String(repeating: "2", count: 32)))
        XCTAssertEqual(selected.startUTF8, body.utf8.count - "café".utf8.count)
        XCTAssertEqual(selected.endUTF8, body.utf8.count)
        XCTAssertEqual(selected.surface.field?.id, "reading")
        XCTAssertNil(capture(NSRange(location: 1, length: 1))) // Half of the emoji's surrogate pair.
        XCTAssertNil(capture(NSRange(location: 0, length: Int.max)))
        XCTAssertEqual(capture(range), selected)
        let replacement = ForumPost(id: "p", threadId: "t", project: "books", authorLabel: "Reader",
                                    bodyMd: "📚 café and tea", createdAt: 1)
        XCTAssertNil(FieldQuoteSelection.make(post: replacement, subject: subject, range: NSRange(location: 0, length: 2),
                                              comment: "", requestId: id, source: source, revision: revision))
        XCTAssertThrowsError(try FieldQuoteSource.revision(Data(#"{"source_revision":"invalid"}"#.utf8)))
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(selected))
        let data = try JSONSerialization.data(withJSONObject: ["items": [["selection":wire, "text":"café"]], "next_before":8])
        XCTAssertEqual(try FieldQuotePage.read(data, subject: subject, before: 10).items.first?.id, selected.requestId)
        XCTAssertThrowsError(try FieldQuotePage.read(data, subject: subject, before: 8))
        let elsewhere = FieldSubject(kind: .session, id: "reading", host: "other", project: "books")
        XCTAssertThrowsError(try FieldQuotePage.read(data, subject: elsewhere, before: nil))
    }

    private actor Calls {
        var operations = [FieldQuoteAccess.Operation]()
        var selection: FieldQuoteSelection?
        func run(_ operation: FieldQuoteAccess.Operation, _ data: Data) throws -> Data {
            operations.append(operation)
            switch operation {
            case .prepare:
                let source = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:String])
                XCTAssertEqual(Set(source.keys), ["host_id","project","post_id","thread_id","body_sha256"])
                return Data(#"{"source_revision":"11111111111111111111111111111111"}"#.utf8)
            case .save:
                selection = try JSONDecoder().decode(FieldQuoteSelection.self, from: data)
                return Data(#"{"saved":true}"#.utf8)
            case .search:
                let items: [[String: Any]] = try selection.map {
                    [["text":"café", "selection":try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))]]
                } ?? []
                return try JSONSerialization.data(withJSONObject: ["items":items, "next_before":NSNull()])
            case .forget:
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:String])
                XCTAssertEqual(receipt["request_id"], selection?.requestId)
                selection = nil
                return Data(#"{"forgotten":true}"#.utf8)
            }
        }
    }

    func testNativeSelectionSavedSearchAndRemovalThroughFieldControls() async throws {
        let calls = Calls()
        let access = FieldQuoteAccess(host: "desk") { try await calls.run($0, $1) }
        let root = FieldQuotePicker(access: access, subject: subject, post: post()).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: 550, height: 320)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect

        func elements(_ root: AnyObject) -> [NSObject] {
            var seen = Set<ObjectIdentifier>()
            var result = [NSObject]()
            func visit(_ object: NSObject) {
                guard seen.insert(ObjectIdentifier(object)).inserted, result.count < 400 else { return }
                result.append(object)
                for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                    let selector = NSSelectorFromString(name)
                    guard object.responds(to: selector),
                          let children = object.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                    for case let child as NSObject in children { visit(child) }
                }
            }
            if let root = root as? NSObject { visit(root) }
            return result
        }
        func element(_ root: AnyObject, _ label: String) -> AnyObject? {
            elements(root).first { item in
                let value: AnyObject = item
                return value.accessibilityLabel?() == label || value.accessibilityIdentifier?() == label
            }
        }
        func textView(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, !text.isEditable { return text }
            return view.subviews.lazy.compactMap { textView($0) }.first
        }
        func wait(_ description: String, _ action: () -> Bool) async throws {
            for _ in 0..<120 {
                window.contentView?.layoutSubtreeIfNeeded()
                if action() { return }
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTFail(description)
            throw NSError(domain: "FieldQuoteJourney", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
        }
        func press(_ root: NSView, _ label: String) async throws {
            try await wait("Press " + label) { element(root, label)?.accessibilityPerformPress?() == true }
        }
        try await press(host, "vapor.field.quote.select")
        try await wait("Wait for source approval") { textView(host) != nil }
        let text = try XCTUnwrap(textView(host))
        XCTAssertEqual(text.string, body)
        text.setSelectedRange((body as NSString).range(of: "café", options: .backwards))
        try await press(host, "vapor.field.quote.save")
        try await wait("Close selector after confirmed save") { textView(host) == nil }
        let selection = await calls.selection
        XCTAssertEqual(selection?.startUTF8, body.utf8.count - "café".utf8.count)
        XCTAssertEqual(selection?.sourceRevision, revision)

        let snapshot = ForumSnapshot(posts: [post()])
        var opened: SavedForumQuote?
        let reader = NSHostingView(rootView: FieldSavedPassages(subject: subject, access: access, snapshot: snapshot,
                                                                open: { opened = $0 }).frame(width: 550, height: 320).environment(\.accessibilityEnabled, true))
        window.contentView = reader
        reader.frame = rect
        try await press(reader, "vapor.field.quote.open")
        let found = try XCTUnwrap(opened)
        XCTAssertEqual(found.selection.threadId, "t")
        let context = NSHostingView(rootView: FieldPassageContext(subject: subject, post: post(), quote: found, access: access,
                                                                  back: {}, thread: {}).modifier(FieldQuoteVisibility())
                                    .frame(width: 550, height: 320))
        window.contentView = context
        try await wait("Reopen exact selected passage") { textView(context) != nil }
        XCTAssertEqual(textView(context)?.selectedRange(), (body as NSString).range(of: "café", options: .backwards))
        NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
        try await wait("Withdraw passage while backgrounded") { textView(context) == nil }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await wait("Recheck passage on foreground") { textView(context) != nil }
        window.contentView = reader
        try await press(reader, "vapor.field.quote.forget")
        try await press(reader, "vapor.field.quote.remove")
        try await wait("Remove row after confirmation") { element(reader,"vapor.field.quote.open") == nil }
        let operations = await calls.operations
        XCTAssertTrue(operations.contains(.prepare) && operations.contains(.save) && operations.contains(.search) && operations.contains(.forget))
    }
}
