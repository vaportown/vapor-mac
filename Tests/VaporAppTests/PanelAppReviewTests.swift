// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation
import os
import VaporMacCore
import XCTest
@testable import VaporUI

/// Deterministic responses at the private library boundary. The Rust
/// receipt, duplicate and deletion checks also run against a real store.
actor SuggestedLibrary: NativeAppsServing {
    static let book = "0123456789abcdef0123456789abcdef"
    static let design = "draft-v1.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.cards.note-url-tag"
    static let subject = FieldSubject(kind: .session, id: "seaside", host: "studio", project: "books")
    static func panel(_ revision: Int = 5, title: String = "Reading list") throws -> ConversationPanel {
        let data = Data("""
        {"host_id":"studio","kind":"session","id":"seaside","revision":\(revision),"focus":"books","tabs":[
        {"id":"forum","app":"forum","title":"Forum","pinned":true},
        {"id":"books","app":"custom","title":"\(title)","target":"\(design)","pinned":true},
        {"id":"later","app":"links","title":"Links","pinned":false}]}
        """.utf8)
        return try ConversationPanel.read(data, for: subject)
    }

    static func confirm(_ change: ConversationPanel) throws -> ConversationPanel {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(change)) as? [String: Any])
        object["revision"] = change.revision + 1
        return try ConversationPanel.read(JSONSerialization.data(withJSONObject: object), for: subject)
    }

    nonisolated let commands = OSAllocatedUnfairLock(initialState: [NativeAppsCommand]())
    private var stored = false
    private var revision: UInt64 = 17
    private var values: NativeAppValues?
    private var replaceOnNextRead = false
    private let interrupt: (@Sendable () -> Void)?

    init(interrupt: (@Sendable () -> Void)? = nil) { self.interrupt = interrupt }
    func changeLibrary() { revision += 1 }
    func replaceAfterCreation() { replaceOnNextRead = true }

    func perform(_ command: NativeAppsCommand, revision expected: UInt64?) throws -> NativeAppsSnapshot {
        commands.withLock { $0.append(command) }
        switch command {
        case .list:
            XCTAssertNil(expected)
            if stored && replaceOnNextRead {
                revision += 1
                stored = false
                replaceOnNextRead = false
            }
        case .createFromTab(let draft):
            guard expected == revision, draft.subject == Self.subject, draft.title == "Reading list",
                  draft.target == Self.design, draft.tabID == "books" else { throw URLError(.cannotWriteToFile) }
            if !stored { revision += 1 }
            stored = true
            interrupt?()
        case .save(let app, nil, let record):
            guard app == Self.book, stored, expected == revision else { throw URLError(.cannotWriteToFile) }
            revision += 1
            values = record
        default:
            XCTFail("The panel sent an unrelated command")
            throw URLError(.unsupportedURL)
        }
        let items = try values.map { values -> String in
            let text = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
            return #"[{"id":"one","values":\#(text),"favorite":false}]"#
        } ?? "[]"
        let book = """
        {"id":"\(Self.book)","mine":true,"items":\(items),"history":[],
         "view":{"id":"app-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","format":"vapor-app-v1","version":1,
                 "name":"Reading list","itemLabel":"Item","query":"items.list","layout":"cards","fields":["note","url","tag"]}}
        """
        let unrelated = book.replacingOccurrences(of: Self.book, with: "unrelated")
        let apps = stored ? [unrelated, book] : [unrelated]
        let data = Data("""
        {"revision":\(revision),"apps":[\(apps.joined(separator: ","))],"focus":"\(Self.book)"}
        """.utf8)
        return try JSONDecoder().decode(NativeAppsSnapshot.self, from: data)
    }

    func preview(_ url: URL, revision: UInt64) throws -> (NativeAppsSnapshot, String) {
        XCTFail("A suggested app cannot import a file")
        throw URLError(.unsupportedURL)
    }
}

@MainActor
final class PanelAppReviewTests: XCTestCase {
    private func design(_ panel: ConversationPanel) throws -> PanelAppProposal {
        try XCTUnwrap(PanelAppProposal(subject: SuggestedLibrary.subject, tab: panel.tabs[1]))
    }

    // spec[verify app.panel.custom]
    func testDeclineStaleTabAndLostAccessCannotCreateOrPin() async throws {
        let state = PanelAppReview()
        let panel = try SuggestedLibrary.panel()
        let draft = try design(panel)
        let library = SuggestedLibrary()
        var writes = 0
        func accept(_ fresh: ConversationPanel) async -> ConversationPanel? {
            await state.accept(client: library, current: { true }, read: { fresh }) { edit in
                writes += 1
                return try SuggestedLibrary.confirm(edit)
            }
        }
        let changed = try SuggestedLibrary.panel(6, title: "Other list")
        await state.review(draft, panel: panel, client: library, current: { false })
        await state.review(draft, panel: changed, client: library, current: { true })
        XCTAssertEqual(library.commands.withLock { $0 }, [])
        await state.review(draft, panel: panel, client: library, current: { true })
        XCTAssertEqual(state.phase, .ready(draft, panel, 17))
        state.cancel()
        let cancelled = await accept(panel)
        XCTAssertNil(cancelled)
        for fresh in [changed, try SuggestedLibrary.panel(6), try SuggestedLibrary.panel(title: "Other list")] {
            await state.review(draft, panel: panel, client: library, current: { true })
            let result = await accept(fresh)
            XCTAssertNil(result)
        }
        XCTAssertEqual(library.commands.withLock { $0 }, [.list, .list, .list, .list])
        await state.review(draft, panel: panel, client: library, current: { true })
        await library.changeLibrary()
        let stale = await accept(panel)
        XCTAssertNil(stale)
        XCTAssertEqual(state.phase, .failed)
        await library.replaceAfterCreation()
        await state.review(draft, panel: panel, client: library, current: { true })
        let vanished = await accept(panel)
        XCTAssertNil(vanished)
        XCTAssertEqual(state.phase, .failed)
        let active = OSAllocatedUnfairLock(initialState: true)
        let other = SuggestedLibrary { active.withLock { $0 = false } }
        await state.review(draft, panel: panel, client: other, current: { true })
        let late = await state.accept(client: other, current: { active.withLock { $0 } }, read: { panel }) { edit in
            writes += 1
            return edit
        }
        XCTAssertNil(late)
        XCTAssertEqual(writes, 0)
    }

    // spec[verify app.panel.custom] spec[verify app.native.local+3]
    func testRetryUsesOneInstallationAndOnlyThePinnedAppCanReceiveAnItem() async throws {
        let panel = try SuggestedLibrary.panel()
        let draft = try design(panel)
        let state = PanelAppReview()
        let library = SuggestedLibrary()
        var attempts = [ConversationPanel]()
        for trial in 0...1 {
            await state.review(draft, panel: panel, client: library, current: { true })
            let result = await state.accept(client: library, current: { true }, read: { panel }) { change in
                attempts.append(change)
                if trial == 0 { throw URLError(.timedOut) }
                return try SuggestedLibrary.confirm(change)
            }
            if trial == 0 {
                XCTAssertNil(result)
                XCTAssertEqual(state.phase, .saved)
            } else {
                XCTAssertTrue(try XCTUnwrap(result).confirms(attempts[0]))
                XCTAssertEqual(state.phase, .complete)
            }
        }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first, attempts.last)
        let snapshot = try await library.perform(.list, revision: nil)
        let book = SuggestedLibrary.book
        let model = try XCTUnwrap(NativeAppsModel(pin: book, snapshot: snapshot, client: library))
        XCTAssertEqual(model.snapshot?.apps.map(\.id), [book])
        model.editItem()
        model.values.title = "Read by Friday"
        await model.apply(.save(app: "unrelated", id: nil, values: model.values))
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.page, .item)
        await model.apply(.save(app: book, id: nil, values: model.values))
        XCTAssertEqual(model.page, .app)
        XCTAssertEqual(model.app?.items.first?.values.title, "Read by Friday")
        XCTAssertEqual(model.snapshot?.apps.map(\.id), [book])
        XCTAssertEqual(library.commands.withLock { $0.count }, 8)
    }
}
#endif
