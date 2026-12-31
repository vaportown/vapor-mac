// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if DEBUG
import Foundation
import os
import VaporMacCore
import XCTest
@testable import VaporUI

actor PinnedLibrary: NativeAppsServing {
    static let book = "0123456789abcdef0123456789abcdef"
    static let subject = FieldSubject(kind: .session, id: "seaside", host: "studio", project: "books")
    static func panel() throws -> ConversationPanel {
        let data = Data("""
        {"host_id":"studio","kind":"session","id":"seaside","revision":5,"focus":"books","tabs":[
        {"id":"forum","app":"forum","title":"Forum","pinned":true},
        {"id":"books","app":"custom","title":"Custom app","target":"\(book)","pinned":true},
        {"id":"later","app":"links","title":"Links","pinned":false}]}
        """.utf8)
        return try ConversationPanel.read(data, for: subject)
    }

    nonisolated let commands = OSAllocatedUnfairLock(initialState: [NativeAppsCommand]())
    private var revision: UInt64 = 17
    private var values: NativeAppValues?

    func perform(_ command: NativeAppsCommand, revision expected: UInt64?) throws -> NativeAppsSnapshot {
        commands.withLock { $0.append(command) }
        switch command {
        case .list:
            XCTAssertNil(expected)
        case .save(let app, nil, let record):
            guard app == Self.book, expected == revision else { throw URLError(.cannotWriteToFile) }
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
        let data = Data("""
        {"revision":\(revision),"apps":[\(unrelated),\(book)],"focus":"\(Self.book)"}
        """.utf8)
        return try JSONDecoder().decode(NativeAppsSnapshot.self, from: data)
    }

    func preview(_ url: URL, revision: UInt64) throws -> (NativeAppsSnapshot, String) {
        XCTFail("Opening a pinned app must not import a file")
        throw URLError(.unsupportedURL)
    }
}

@MainActor
final class PinnedAppTests: XCTestCase {
    // spec[verify app.native.local+3]
    func testOnlyThePinnedAppCanReceiveAnItem() async throws {
        let library = PinnedLibrary()
        let snapshot = try await library.perform(.list, revision: nil)
        let book = PinnedLibrary.book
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
        XCTAssertEqual(library.commands.withLock { $0.count }, 2)
    }
}
#endif
