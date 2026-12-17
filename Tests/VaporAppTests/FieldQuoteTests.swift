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

    func testInterruptedQuoteRequiresTheSameBindingAndFreshPassageReceipt() async throws {
        let held = FieldQuoteRecovery()
        var draft = FieldQuoteDraft()
        draft.selected = (body as NSString).range(of: "café", options: .backwards)
        draft.comment = "cafe\u{301}"
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: subject))
        func owner(account: String = "café", native: String = "first") -> FieldQuoteRecord {
            var row = TaskRecord(id: "reading", prompt: "", title: "", provider: .codex, cwd: "", project: "books",
                                 rexSession: "", accountId: account, sessionId: "wrapper", state: .working,
                                 headline: "", createdAtSecs: 1, updatedAtSecs: 1, hostId: "desk")
            row.facets["vapor.native_session"] = .object(["id": .string(native)])
            return .session(row)
        }
        func access(_ receipt: String, generation: UInt64 = 1, retry: Bool = true) -> FieldQuoteAccess {
            FieldQuoteAccess(host: "desk", generation: generation, interrupted: { retry }) { operation, _ in
                XCTAssertEqual(operation, .prepare)
                return Data("{\"source_revision\":\"\(receipt)\"}".utf8)
            }
        }
        let live = access(revision)
        func pause(_ route: FieldQuoteAccess) {
            held.hold(draft, source: source, revision: revision, subject: subject, record: owner(), access: route)
        }
        pause(access(revision, retry: false))
        XCTAssertTrue(held.markers.isEmpty)
        pause(live)
        XCTAssertEqual(held.markers, draft.markers)
        let old = try XCTUnwrap(held.begin(subject, record: owner(), access: live))
        let visit = try XCTUnwrap(held.begin(subject, record: owner(), access: live))
        XCTAssertEqual(visit.thread, post().threadId)
        let late = await held.resume(old, post: post(), access: live)
        XCTAssertNil(late)
        XCTAssertEqual(held.markers, draft.markers)
        let resumed = await held.resume(visit, post: post(), access: live)
        let copy = try XCTUnwrap(resumed)
        XCTAssertEqual(copy.draft.id, draft.id)
        XCTAssertEqual(copy.draft.selected, draft.selected)
        XCTAssertTrue(SessionIdentity.same(copy.draft.comment, draft.comment))
        XCTAssertTrue(held.markers.isEmpty)
        let replay = await held.resume(visit, post: post(), access: live)
        XCTAssertNil(replay)

        for other in [owner(account: "cafe\u{301}"), owner(native: "second")] {
            pause(live)
            XCTAssertNil(held.begin(subject, record: other, access: live))
            XCTAssertTrue(held.markers.isEmpty)
        }
        pause(live)
        XCTAssertNil(held.begin(subject, record: owner(), access: access(revision, generation: 2)))
        XCTAssertTrue(held.markers.isEmpty)
        for denied in [access(String(repeating: "2", count: 32)), access("malformed")] {
            pause(live)
            let ticket = try XCTUnwrap(held.begin(subject, record: owner(), access: denied))
            let rejected = await held.resume(ticket, post: post(), access: denied)
            XCTAssertNil(rejected)
            XCTAssertTrue(held.markers.isEmpty)
        }
        pause(live)
        let original = try XCTUnwrap(held.begin(subject, record: owner(), access: live))
        let changed = ForumPost(id: "p", threadId: "t", project: "books", authorLabel: "Reader", bodyMd: "replacement", createdAt: 1)
        let stale = await held.resume(original, post: changed, access: live)
        XCTAssertNil(stale)
        XCTAssertTrue(held.markers.isEmpty)
    }

    func testInterruptedQuoteSurvivesTimeoutUntilTheSamePostIsVerified() async throws {
        let held = FieldQuoteRecovery()
        var draft = FieldQuoteDraft()
        draft.comment = "unsent"
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: subject))
        let live = FieldQuoteAccess(host: "desk", interrupted: { true }) { [revision] operation, _ in
            XCTAssertEqual(operation, .prepare)
            return Data("{\"source_revision\":\"\(revision)\"}".utf8)
        }
        let slow = FieldQuoteAccess(host: "desk") { _, _ in throw URLError(.timedOut) }
        let denied = FieldQuoteAccess(host: "desk") { _, _ in throw VaporClientError.unauthorized }
        for (route, permitted) in [(live, true), (denied, false)] {
            held.hold(draft, source: source, revision: revision, subject: subject, record: .mission(3), access: live)
            let ticket = try XCTUnwrap(held.begin(subject, record: .mission(3), access: live))
            held.failed(ticket, error: VaporClientError.requestTimedOut(.localDaemon))
            XCTAssertTrue(held.has(ticket, post: post()))
            held.failed(ticket, error: VaporClientError.httpError(statusCode: 503, message: ""))
            XCTAssertTrue(held.has(ticket, post: post()))
            held.reconcile(ticket, posts: [post()])
            let hidden = await held.resume(ticket, post: post(), access: slow)
            XCTAssertNil(hidden)
            XCTAssertEqual(held.markers, draft.markers)
            let retry = await held.resume(ticket, post: post(), access: route)
            if permitted {
                XCTAssertEqual(retry?.draft.comment, draft.comment)
            } else {
                XCTAssertNil(retry)
            }
            XCTAssertTrue(held.markers.isEmpty)
        }
    }

    func testInterruptedQuoteDisarmsWhenTheMissionOrPostDisappears() throws {
        let mission = FieldSubject(kind: .mission, id: "brief", host: "desk", project: "books")
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: mission))
        let live = FieldQuoteAccess(host: "desk", interrupted: { true }) { _, _ in XCTFail("Unexpected write"); return Data() }
        var draft = FieldQuoteDraft()
        draft.comment = "unsent"
        let held = FieldQuoteRecovery()
        held.hold(draft, source: source, revision: revision, subject: mission, record: .mission(3), access: live)
        XCTAssertNil(held.begin(mission, record: .mission(4), access: live))
        XCTAssertTrue(held.markers.isEmpty)
        held.hold(draft, source: source, revision: revision, subject: mission, record: .mission(3), access: live)
        let ticket = try XCTUnwrap(held.begin(mission, record: .mission(3), access: live))
        held.reconcile(ticket, posts: [])
        XCTAssertTrue(held.markers.isEmpty)
    }

    func testAnOlderSourceCheckCannotConsumeANewerComment() async throws {
        let held = FieldQuoteRecovery()
        let record = FieldQuoteRecord.mission(3)
        let mission = FieldSubject(kind: .mission, id: "brief", host: "desk", project: "books")
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: mission))
        let receipt = revision
        let live = FieldQuoteAccess(host: "desk", interrupted: { true }) { operation, _ in
            XCTAssertEqual(operation, .prepare)
            return Data("{\"source_revision\":\"\(receipt)\"}".utf8)
        }
        var before = FieldQuoteDraft()
        before.comment = "first edit"
        held.hold(before, source: source, revision: receipt, subject: mission, record: record, access: live)
        let ticket = try XCTUnwrap(held.begin(mission, record: record, access: live))
        before.comment = "next edit"
        let after = before
        let interrupted = FieldQuoteAccess(host: "desk") { operation, request in
            await MainActor.run {
                held.discard()
                held.hold(after, source: source, revision: receipt, subject: mission, record: record, access: live)
            }
            return try await live.run(operation, request)
        }
        let late = await held.resume(ticket, post: post(), access: interrupted)
        XCTAssertNil(late)
        XCTAssertEqual(held.markers, after.markers)
        let current = try XCTUnwrap(held.begin(mission, record: record, access: live))
        let copy = await held.resume(current, post: post(), access: live)
        XCTAssertEqual(copy?.draft.comment, after.comment)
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

    func testScopedReadRequiresExactSessionOriginAndHostBytes() throws {
        let origin = FieldSubject(kind: .session, id: "café", host: "dêsk", project: "books")
        let source = try XCTUnwrap(FieldQuoteSource(post: post(), subject: origin))
        let selected = try XCTUnwrap(FieldQuoteSelection.make(post: post(), subject: origin,
            range: (body as NSString).range(of: "café"), comment: "", requestId: UUID(), source: source, revision: revision))
        var selection = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(selected)) as? [String: Any])
        func page() throws -> Data {
            try JSONSerialization.data(withJSONObject: ["items": [["selection": selection, "text": "café"]]])
        }
        XCTAssertEqual(try FieldQuotePage.read(page(), subject: origin, before: nil, fromThisSession: true).items.count, 1)
        let equivalentID = FieldSubject(kind: .session, id: "cafe\u{301}", host: origin.host, project: origin.project)
        let otherProject = FieldSubject(kind: .session, id: origin.id, host: origin.host, project: "maps")
        XCTAssertFalse(FieldForumReading(origin, mode: nil).matches(equivalentID, mode: nil))
        XCTAssertThrowsError(try FieldQuotePage.read(page(), subject: equivalentID, before: nil, fromThisSession: true))
        XCTAssertThrowsError(try FieldQuotePage.read(page(), subject: otherProject, before: nil, fromThisSession: true))
        let otherHost = FieldSubject(kind: .session, id: origin.id, host: "de\u{302}sk", project: origin.project)
        XCTAssertFalse(FieldQuoteAccess(host: "dêsk") { _, _ in Data() }.matches(otherHost))
        XCTAssertThrowsError(try FieldQuotePage.read(page(), subject: otherHost, before: nil, fromThisSession: true))
        var surface = try XCTUnwrap(selection["surface"] as? [String: Any])
        surface["field"] = ["kind": "mission", "id": origin.id]
        selection["surface"] = surface
        XCTAssertThrowsError(try FieldQuotePage.read(page(), subject: origin, before: nil, fromThisSession: true))
        surface.removeValue(forKey: "field")
        selection["surface"] = surface
        XCTAssertThrowsError(try FieldQuotePage.read(page(), subject: origin, before: nil, fromThisSession: true))
        XCTAssertEqual(try FieldQuotePage.read(page(), subject: origin, before: nil).items.count, 1)
    }

    private actor Calls {
        var operations = [FieldQuoteAccess.Operation]()
        var selection: FieldQuoteSelection?
        var scopedSession: String?
        var scopedBefore: Int64?
        var searches: [(Data, Int64?)] = []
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
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(request["host_id"] as? String, "desk")
                XCTAssertEqual(request["project"] as? String, "books")
                if let term = request["q"] as? String { searches.append((Data(term.utf8), request["before"] as? Int64)) }
                if let origin = request["origin_session_id"] as? String {
                    scopedSession = origin
                    scopedBefore = request["before"] as? Int64
                }
                guard let selection else { return Data(#"{"items":[]}"#.utf8) }
                let term = request["q"] as? String ?? ""
                // This host matches exact bytes. A canonically equivalent
                // term with a separate accent has no saved passage.
                if term.utf8.elementsEqual("cafe\u{301}".utf8) { return Data(#"{"items":[]}"#.utf8) }
                let older = request["before"] as? Int64
                let project = request["origin_session_id"] == nil && request["request_id"] == nil
                var item = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(selection)) as? [String: Any])
                if project {
                    let suffix = term.isEmpty ? "project passage" : "match"
                    item["comment"] = (older == nil ? "Recent " : "Earlier ") + suffix
                    if let older {
                        XCTAssertEqual(older, 9)
                        item["request_id"] = String(repeating: "e", count: 32)
                    }
                }
                let more = project && older == nil
                return try JSONSerialization.data(withJSONObject: ["items":[["text":"café", "selection":item]],
                                                                    "next_before":more ? 9 as Any : NSNull()])
            case .forget:
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:String])
                XCTAssertEqual(receipt["request_id"], selection?.requestId)
                selection = nil
                return Data(#"{"forgotten":true}"#.utf8)
            }
        }
    }

    // spec[verify field.browse.per-host]
    func testNativeSelectionSavedSearchAndRemovalThroughFieldControls() async throws {
        let calls = Calls()
        let access = FieldQuoteAccess(host: "desk", supportsOriginSession: true) { try await calls.run($0, $1) }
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
                    || (item.responds(to: NSSelectorFromString("accessibilityValue")) && (item.value(forKey: "accessibilityValue") as? String) == label)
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
        @Bindable var reading = FieldForumReading(subject, mode: nil)
        var opened: SavedForumQuote?
        let reader = NSHostingView(rootView: FieldSavedPassages(subject: subject, access: access, snapshot: snapshot,
                                                                fromSession: $reading.passagesFromSession, open: { opened = $0 }).frame(width: 550, height: 320).environment(\.accessibilityEnabled, true))
        window.contentView = reader
        reader.frame = rect
        func searchField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { searchField($0) }.first
        }
        func replaceSearch(_ term: String) throws {
            let field = try XCTUnwrap(searchField(reader))
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText(term, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
        try await wait("Mount the native search field") { searchField(reader) != nil }
        try replaceSearch("café")
        try await wait("A short list fills the viewport and keeps both matches") {
            element(reader, "Recent match") != nil && element(reader, "Earlier match") != nil
        }
        try replaceSearch("cafe\u{301}")
        try await wait("A new spelling clears both pages and starts at the beginning") {
            element(reader, "No saved passages match.") != nil && element(reader, "vapor.field.quote.open") == nil
        }
        let requests = await calls.searches
        XCTAssertEqual(requests.filter { $0.0 == Data("café".utf8) }.map(\.1), [nil, 9])
        XCTAssertEqual(requests.filter { $0.0 == Data("cafe\u{301}".utf8) }.map(\.1), [nil])
        try replaceSearch("")
        try await wait("Clearing the search restores both project passages") {
            element(reader, "Recent project passage") != nil && element(reader, "Earlier project passage") != nil
        }
        try await press(reader, "vapor.field.quote.fromSession")
        try await wait("The scoped read replaces both project pages") {
            element(reader, "vapor.field.quote.open") != nil && element(reader, "Recent project passage") == nil
                && element(reader, "Earlier project passage") == nil
        }
        try await press(reader, "vapor.field.quote.open")
        let scopedSession = await calls.scopedSession
        let scopedBefore = await calls.scopedBefore
        XCTAssertEqual(scopedSession, subject.id)
        XCTAssertNil(scopedBefore)
        XCTAssertTrue(reading.passagesFromSession)
        let found = try XCTUnwrap(opened)
        XCTAssertEqual(found.selection.threadId, "t")
        let context = NSHostingView(rootView: FieldPassageContext(subject: subject, post: post(), quote: found, access: access, fromThisSession: reading.passagesFromSession,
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

        let older = FieldQuoteAccess(host: access.host) { operation, payload in
            XCTAssertEqual(operation, .search)
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            XCTAssertNil(request["origin_session_id"])
            return Data(#"{"items":[]}"#.utf8)
        }
        let fallback = NSHostingView(rootView: FieldSavedPassages(subject: subject, access: older, snapshot: snapshot,
            fromSession: $reading.passagesFromSession, open: { _ in }).frame(width: 550, height: 320).environment(\.accessibilityEnabled, true))
        window.contentView = fallback
        try await wait("Preserve the selected scope when a capability disappears") {
            element(fallback, "Session filtering is unavailable on this host.") != nil
        }
        try await press(fallback, "vapor.field.quote.fromSession")
        try await wait("Explicitly return to project-wide search") { element(fallback, "No saved passages match.") != nil }
        XCTAssertNil(element(fallback, "vapor.field.quote.fromSession"))
    }
}
