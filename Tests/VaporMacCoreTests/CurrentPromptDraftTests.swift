// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import XCTest
@testable import VaporMacCore

@MainActor
// The Linux XCTest discovery thunk can send this stateless case to its main-actor tests.
final class CurrentPromptDraftTests: XCTestCase, @unchecked Sendable {
    // spec[verify compose.draft.recover] spec[verify compose.send.observed-revision]
    func testAChangedSessionsFilterCannotRedirectTheDraft() async throws {
        let draft = CurrentPromptDraft()
        draft.prepareDestination(host: "A")
        draft.edit(text: "Keep this prompt")
        draft.setDestination(host: "A", project: "Flight")
        let visit = draft.revision
        // A push for another Mac closed the sheet. Reopening should reuse this document.
        draft.prepareDestination(host: "B")
        XCTAssertEqual(draft.body.destination?.host, "A")
        XCTAssertEqual(draft.body.destination?.project, "Flight")
        XCTAssertEqual(draft.revision, visit)
        draft.setDestination(host: nil, project: nil)
        draft.prepareDestination(host: "B")
        XCTAssertNotNil(draft.body.destination, "Auto is a choice.")
        XCTAssertNil(draft.body.destination?.host)
        XCTAssertFalse(draft.consume(revision: visit))
        draft.setDestination(host: "B", project: "Next")
        XCTAssertEqual(draft.body.text, "Keep this prompt")
        draft.edit(text: "")
        draft.prepareDestination(host: "A")
        XCTAssertEqual(draft.body.destination?.host, "A")
        XCTAssertNil(draft.body.destination?.project)
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body.destination?.host, "B")
        XCTAssertEqual(draft.body.destination?.project, "Next")
        XCTAssertTrue(draft.consume(revision: draft.revision))
        XCTAssertNil(draft.body.destination)
        draft.prepareDestination(host: "C")
        XCTAssertEqual(draft.body.destination?.host, "C")
        XCTAssertNil(draft.body.destination?.project)
    }

    func testAPrunedHistoryReceiptCannotReplaceTheChoiceOnABlankDraft() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 100)
        draft.prepareDestination(host: "A")
        XCTAssertTrue(draft.flush())
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        for text in ["First", "Second"] {
            draft.edit(text: text)
            draft.edit(text: "")
        }
        // The older save prunes First and completes while the new target has no writing.
        draft.setDestination(host: "B", project: "Next")
        XCTAssertTrue(draft.flush())
        XCTAssertEqual(draft.body.destination?.host, "B")
        XCTAssertEqual(draft.body.destination?.project, "Next")
        draft.setDestination(host: "C", project: nil)
        XCTAssertTrue(draft.flush())
        XCTAssertEqual(draft.body.destination?.host, "C")
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body.text, "Second")
        XCTAssertFalse(draft.hasClearedDraft)
        XCTAssertEqual(draft.body.destination?.host, "A")
    }

    func testADraftWithoutADestinationRequiresAChoiceBeforeSending() async throws {
        let data = Data(#"{"text":"Saved writing","attachments":[]}"#.utf8)
        let body = try JSONDecoder().decode(PromptDraftBody.self, from: data)
        XCTAssertNil(body.destination)
        let draft = CurrentPromptDraft()
        draft.edit(text: body.text)
        draft.prepareDestination(host: "B")
        XCTAssertNil(draft.body.destination)
        draft.setDestination(host: "é", project: "café")
        let first = draft.revision
        draft.setDestination(host: "e\u{301}", project: "cafe\u{301}")
        XCTAssertNotEqual(draft.revision, first)
        let chosen = try XCTUnwrap(draft.body.destination)
        XCTAssertTrue(SessionIdentity.same(chosen.host, "e\u{301}"))
        XCTAssertTrue(SessionIdentity.same(chosen.project, "cafe\u{301}"))
    }

    #if canImport(CryptoKit)
    // spec[verify compose.draft.recover] spec[verify compose.send.observed-revision]
    func testPairedDraftNeedsConfirmationEvenIfTheAppQuitsBeforeTheReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = try XCTUnwrap(URL(string: "https://example.test"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: origin, token: "fixture")
        func open() -> CurrentPromptDraft { CurrentPromptDraft(paired: mode, root: root) }
        let draft = open()
        draft.setDestination(host: "studio", project: "Flight")
        draft.edit(text: "Sample")
        draft.edit(capture: try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("attachment".utf8))))
        let sent = draft.revision
        XCTAssertTrue(draft.prepareLaunch(revision: sent, confirmedRepeat: false))
        XCTAssertEqual(draft.revision, sent)

        // No background notification, flush, or reply between dispatch and reopening.
        let restored = open()
        restored.prepareDestination(host: "laptop")
        XCTAssertEqual(restored.body, draft.body)
        XCTAssertTrue(restored.launchUnconfirmed)
        XCTAssertFalse(restored.prepareLaunch(revision: restored.revision, confirmedRepeat: false))
        let other = CurrentPromptDraft(paired: .cloudRelay(baseURL: origin, token: "other"), root: root)
        XCTAssertTrue(other.body.isEmpty)
        XCTAssertFalse(other.launchUnconfirmed)
        XCTAssertTrue(restored.prepareLaunch(revision: restored.revision, confirmedRepeat: true))
        XCTAssertTrue(restored.consume(revision: restored.revision))
        XCTAssertTrue(restored.flush())
        XCTAssertFalse(open().launchUnconfirmed)
        XCTAssertTrue(open().body.isEmpty)
    }

    // spec[verify compose.send.observed-revision]
    func testFinishingAnInterruptedShareKeepsTheLaunchWarning() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture")
        let draft = CurrentPromptDraft(paired: mode, root: root)
        draft.prepareDestination(host: nil)
        let item = UUID()
        XCTAssertTrue(draft.appendSharedText("Sample", id: item))
        XCTAssertTrue(draft.prepareLaunch(revision: draft.revision, confirmedRepeat: false))
        let restored = CurrentPromptDraft(paired: mode, root: root)
        XCTAssertTrue(restored.appendSharedText("Sample", id: item))
        restored.acknowledgeSharedText(id: item)
        XCTAssertTrue(restored.flush())
        XCTAssertEqual(restored.body.text, "Sample")
        XCTAssertTrue(CurrentPromptDraft(paired: mode, root: root).launchUnconfirmed)
    }

    // spec[verify compose.send.observed-revision]
    func testRejectedLaunchAndNewEditsDoNotRequireConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture")
        let draft = CurrentPromptDraft(paired: mode, root: root)
        draft.prepareDestination(host: nil)
        draft.edit(text: "Sample")
        let first = draft.revision
        XCTAssertTrue(draft.prepareLaunch(revision: first, confirmedRepeat: false))
        draft.rejectLaunch(revision: first)
        XCTAssertFalse(CurrentPromptDraft(paired: mode, root: root).launchUnconfirmed)
        XCTAssertTrue(draft.prepareLaunch(revision: first, confirmedRepeat: false))
        draft.edit(text: "Edited")
        draft.edit(text: "Sample")
        XCTAssertFalse(draft.launchUnconfirmed)
        XCTAssertFalse(draft.prepareLaunch(revision: first, confirmedRepeat: false))
        XCTAssertTrue(draft.prepareLaunch(revision: draft.revision, confirmedRepeat: false))
        draft.rejectLaunch(revision: first)
        XCTAssertTrue(draft.launchUnconfirmed)
        draft.setDestination(host: "studio", project: nil)
        XCTAssertTrue(draft.flush())
        XCTAssertFalse(CurrentPromptDraft(paired: mode, root: root).launchUnconfirmed)
        try FileManager.default.removeItem(at: root)
        try Data().write(to: root)
        XCTAssertFalse(draft.prepareLaunch(revision: draft.revision, confirmedRepeat: false))
        XCTAssertTrue(draft.storageUnavailable)
        XCTAssertTrue(draft.canRetrySave)
        XCTAssertFalse(draft.launchUnconfirmed)
        XCTAssertEqual(draft.body.text, "Sample")
    }

    func testAChosenDestinationReopensWithThePairedDraftAndSharedItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let mode = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.test")!, token: "fixture")
        let draft = CurrentPromptDraft(paired: mode, root: root)
        draft.prepareDestination(host: "A")
        draft.setDestination(host: "A", project: "Flight")
        let inbox = PromptShareInbox(root: root.appendingPathComponent("shares"))
        let id = try inbox.stage("Shared writing", kind: .text)
        try PromptShareTransfer.append(id, from: inbox, to: draft)
        let capture = try XCTUnwrap(ReviewedCapture(kind: .text, data: Data("attachment".utf8)))
        draft.edit(capture: capture)
        XCTAssertTrue(draft.flush())
        let returned = CurrentPromptDraft(paired: mode, root: root)
        returned.prepareDestination(host: "B")
        XCTAssertEqual(returned.body.destination?.host, "A")
        XCTAssertEqual(returned.body.destination?.project, "Flight")
        XCTAssertEqual(returned.body.text, "Shared writing")
        XCTAssertEqual(returned.body.capture, capture)
        XCTAssertEqual(returned.shareDestination, draft.shareDestination)
    }
    #endif

    // spec[verify writing.send.draft-only]
    func testReplacingADocumentRejectsPendingInputAndKeepsTheOriginalDraft() async {
        let draft = CurrentPromptDraft()
        draft.edit(text: "Previous")
        draft.edit(attachments: [ComposerAttachment(kind: .file, path: "/tmp/previous.txt")])
        let previous = draft.body, initial = draft.editorState
        let editor = UUID(), take = UUID()
        draft.compositionChanged(editor, active: true)
        XCTAssertFalse(draft.replaceDocument(text: "Different"))
        draft.compositionChanged(editor, active: false)
        draft.beginSpeech(take, at: nil)
        XCTAssertFalse(draft.replaceDocument(text: "Different"))
        draft.endSpeech(take)
        XCTAssertEqual(draft.body, previous)
        XCTAssertEqual(draft.editorState.documentID, initial.documentID)
        XCTAssertTrue(draft.replaceDocument(text: "Different"))
        XCTAssertNotEqual(draft.editorState.documentID, initial.documentID)
        XCTAssertFalse(draft.restoreEditorState(initial, replacing: draft.editorState))
        XCTAssertTrue(draft.body.attachments.isEmpty)
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body, previous)
    }

    func testRecentPromptsNeverReplacesAnUncommittedWord() async {
        for sent in [false, true] {
            let draft = CurrentPromptDraft()
            draft.edit(text: "A previous prompt")
            if sent {
                XCTAssertTrue(draft.consume(revision: draft.revision))
            } else {
                draft.edit(text: "")
            }
            draft.edit(text: "Keep writing")
            let editor = UUID(), before = draft.revision
            draft.compositionChanged(editor, active: true)
            if sent { draft.restoreSubmittedDraft() } else { draft.recoverClearedDraft() }
            XCTAssertEqual(draft.body.text, "Keep writing")
            XCTAssertEqual(draft.revision, before)
            draft.compositionChanged(editor, active: false)
            if sent { draft.restoreSubmittedDraft() } else { draft.recoverClearedDraft() }
            XCTAssertEqual(draft.body.text, "A previous prompt")
            draft.recoverClearedDraft()
            XCTAssertEqual(draft.body.text, "Keep writing")
        }
    }
}

@MainActor
final class CurrentPromptDraftHistoryTests: XCTestCase, @unchecked Sendable {
    // spec[verify compose.undo.programmatic]
    func testGroupedUndoCanReachBackIntoBothUnchangedEdges() async throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "😁a京", dictation: UUID())
        let original = draft.editorState
        var history: [CurrentPromptDraft.EditorState.NativeEdit] = []
        // Both ends return to the same text. Intermediate steps change a
        // low surrogate and the final letter on either side of the edit.
        for text in ["😁b京", "😃b京", "😃b海", "😁b海", "😁b京", "😁c京"] {
            let previous = draft.editorState
            draft.edit(text: text)
            history.append(try XCTUnwrap(previous.nativeEdit(to: draft.editorState, replacing: nil)))
        }
        let edited = draft.editorState
        let undo = try XCTUnwrap(edited.replay(history, undoing: true, to: original.text))
        XCTAssertEqual(undo.count, history.count)
        XCTAssertEqual(undo.state, original)
        let redo = try XCTUnwrap(undo.state.replay(history.reversed(), undoing: false, to: edited.text))
        XCTAssertEqual(redo.state, edited)
        XCTAssertEqual(redo.count, history.count)
        XCTAssertEqual(edited.replay(history, undoing: true, to: "😁b京")?.count, 1)
        XCTAssertNil(edited.replay(history, undoing: true, to: "�a京"))
        XCTAssertNil(CurrentPromptDraft().editorState.replay(history, undoing: true, to: original.text))
    }

    func testBrowsingIsReadOnlyAndUsingThePreviewKeepsTheCurrentWriting() async throws {
        for kind in CurrentPromptDraft.Previous.allCases {
            let draft = CurrentPromptDraft()
            let file = ComposerAttachment(kind: .image, path: "/fixture/photo.png", displayName: "photo.png")
            draft.edit(text: "  next\n\n")
            draft.edit(attachments: [file])
            if kind == .unsent {
                draft.checkpointBeforeReplacement()
                draft.edit(attachments: [])
            } else {
                XCTAssertTrue(draft.consume(revision: draft.revision))
            }
            draft.edit(text: "continue 👋")
            let before = draft.revision
            let preview = try XCTUnwrap(draft.previous(kind))
            XCTAssertEqual(draft.revision, before)
            XCTAssertEqual(draft.body.text, "continue 👋")
            XCTAssertFalse(CurrentPromptDraft().use(preview))
            XCTAssertTrue(draft.use(preview))
            XCTAssertEqual(draft.body.text, "  next\n\n")
            XCTAssertEqual(draft.body.attachments, [file])
            XCTAssertEqual(draft.previous(.unsent)?.body.text, "continue 👋")
            XCTAssertFalse(draft.use(preview))
            XCTAssertFalse(draft.consume(revision: before))
        }
    }

    func testClearingEquivalentSpellingsKeepsTheLastBytesAndFileReference() async throws {
        let draft = CurrentPromptDraft()
        let typed = ["é", "e\u{301}"]
        for text in typed {
            draft.edit(text: text)
            draft.edit(text: "")
            let preview = try XCTUnwrap(draft.previous(.unsent))
            XCTAssertEqual(Array(preview.body.text.utf8), Array(text.utf8))
        }
        for name in typed {
            let path = "/fixture/" + name
            draft.edit(attachments: [ComposerAttachment(id: "file", kind: .file, path: path)])
            draft.edit(attachments: [])
            let preview = try XCTUnwrap(draft.previous(.unsent))
            let actual = try XCTUnwrap(preview.body.attachments.first)
            XCTAssertEqual(Array(actual.path.utf8), Array(path.utf8))
        }
    }

    // spec[verify compose.draft.recover]
    func testLastSubmissionIsHiddenOnlyWhileTheWholeDraftMatches() async throws {
        let draft = CurrentPromptDraft()
        let file = ComposerAttachment(id: "file", kind: .file, path: "/fixture/é")
        draft.edit(text: "é")
        draft.edit(attachments: [file])
        draft.setDestination(host: "studio", project: "demo")
        let original = draft.body
        XCTAssertTrue(draft.consume(revision: draft.revision))
        XCTAssertTrue(draft.replaceDocument(text: "é", attachments: [file]))
        XCTAssertEqual(draft.previous(.submitted)?.body, original)
        draft.setDestination(host: "studio", project: "demo")
        XCTAssertNil(draft.previous(.submitted))
        draft.edit(attachments: [ComposerAttachment(id: "file", kind: .file, path: "/fixture/e\u{301}")])
        XCTAssertEqual(draft.previous(.submitted)?.body, original)
        draft.edit(attachments: [file])
        draft.edit(text: "e\u{301}")
        let copy = try XCTUnwrap(draft.previous(.submitted))
        XCTAssertTrue(draft.use(copy))
        XCTAssertEqual(draft.body, original)
    }

    func testHistoryRejectsAChangedPreviewEvenIfTheUnicodeLooksIdentical() async throws {
        let draft = CurrentPromptDraft()
        draft.edit(text: "é")
        XCTAssertTrue(draft.consume(revision: draft.revision))
        let preview = try XCTUnwrap(draft.previous(.submitted))
        draft.edit(text: "e\u{301}")
        XCTAssertTrue(draft.consume(revision: draft.revision))
        draft.edit(text: "work in progress")
        XCTAssertFalse(draft.use(preview))
        XCTAssertEqual(draft.body.text, "work in progress")
    }
}

@MainActor
final class CurrentPromptDraftStorageTests: XCTestCase, @unchecked Sendable {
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

    // spec[verify compose.draft.recover]
    func testClearingAfterAReplacementRecoversTheNewWritingFirst() async throws {
        func check(_ old: String, _ next: String, replacing range: NSRange?, expected: String,
                   checkpoint: Bool = false) throws {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let first = CurrentPromptDraft(file: file)
            first.edit(text: old)
            if checkpoint { first.checkpointBeforeReplacement() }
            first.edit(text: next, replacing: range)
            let shorter = String(next.dropLast())
            first.edit(text: shorter, replacing: NSRange(shorter.utf16.count..<next.utf16.count))
            XCTAssertTrue(first.flush())

            let second = CurrentPromptDraft(file: file)
            XCTAssertEqual(second.body.text, shorter)
            second.edit(text: "", replacing: NSRange(0..<shorter.utf16.count))
            XCTAssertTrue(second.flush())

            let third = CurrentPromptDraft(file: file)
            let preview = try XCTUnwrap(third.previous(.unsent))
            XCTAssertEqual(Array(preview.body.text.utf8), Array(expected.utf8), old)
            third.recoverClearedDraft()
            XCTAssertEqual(third.body.text, expected, old)
            XCTAssertTrue(third.flush())
        }
        // The same visible prefix follows either a paste or a deletion.
        try check("notebook", "note", replacing: NSRange(0..<8), expected: "note", checkpoint: true)
        try check("notebook", "note", replacing: NSRange(4..<8), expected: "notebook")
        try check("Review tomorrow", "Review Q", replacing: NSRange(7..<15), expected: "Review Q")
        try check("A🦀", "Aé", replacing: NSRange(1..<3), expected: "Aé")
        // The trim action checkpoints the source without an editor selection.
        try check("trim   ", "trim", replacing: nil, expected: "trim", checkpoint: true)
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

    // spec[verify compose.draft.recover] spec[verify compose.send.observed-revision]
    func testRepeatedSavesKeepTheFlatArchiveAndRefreshHistoryAtTheSameCount() async throws {
        struct Archive: Decodable {
            let body: PromptDraftBody
            let cleared: [PromptDraftBody]
            let launchUnconfirmed: Bool?
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file)
        func disk() throws -> Archive {
            XCTAssertTrue(draft.flush())
            return try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file))
        }
        let first = "café\n" + String(repeating: #"{"cleared":[]}"#, count: 4_000)
        let second = "cafe\u{301}\n" + String(repeating: #"{"cleared":[]}"#, count: 4_000)
        // These canonically equivalent drafts must round-trip byte for byte.
        let firstBytes = Data(first.utf8)
        let secondBytes = Data(second.utf8)
        XCTAssertNotEqual(firstBytes, secondBytes)
        draft.edit(text: first)
        draft.edit(text: "")
        XCTAssertEqual(try disk().cleared.count, 1)
        draft.edit(text: "New writing")
        draft.setDestination(host: "fixture", project: "notes")
        XCTAssertTrue(draft.prepareLaunch(revision: draft.revision, confirmedRepeat: false))
        let sending = try disk()
        XCTAssertEqual(sending.body, draft.body)
        XCTAssertEqual(sending.launchUnconfirmed, true)
        XCTAssertEqual(Data(try XCTUnwrap(sending.cleared.first).text.utf8), firstBytes)
        draft.rejectLaunch(revision: draft.revision)
        XCTAssertNil(try disk().launchUnconfirmed)
        draft.recoverClearedDraft()
        XCTAssertEqual(Data(draft.body.text.utf8), firstBytes)
        // The displaced text takes the same index formerly occupied by first.
        draft.edit(text: second)
        draft.edit(text: "Still editing")
        XCTAssertEqual(try disk().cleared.map(\.text), ["New writing"])
        draft.edit(text: second)
        draft.edit(text: "")
        XCTAssertEqual(try disk().cleared.count, 2)
        draft.edit(text: #"A literal ,"cleared": inside the active draft"#)
        let saved = try disk()
        XCTAssertEqual(Data(try XCTUnwrap(saved.cleared.last).text.utf8), secondBytes)
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertEqual(reopened.body, draft.body)
        reopened.recoverClearedDraft()
        XCTAssertEqual(Data(reopened.body.text.utf8), secondBytes)
        XCTAssertTrue(reopened.flush())
    }

    func testUnchangedHistoryRefitsWhenTheNextSaveIsOneByteTooLarge() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let initial = CurrentPromptDraft(file: file)
        for text in ["Older draft", "Latest draft"] {
            initial.edit(text: text)
            initial.edit(text: "")
        }
        initial.edit(text: "Current")
        XCTAssertTrue(initial.flush())
        let size = try Data(contentsOf: file).count
        let next = CurrentPromptDraft(file: file, writeLimit: size)
        next.edit(text: "Editing")
        XCTAssertTrue(next.flush())
        next.edit(text: "Writing")
        XCTAssertTrue(next.flush())
        XCTAssertEqual(try Data(contentsOf: file).count, size)
        next.edit(text: "Writing!")
        XCTAssertTrue(next.flush())
        XCTAssertLessThan(try Data(contentsOf: file).count, size)
        let reopened = CurrentPromptDraft(file: file)
        XCTAssertEqual(reopened.body.text, "Writing!")
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, "Latest draft")
        reopened.recoverClearedDraft()
        XCTAssertEqual(reopened.body.text, "Writing!")
        XCTAssertTrue(reopened.flush())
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

    func testOversizedDraftAndItsMostRecentDestructiveEditSurviveRelaunch() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 1024)
        draft.edit(text: "saved")
        XCTAssertTrue(draft.flush())
        let large = String(repeating: "a", count: 1025)
        draft.edit(text: large)
        XCTAssertTrue(draft.flush())
        let reopened = CurrentPromptDraft(file: file, writeLimit: 1024)
        XCTAssertEqual(reopened.body.text, large)
        reopened.edit(text: "")
        reopened.edit(text: "small")
        XCTAssertTrue(reopened.flush())
        let afterClear = CurrentPromptDraft(file: file, writeLimit: 1024)
        XCTAssertEqual(afterClear.body.text, "small")
        afterClear.recoverClearedDraft()
        XCTAssertEqual(afterClear.body.text, large)
        XCTAssertTrue(afterClear.flush())
    }

    func testAnUnreadableDraftIsLeftInPlaceAndEditingStillWorks() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let unreadable = Data("old-format-fixture".utf8)
        try SessionMarksFile.writePrivately(unreadable, to: file)
        let draft = CurrentPromptDraft(file: file)
        XCTAssertTrue(draft.storageUnavailable)
        XCTAssertFalse(draft.canRetrySave)
        draft.edit(text: "fresh fixture")
        XCTAssertFalse(draft.flush())
        XCTAssertEqual(draft.body.text, "fresh fixture")
        XCTAssertEqual(try Data(contentsOf: file), unreadable)
    }

    func testChunkedDraftChecksLengthsAndKeepsTheLegacyReadBound() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data(repeating: 0x7a, count: 560_000)
        let archive = DraftArchive.encode(data, legacyLimit: 1024)
        try SessionMarksFile.writePrivately(archive, to: file)
        XCTAssertTrue(try DraftArchive.read(file, legacyLimit: 1024) == data)
        try SessionMarksFile.writePrivately(archive.dropLast(), to: file)
        XCTAssertThrowsError(try DraftArchive.read(file, legacyLimit: 1024))
        try SessionMarksFile.writePrivately(data, to: file)
        XCTAssertThrowsError(try DraftArchive.read(file, legacyLimit: 1024))
    }
}

@MainActor
final class CurrentPromptDraftRecoveryTests: XCTestCase, @unchecked Sendable {
    func testRecoveringOlderDraftsKeepsTheWritingItDisplaced() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 300)
        for text in ["first", "second", "third"] {
            draft.edit(text: text)
            draft.edit(text: "")
        }
        let original = String(repeating: "large draft ", count: 90)
        draft.edit(text: original)
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body.text, "third")
        XCTAssertTrue(draft.flush())
        let next = CurrentPromptDraft(file: file, writeLimit: 300)
        for _ in 0..<4 where next.body.text != original {
            next.recoverClearedDraft()
            XCTAssertTrue(next.flush())
        }
        XCTAssertEqual(next.body.text, original)
    }

    func testEditingAfterRecoveryLetsTheOriginalCheckpointAgeOut() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file, writeLimit: 450)
        draft.edit(text: "earlier")
        draft.edit(text: "")
        draft.edit(text: String(repeating: "large discarded original ", count: 200))
        draft.recoverClearedDraft()
        XCTAssertEqual(draft.body.text, "earlier")
        XCTAssertTrue(draft.flush())
        for text in ["first smaller edit", "second smaller edit"] {
            draft.edit(text: text)
            draft.edit(text: "")
        }
        draft.edit(text: "new work")
        XCTAssertTrue(draft.flush())
        XCTAssertLessThan(try Data(contentsOf: file).count, 450)
        let next = CurrentPromptDraft(file: file, writeLimit: 450)
        next.recoverClearedDraft()
        XCTAssertEqual(next.body.text, "second smaller edit")
        next.recoverClearedDraft()
        XCTAssertEqual(next.body.text, "first smaller edit")
        XCTAssertTrue(next.flush())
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
    func testMultiMegabyteDraftReopensLocallyAndOnlyForItsPairing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try XCTUnwrap(URL(string: "https://example.test"))
        let owner = RelayConnectionMode.cloudRelay(baseURL: url, token: "own-test-pairing")
        let other = RelayConnectionMode.cloudRelay(baseURL: url, token: "other-test-pairing")
        let line = "A watercolor sketch of a railway bridge.\n"
        let text = String(repeating: line, count: 110_000)
        XCTAssertGreaterThan(text.utf8.count, 4 * 1024 * 1024)

        let localFile = root.appendingPathComponent("local/active")
        let local = CurrentPromptDraft(file: localFile)
        local.edit(text: text)
        XCTAssertTrue(local.flush())
        XCTAssertTrue(CurrentPromptDraft(file: localFile).body.text == text)
        let pairedRoot = root.appendingPathComponent("paired")
        let paired = CurrentPromptDraft(paired: owner, root: pairedRoot)
        paired.prepareDestination(host: nil)
        paired.edit(text: text)
        XCTAssertTrue(paired.flush())
        XCTAssertTrue(paired.prepareLaunch(revision: paired.revision, confirmedRepeat: false))
        let recovered = CurrentPromptDraft(paired: owner, root: pairedRoot)
        XCTAssertTrue(recovered.body.text == text)
        XCTAssertTrue(recovered.launchUnconfirmed)
        XCTAssertTrue(CurrentPromptDraft(paired: other, root: pairedRoot).body.isEmpty)

        let files = try FileManager.default.subpathsOfDirectory(atPath: pairedRoot.path)
        var records = 0
        for path in files {
            let file = pairedRoot.appendingPathComponent(path)
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            records += 1
            XCTAssertNil(try Data(contentsOf: file).range(of: Data(line.utf8)))
        }
        XCTAssertEqual(records, 1)
        XCTAssertTrue(recovered.consume(revision: recovered.revision))
        XCTAssertTrue(recovered.flush())
        XCTAssertTrue(CurrentPromptDraft(paired: owner, root: pairedRoot).body.isEmpty)
    }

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
