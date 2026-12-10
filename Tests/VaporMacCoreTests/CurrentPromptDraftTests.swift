// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

@MainActor
// The Linux XCTest discovery thunk can send this stateless case to its main-actor tests.
final class CurrentPromptDraftTests: XCTestCase, @unchecked Sendable {
    func testRelaunchKeepsMarkdownAndReferencesAndEarlierWipes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("draft.json")
        let writer = CurrentPromptDraft(file: file)
        let text = "  first sample\n\n"
        let image = ComposerAttachment(kind: .image, path: "/fixture/image.png", displayName: "image.png")
        writer.edit(text: text)
        writer.edit(text: "")
        writer.edit(text: "second")
        writer.edit(text: "")
        writer.edit(text: "third")
        writer.edit(attachments: [image])
        writer.flush()
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertEqual(reopened.body.text, "third")
        XCTAssertEqual(reopened.body.attachments, [image])
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, "second")
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, text)
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.attachments, [image])
        reopened.flush()
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
    }

    func testRepeatedBackspaceRecoversTheFullDraftAcrossAProcessRestart() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let first = CurrentPromptDraft(file: file)
        first.edit(text: "hello")
        first.edit(text: "hell")
        first.flush()
        let second = CurrentPromptDraft(file: file)
        for text in ["hel", "he", "h", ""] { second.edit(text: text) }
        second.flush()
        let third = CurrentPromptDraft(file: file)
        third.recoverClearedDraft()
        XCTAssertEqual(third.body.text, "hello")
        third.flush()
    }

    func testReturningToAPairingReusesTheEditorOwnedByPendingWork() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.test"))
        let a = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture-a")
        let b = RelayConnectionMode.cloudRelay(baseURL: url, token: "fixture-b")
        let scopes = ActiveDraftScopes()
        let pending = scopes.draft(for: a) { CurrentPromptDraft() }
        pending.edit(text: "first writing")
        let sent = pending.revision
        let other = scopes.draft(for: b) { CurrentPromptDraft() }
        XCTAssertTrue(other.body.isEmpty)
        let current = scopes.draft(for: a) { CurrentPromptDraft() }
        current.edit(text: "newer writing")
        XCTAssertFalse(pending.consume(revision: sent))
        XCTAssertEqual(pending.body.text, "newer writing")
    }

    func testLatestSmallDraftAndNewestFittingCheckpointSurviveAFullHistory() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 1024)
        // JSON escaping rather than the unescaped character count decides what fits.
        let padding = String(repeating: "\n", count: 200)
        for n in 1...4 {
            draft.edit(text: "\(n)" + padding)
            draft.edit(text: "")
        }
        draft.edit(text: "current")
        XCTAssertTrue(draft.flush())
        let next = CurrentPromptDraft(file: file, writeLimit: 1024)
        XCTAssertEqual(next.body.text, "current")
        next.recoverClearedDraft()
        XCTAssertEqual(next.body.text, "4" + padding)
        next.recoverClearedDraft()
        XCTAssertEqual(next.body.text, "3" + padding)
        next.flush()
    }

    func testOversizedCurrentDraftStaysEditableAndReportsTheFailure() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 1024)
        draft.edit(text: "saved")
        XCTAssertTrue(draft.flush())
        let large = String(repeating: "a", count: 1025)
        draft.edit(text: large)
        XCTAssertFalse(draft.flush())
        XCTAssertTrue(draft.storageUnavailable)
        XCTAssertEqual(draft.body.text, large)
        XCTAssertEqual(CurrentPromptDraft(file: file, writeLimit: 1024).body.text, "saved")
        draft.edit(text: "small")
        XCTAssertTrue(draft.flush())
        XCTAssertFalse(draft.storageUnavailable)
        XCTAssertEqual(CurrentPromptDraft(file: file, writeLimit: 1024).body.text, "small")
    }

    func testAnUnreadableDraftIsLeftInPlaceAndEditingStillWorks() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let unreadable = Data("old-format-fixture".utf8)
        try SessionMarksFile.writePrivately(unreadable, to: file)
        let draft = CurrentPromptDraft(file: file)
        XCTAssertTrue(draft.storageUnavailable)
        draft.edit(text: "fresh fixture")
        XCTAssertFalse(draft.flush())
        XCTAssertEqual(draft.body.text, "fresh fixture")
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
    }

    func testReplacingSelectedTextKeepsThePriorBodyAcrossRelaunch() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file)
        draft.edit(text: "Old body 🗺️")
        draft.checkpointBeforeReplacement()
        draft.edit(text: "Replacement")
        XCTAssertTrue(draft.flush())
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertEqual(reopened.body.text, "Replacement")
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, "Old body 🗺️")
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, "Replacement")
        reopened.flush()
    }

    func testUndoAfterSubmissionIsDeviceMemoryOnlyAndDoesNotReplaceOtherWriting() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file)
        draft.edit(text: "submitted")
        XCTAssertTrue(draft.consume(revision: draft.revision))
        XCTAssertTrue(draft.flush())
        XCTAssertFalse(CurrentPromptDraft(file: file).canRestoreSubmitted)
        draft.edit(text: "other writing")
        draft.restoreSubmittedDraft()
        XCTAssertEqual(draft.body.text, "submitted")
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body.text, "other writing")
        draft.flush()
    }

    func testLateSendCannotConsumeAnEditEvenWhenTheTextReturnsToItsOldValue() async {
        let draft = CurrentPromptDraft()
        draft.edit(text: "send this")
        let sent = draft.revision
        draft.edit(text: "newer edit")
        draft.edit(text: "send this")
        XCTAssertFalse(draft.consume(revision: sent))
        XCTAssertEqual(draft.body.text, "send this")
        XCTAssertTrue(draft.consume(revision: draft.revision))
        XCTAssertTrue(draft.body.isEmpty)
        XCTAssertFalse(draft.hasClearedDraft)
    }
}

#if canImport(CryptoKit)
extension CurrentPromptDraftTests {
    func testPairedDraftsOnlyReopenWithTheirOwnPairing() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let origin = try XCTUnwrap(URL(string: "https://example.test"))
        let first = RelayConnectionMode.cloudRelay(baseURL: origin, token: "test-pairing-a")
        let second = RelayConnectionMode.cloudRelay(baseURL: origin, token: "test-pairing-b")
        let draft = CurrentPromptDraft(paired: first, root: base)
        draft.edit(text: "local example text")
        draft.flush()
        XCTAssertEqual(CurrentPromptDraft(paired: first, root: base).body.text, "local example text")
        XCTAssertTrue(CurrentPromptDraft(paired: second, root: base).body.isEmpty)
    }
}
#endif
