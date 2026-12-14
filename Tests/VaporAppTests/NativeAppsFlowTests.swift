// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporUI

@MainActor
final class NativeAppsFlowTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func open(_ folder: URL) async -> NativeAppsModel {
        let model = NativeAppsModel(client: NativeAppsClient(directory: folder))
        await model.load()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.page, .library)
        return model
    }

    private func share(_ model: NativeAppsModel, suggest: Bool = false) async throws -> NativeAppDocument {
        model.export = nil
        await model.previewShare(suggest: suggest)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.page, .review)
        XCTAssertNil(model.snapshot?.file)
        XCTAssertNil(model.export)
        await model.accept()
        XCTAssertNil(model.error)
        return try XCTUnwrap(model.export)
    }

    // spec[verify app.native.local+3] spec[verify app.share.definition]
    // spec[verify app.revision.proposal] spec[verify app.revision.update]
    func testTwoPeopleCanEditOneDesignWhileKeepingTheirOwnEntries() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = await open(root.appendingPathComponent("one"))
        let recipient = root.appendingPathComponent("two")
        let friend = await open(recipient)
        let file = root.appendingPathComponent("sent.json")
        await sender.apply(.create(name: "Books"))
        let publisher = try XCTUnwrap(sender.activeID)
        sender.editItem()
        sender.values.title = "Publisher entry"
        await sender.apply(.save(app: publisher, id: nil, values: sender.values))
        let release = try await share(sender)
        XCTAssertEqual(release.filename, "Books-v1.vapor-app.json")
        XCTAssertFalse(String(decoding: release.bytes, as: UTF8.self).contains("Publisher entry"))
        try release.bytes.write(to: file)
        await friend.previewFile(file)
        XCTAssertEqual(friend.review?.kind, .add)
        XCTAssertEqual(friend.snapshot?.apps.count, 0)
        // Confirmation uses the reviewed string, even if the file changes.
        try Data("other bytes".utf8).write(to: file)
        await friend.accept()
        let installed = try XCTUnwrap(friend.app)
        XCTAssertTrue(installed.items.isEmpty)
        XCTAssertFalse(installed.mine)
        XCTAssertEqual(installed.view.name, "Books")
        friend.editItem()
        friend.values.title = "Recipient entry"
        await friend.apply(.save(app: installed.id, id: nil, values: friend.values))
        let entry = try XCTUnwrap(friend.app?.items.first)
        await friend.apply(.favorite(app: installed.id, id: entry.id, favorite: true))
        friend.editDesign()
        friend.draft?.layout = .cards
        friend.draft?.name = "Private shelf"
        await friend.saveDesign()
        XCTAssertEqual(friend.app?.edits, [.name, .layout])
        let forwarded = try await share(friend)
        XCTAssertEqual(forwarded.bytes, release.bytes)
        friend.chooseChanges()
        friend.selected = [.layout]
        let proposal = try await share(friend, suggest: true)
        XCTAssertTrue(proposal.filename.hasSuffix(".vapor-proposal.json"))
        let proposed = String(decoding: proposal.bytes, as: UTF8.self)
        XCTAssertFalse(proposed.contains("Private shelf"))
        XCTAssertFalse(proposed.contains("Recipient entry"))
        try proposal.bytes.write(to: file)
        sender.library()
        await sender.previewFile(file)
        XCTAssertEqual(sender.review?.kind, .proposal)
        XCTAssertEqual(sender.selection, [.layout])
        XCTAssertEqual(sender.snapshot?.app(publisher)?.view.layout, .list)
        await sender.accept()
        XCTAssertEqual(sender.app?.view.layout, .cards)
        XCTAssertEqual(sender.app?.view.name, "Books")
        XCTAssertEqual(sender.app?.items.first?.values.title, "Publisher entry")
        let update = try await share(sender)
        XCTAssertEqual(update.filename, "Books-v2.vapor-app.json")
        try update.bytes.write(to: file)
        friend.library()
        await friend.previewFile(file)
        XCTAssertEqual(friend.review?.kind, .update)
        await friend.accept()
        XCTAssertEqual(friend.app?.view.version, 2)
        let reopen = await open(recipient)
        reopen.show(installed.id)
        XCTAssertEqual(reopen.app?.view.name, "Private shelf")
        XCTAssertEqual(reopen.app?.view.layout, .cards)
        XCTAssertEqual(reopen.item, nil)
        XCTAssertEqual(reopen.app?.items.first?.favorite, true)
        XCTAssertEqual(reopen.app?.items.first?.values.title, "Recipient entry")
        XCTAssertEqual(reopen.app?.edits, [.name])
    }

    func testReloadKeepsAnItemDraftWhenAnotherWindowAddsABook() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("apps")
        let first = await open(root)
        let other = await open(root)
        await first.apply(.create(name: "Books"))
        let id = try XCTUnwrap(first.activeID)
        await other.load()
        XCTAssertEqual(other.snapshot?.apps.first?.view.name, "Books")
        _ = try XCTUnwrap(other.snapshot?.app(id))
        other.show(id)
        other.editItem()
        other.values.title = "Second book"
        other.values.note = "My unsaved text"
        first.editItem()
        first.values.title = "First book"
        await first.apply(.save(app: id, id: nil, values: first.values))
        await other.apply(.save(app: id, id: nil, values: other.values))
        XCTAssertNotNil(other.error)
        await other.reload()
        XCTAssertEqual(other.page, .item)
        XCTAssertEqual(other.values.note, "My unsaved text")
        XCTAssertEqual(other.app?.items.map(\.values.title), ["First book"])
        await other.apply(.save(app: id, id: nil, values: other.values))
        XCTAssertEqual(Set(other.app?.items.map(\.values.title) ?? []), ["First book", "Second book"])
    }

    func testReloadNeverResurrectsADeletedItemOrSavesOverANewerNote() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("apps")
        let first = await open(root)
        await first.apply(.create(name: "Books"))
        let id = try XCTUnwrap(first.activeID)
        first.editItem()
        first.values.title = "A book"
        await first.apply(.save(app: id, id: nil, values: first.values))
        let entry = try XCTUnwrap(first.app?.items.first)
        let other = await open(root)
        other.show(id)
        other.editItem(entry)
        other.values.note = "Unsaved note"
        first.editItem(entry)
        first.values.note = "Saved elsewhere"
        await first.apply(.save(app: id, id: entry.id, values: first.values))
        await other.apply(.save(app: id, id: entry.id, values: other.values))
        XCTAssertNotNil(other.error)
        await other.reload()
        XCTAssertEqual(other.conflict?.saved, "A book\nSaved elsewhere")
        XCTAssertEqual(other.conflict?.draft, "A book\nUnsaved note")
        other.finishComparison(keepDraft: true)
        XCTAssertEqual(other.values.note, "Unsaved note")
        XCTAssertEqual(other.item?.values.note, "Saved elsewhere")
        await first.apply(.deleteItem(app: id, id: entry.id))
        await other.apply(.save(app: id, id: entry.id, values: other.values))
        await other.reload()
        XCTAssertEqual(other.conflict?.canKeep, false)
        XCTAssertNil(other.conflict?.saved)
        other.finishComparison(keepDraft: true)
        XCTAssertEqual(other.conflict?.draft, "A book\nUnsaved note")
        other.finishComparison(keepDraft: false)
        XCTAssertEqual(other.page, .app)
        XCTAssertTrue(try XCTUnwrap(other.app).items.isEmpty)
    }

    func testSourceDraftStaysAvailableIfItsAppWasRemoved() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("apps")
        let first = await open(root)
        await first.apply(.create(name: "Books"))
        let id = try XCTUnwrap(first.activeID)
        let other = await open(root)
        other.show(id)
        other.editDesign()
        other.editSource()
        let text = other.source.replacingOccurrences(of: "Books", with: "My draft")
        XCTAssertTrue(text.contains("My draft"))
        other.source = text
        await first.apply(.deleteApp(app: id))
        await other.saveDesign()
        XCTAssertNotNil(other.error)
        await other.reload()
        XCTAssertEqual(other.conflict?.draft, text)
        XCTAssertEqual(other.conflict?.canKeep, false)
        other.back()
        XCTAssertNotNil(other.conflict)
        other.finishComparison(keepDraft: false)
        XCTAssertEqual(other.page, .library)
        XCTAssertNil(other.conflict)
        XCTAssertEqual(other.snapshot?.apps.count, 0)
    }

    func testConflictingEditsCannotReplaceTheCurrentRevisionAndErrorsPreserveTheDraft() async throws {
        let folder = try workspace()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("apps")
        let first = await open(root)
        await first.apply(.create(name: "Movies"))
        let id = try XCTUnwrap(first.activeID)
        let other = await open(root)
        other.show(id)
        first.editDesign()
        first.draft?.name = "Changed in the first window"
        other.editDesign()
        other.draft?.name = "Another draft"
        await first.saveDesign()
        await other.saveDesign()
        XCTAssertNotNil(other.error)
        XCTAssertEqual(other.page, .design)
        XCTAssertEqual(other.draft?.name, "Another draft")
        await other.reload()
        XCTAssertEqual(other.conflict?.canKeep, true)
        XCTAssertTrue(try XCTUnwrap(other.conflict?.draft).contains("Another draft"))
        XCTAssertTrue(try XCTUnwrap(other.conflict?.saved).contains("Changed in the first window"))
        await other.saveDesign()
        XCTAssertNotNil(other.conflict)
        other.finishComparison(keepDraft: true)
        XCTAssertEqual(other.page, .design)
        XCTAssertEqual(other.draft?.name, "Another draft")
        XCTAssertEqual(other.app?.view.name, "Changed in the first window")
        other.editDesign()
        other.editSource()
        other.source = #"{"script":"load()"}"#
        await other.saveDesign()
        XCTAssertNotNil(other.error)
        XCTAssertEqual(other.page, .source)
        XCTAssertEqual(other.app?.view.name, "Changed in the first window")
        await other.apply(.restore(app: id, index: 0))
        XCTAssertEqual(other.app?.view.name, "Movies")
        other.library()
        let invalid = folder.appendingPathComponent("invalid.vapor-app.json")
        try Data("{}".utf8).write(to: invalid)
        await other.previewFile(invalid)
        XCTAssertEqual(other.page, .library)
        XCTAssertNotNil(other.error)
        XCTAssertNil(other.review)
        XCTAssertEqual(other.snapshot?.apps.count, 1)
    }
}
