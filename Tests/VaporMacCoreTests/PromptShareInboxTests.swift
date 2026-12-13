// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class PromptShareInboxTests: XCTestCase {
    func testStagesExactTextAndWebLinksUntilOnePairingClaimsThem() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = String(repeating: "1", count: 64), other = String(repeating: "a", count: 64)
        let inbox = PromptShareInbox(root: root)
        XCTAssertNil(try inbox.next(for: scope))
        let text = "  From Notes\n☕️ "
        let id = try inbox.stage(text, kind: .text)
        XCTAssertEqual(try PromptShareInbox(root: root).next(for: other), id)
        XCTAssertEqual(try inbox.read(id, for: other).body, text)
        XCTAssertThrowsError(try inbox.stage("file:///private/example.txt", kind: .link))
        XCTAssertThrowsError(try inbox.stage("https:missing-host", kind: .link))
        let oversized = String(decoding: Data(repeating: 0x78, count: PromptShareInbox.maxTextBytes + 1), as: UTF8.self)
        XCTAssertThrowsError(try inbox.stage(oversized, kind: .text))
        _ = try inbox.claim(id, for: scope)
        XCTAssertNil(try inbox.next(for: other))
        XCTAssertThrowsError(try inbox.read(id, for: other))
        let link = "https://example.test/post?a=one#title"
        let url = try inbox.stage(link, kind: .link)
        XCTAssertEqual(try inbox.next(for: scope), id)
        XCTAssertEqual(try inbox.next(for: other), url)
        XCTAssertEqual(try inbox.read(url, for: other).body, link)
        XCTAssertThrowsError(try inbox.next(for: "../other"))
        try inbox.finish(id, for: scope)
        XCTAssertEqual(try inbox.next(for: scope), url)
        try inbox.discard(url, for: scope)
        XCTAssertNil(try inbox.next(for: scope))
    }

    func testUnreadableAndInvalidStagingIsPreservedForExplicitDiscard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = PromptShareInbox(root: root), scope = String(repeating: "b", count: 64)
        let id = try inbox.stage("opaque text", kind: .text)
        let file = root.appendingPathComponent("pending/" + id.uuidString + ".json")
        try Data("partial".utf8).write(to: file)
        XCTAssertThrowsError(try inbox.read(id, for: scope))
        XCTAssertEqual(try inbox.next(for: scope), id)
        XCTAssertEqual(try Data(contentsOf: file), Data("partial".utf8))
        try inbox.discard(id, for: scope)
        XCTAssertNil(try inbox.next(for: scope))
    }
}

#if canImport(CryptoKit)
extension CurrentPromptDraftTests {
    func testDiscardConfirmationCannotFollowAReplacementShare() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://relay.test"))
        let draft = CurrentPromptDraft(paired: .cloudRelay(baseURL: url, token: "fixture-one"), root: root)
        let inbox = PromptShareInbox(root: root.appendingPathComponent("shares"))
        let scope = try XCTUnwrap(draft.shareDestination)
        let original = try inbox.stage("From Notes", kind: .text)
        let confirmed = try XCTUnwrap(PromptShareTransfer.next(in: inbox, draft: draft))
        XCTAssertEqual(confirmed, original)

        // A Shortcut takes priority when the app returns to the foreground.
        try inbox.stageContext("From Shortcuts", for: scope)
        let replacement = try XCTUnwrap(PromptShareTransfer.next(in: inbox, draft: draft))
        XCTAssertNotEqual(replacement, confirmed)
        try PromptShareTransfer.discard(confirmed, from: inbox, draft: draft)
        XCTAssertEqual(try inbox.next(for: scope), replacement)
        XCTAssertEqual(try inbox.read(original, for: scope).body, "From Notes")

        try PromptShareTransfer.discard(replacement, from: inbox, draft: draft)
        XCTAssertEqual(try inbox.next(for: scope), original)
        let claimed = try inbox.claim(original, for: scope)
        XCTAssertTrue(draft.appendSharedText(claimed.body, id: original))
        try PromptShareTransfer.discard(original, from: inbox, draft: draft)
        XCTAssertTrue(try inbox.isClaimed(original, for: scope))
    }

    func testShareReplayAcrossEveryDurableStepPreservesEditsAndAccountCustody() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://relay.test"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture-one")
        let otherMode = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture-two")
        let inbox = PromptShareInbox(root: root.appendingPathComponent("shares"))
        func open() -> CurrentPromptDraft { CurrentPromptDraft(paired: mode, root: root) }
        let draft = open(), other = CurrentPromptDraft(paired: otherMode, root: root)
        let scope = try XCTUnwrap(draft.shareDestination)
        XCTAssertNotEqual(scope, other.shareDestination)
        let attachment = ComposerAttachment(kind: .file, path: "/fixture/document.txt", displayName: "document.txt")
        draft.edit(text: "original")
        draft.edit(attachments: [attachment])
        XCTAssertTrue(draft.flush())
        let id = try inbox.stage("shared text", kind: .text)
        XCTAssertEqual(try PromptShareTransfer.next(in: inbox, draft: open()), id)
        let claimed = try inbox.claim(id, for: scope)
        XCTAssertNil(try PromptShareTransfer.next(in: inbox, draft: other))
        XCTAssertEqual(try PromptShareTransfer.next(in: inbox, draft: open()), id)
        let appended = open()
        XCTAssertTrue(appended.appendSharedText(claimed.body, id: id))
        XCTAssertEqual(appended.body.text, "original\n\nshared text")
        XCTAssertEqual(appended.body.attachments, [attachment])
        appended.edit(text: appended.body.text + "\nmy newer edit")
        XCTAssertTrue(appended.flush())
        let replay = open()
        XCTAssertEqual(try PromptShareTransfer.next(in: inbox, draft: replay), id)
        XCTAssertTrue(replay.appendSharedText(claimed.body, id: id))
        XCTAssertEqual(replay.body.text, "original\n\nshared text\nmy newer edit")
        try inbox.finish(id, for: scope)
        let afterRemoval = open()
        XCTAssertEqual(afterRemoval.appliedShareID, id)
        XCTAssertNil(try PromptShareTransfer.next(in: inbox, draft: afterRemoval))
        XCTAssertNil(afterRemoval.appliedShareID)
        XCTAssertTrue(afterRemoval.flush())
        let next = try inbox.stage("https://example.test/", kind: .link)
        try PromptShareTransfer.append(next, from: inbox, to: afterRemoval)
        XCTAssertTrue(afterRemoval.flush())
        XCTAssertEqual(open().body.text, "original\n\nshared text\nmy newer edit\n\nhttps://example.test/")
        afterRemoval.recoverClearedDraft()
        XCTAssertEqual(afterRemoval.body.text, "original\n\nshared text\nmy newer edit")
        XCTAssertEqual(afterRemoval.body.attachments, [attachment])
    }

    func testFailedDraftWriteKeepsTheShareAndNewerEditsForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://relay.test"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture")
        let base = root.appendingPathComponent("drafts")
        let draft = CurrentPromptDraft(paired: mode, root: base)
        let inbox = PromptShareInbox(root: root.appendingPathComponent("shares"))
        let id = try inbox.stage("from share", kind: .text)
        try Data([1]).write(to: base) // A regular file occupying the draft directory simulates an unavailable volume.
        XCTAssertThrowsError(try PromptShareTransfer.append(id, from: inbox, to: draft))
        XCTAssertEqual(try PromptShareTransfer.next(in: inbox, draft: draft), id)
        draft.edit(text: "from share and later typing")
        try FileManager.default.removeItem(at: base)
        try PromptShareTransfer.append(id, from: inbox, to: draft)
        XCTAssertTrue(draft.flush())
        XCTAssertEqual(CurrentPromptDraft(paired: mode, root: base).body.text, "from share and later typing")
        XCTAssertNil(try inbox.next(for: XCTUnwrap(draft.shareDestination)))
    }
}
#endif
