// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class PanelAppProposalTests: XCTestCase {
    private let nonce = "0123456789abcdef0123456789abcdef"
    private let subject = FieldSubject(kind: .session, id: "task_a", host: "host_a", project: "not-on-the-wire")

    private func suggestion(_ target: String, title: String = "Reading", id: String = "reading",
                            subject: FieldSubject? = nil) throws -> PanelAppProposal? {
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "title": title, "target": target, "app": "custom"])
        return PanelAppProposal(subject: subject ?? self.subject,
                                tab: try JSONDecoder().decode(ConversationPanel.Tab.self, from: data))
    }

    // spec[verify app.panel.custom]
    func testOnlyTheExactReviewedShapeReachesThePrivateLibrary() throws {
        let prefix = "draft-v1.\(nonce)."
        let target = prefix + "cards.note-url-tag"
        let draft = try XCTUnwrap(suggestion(target))
        XCTAssertEqual(draft.layout, .cards)
        XCTAssertEqual(draft.fields, [.note, .url, .tag])
        let encoded = try JSONEncoder().encode(NativeAppsCommand.createFromTab(draft))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["action", "title", "tab_id", "subject", "target"])
        XCTAssertEqual(body["action"] as? String, "create_from_tab")
        XCTAssertEqual(body["subject"] as? [String: String], ["id": "task_a", "host_id": "host_a", "kind": "session"])
        XCTAssertEqual(body["tab_id"] as? String, "reading")
        XCTAssertEqual(body["title"] as? String, "Reading")
        XCTAssertEqual(body["target"] as? String, target)
        let mission = FieldSubject(kind: .mission, id: "task_a", host: "host_a", project: subject.project)
        let other = try XCTUnwrap(suggestion(target, subject: mission))
        XCTAssertNotEqual(draft, other)
        let raw = try JSONEncoder().encode(NativeAppsCommand.createFromTab(other))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(object["subject"] as? [String: String], ["id": "task_a", "host_id": "host_a", "kind": "mission"])
        for shape in ["list.note", "cards.note-url-date-tag-author", "tag.url-tag", "author.author", "date.note-date"] {
            XCTAssertNotNil(try suggestion(prefix + shape), shape)
        }
        for shape in ["list", "list.", "list.note-", "list.note-url-note", "list.tag-url", "list.unknown",
                      "list.note--url", "tag.author", "cards.url.sh", "author.note", "gallery.note", "date.tag"] {
            XCTAssertNil(try suggestion(prefix + shape), shape)
        }
        for value in [nonce, target.uppercased(), "draft-v1.0.list.note", target + "/", "draft-v2.\(nonce).list.note"] {
            XCTAssertNil(try suggestion(value))
        }
        for title in ["", " Leading", "Trailing\u{00a0}", "x\nx", "\u{007F}", "\u{0080}", "\u{061C}",
                      "\u{200B}", "\u{200F}", "\u{202E}", "\u{2067}", "\u{FEFF}", String(repeating: "a", count: 65)] {
            XCTAssertNil(try suggestion(target, title: title))
        }
        XCTAssertNotNil(try suggestion(target, title: String(repeating: "📝", count: 64)))
        XCTAssertNotEqual(try suggestion(target, title: "café"), try suggestion(target, title: "cafe\u{0301}"))
        XCTAssertNil(try suggestion(target, id: "tab:other"))
        XCTAssertNil(try suggestion(target, subject: FieldSubject(kind: .session, id: "task_a", host: "host_a", project: "*")))
    }

    // spec[verify app.panel.custom]
    func testOneReplacementPreservesOrderFocusAndPinWithoutSharingTheLibrary() throws {
        let target = "draft-v1.\(nonce).tag.note-tag"
        let draft = try XCTUnwrap(suggestion(target))
        let payload = """
        {"host_id":"host_a","kind":"session","id":"task_a","revision":5,"focus":"forum","tabs":[
          {"id":"forum","app":"forum","title":"Forum","pinned":true},
          {"id":"reading","app":"custom","title":"Reading","target":"\(target)","pinned":false},
          {"id":"later","app":"links","title":"Reading"}
        ]}
        """
        let panel = try ConversationPanel.read(Data(payload.utf8), for: subject)
        let installation = String(repeating: "a", count: 32)
        let record = """
        {"revision":8,"apps":[{"id":"\(installation)","mine":true,"items":[],"history":[],
        "view":{"id":"app-\(nonce)","format":"vapor-app-v1","version":1,"name":"Reading","itemLabel":"Item",
        "query":"items.list","layout":"tag","fields":["note","tag"]}}],"focus":"\(installation)"}
        """
        func replacement(_ reply: String) throws -> ConversationPanel? {
            panel.installing(draft, from: try JSONDecoder().decode(NativeAppsSnapshot.self, from: Data(reply.utf8)))
        }
        let edit = try XCTUnwrap(replacement(record))
        XCTAssertEqual(edit.focus, panel.focus)
        XCTAssertEqual(edit.revision, 5)
        XCTAssertEqual(edit.tabs.map(\.id), ["forum", "reading", "later"])
        XCTAssertEqual(edit.tabs[0], panel.tabs[0])
        XCTAssertEqual(edit.tabs[2], panel.tabs[2])
        XCTAssertEqual(edit.tabs[1].target, installation)
        XCTAssertEqual(edit.tabs[1].title, "Custom app")
        XCTAssertFalse(edit.tabs[1].isPinned)
        XCTAssertFalse(edit.confirms(edit))
        let bytes = try JSONEncoder().encode(edit)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        json["revision"] = 6
        let confirmed = try ConversationPanel.read(JSONSerialization.data(withJSONObject: json), for: subject)
        XCTAssertTrue(confirmed.confirms(edit))
        XCTAssertFalse(confirmed.confirms(panel))
        let wire = String(decoding: bytes, as: UTF8.self)
        for value in [nonce, "items.list", subject.project, "draft-v1", "app-", "fields"] {
            XCTAssertFalse(wire.contains(value))
        }
        for (key, substitute) in [(installation, "short"), ("true", "false"), ("Reading", "Other"),
                                  ("items.list", "another"), ("note", "url"), ("app-", "untrusted-")] {
            XCTAssertNil(try replacement(record.replacingOccurrences(of: key, with: substitute)))
        }
    }
}
