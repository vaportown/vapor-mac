// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(Darwin)
import Foundation
import XCTest
@testable import VaporMacCore

final class NativeProposalReceiptTests: XCTestCase, @unchecked Sendable {
    // spec[verify app.panel.custom] spec[verify app.native.local+3]
    func testOnePrivateInstallationSurvivesReopeningAndCannotCrossOwners() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Mac", isDirectory: true)
        let first = NativeAppsClient(directory: directory)
        let second = NativeAppsClient(directory: directory)
        let phone = NativeAppsClient(directory: root.appendingPathComponent("Phone", isDirectory: true))
        let subject = FieldSubject(kind: .session, id: "seaside", host: "studio", project: "books")
        let mission = FieldSubject(kind: .mission, id: subject.id, host: subject.host, project: subject.project)
        func proposal(_ owner: FieldSubject, nonce: Character = "b") throws -> PanelAppProposal {
            let data = Data("""
            {"id":"books","app":"custom","title":"Reading list","pinned":true,
             "target":"draft-v1.\(String(repeating: String(nonce), count: 32)).tag.note-url-tag-author"}
            """.utf8)
            let tab = try JSONDecoder().decode(ConversationPanel.Tab.self, from: data)
            return try XCTUnwrap(PanelAppProposal(subject: owner, tab: tab))
        }
        let sessionDraft = try proposal(subject)
        let add = NativeAppsCommand.createFromTab(sessionDraft)
        let empty = try await first.perform(.list, revision: nil)
        XCTAssertTrue(empty.apps.isEmpty)
        let installed = try await first.perform(add, revision: empty.revision)
        let id = try XCTUnwrap(sessionDraft.installation(in: installed))
        XCTAssertEqual(installed.apps.count, 1)
        XCTAssertTrue(try XCTUnwrap(installed.app(id)).items.isEmpty)
        func refused(_ command: NativeAppsCommand, at revision: UInt64) async {
            do {
                _ = try await second.perform(command, revision: revision)
                XCTFail("Stale or substituted receipt accepted")
            } catch is NativeAppsError {
                // The same SDK and store enforce the refusal.
            } catch { XCTFail("Unexpected library failure") }
        }
        await refused(add, at: empty.revision)
        var values = NativeAppValues()
        values.title = "Private reading"
        values.tag = "History"
        let saved = try await first.perform(.save(app: id, id: nil, values: values), revision: installed.revision)
        let reopened = try await second.perform(.list, revision: nil)
        XCTAssertEqual(reopened.revision, saved.revision)
        let retry = try await second.perform(add, revision: reopened.revision)
        XCTAssertTrue(sessionDraft.stillInstalled(retry, in: reopened))
        XCTAssertEqual(retry.focus, id)
        XCTAssertEqual(retry.revision, saved.revision)
        XCTAssertEqual(retry.apps.count, 1)
        XCTAssertEqual(retry.app(id)?.items.first?.values.title, values.title)
        await refused(.createFromTab(try proposal(mission)), at: retry.revision)
        let other = try proposal(mission, nonce: "c")
        let added = try await second.perform(.createFromTab(other), revision: retry.revision)
        let independent = try XCTUnwrap(other.installation(in: added))
        XCTAssertNotEqual(id, independent)
        XCTAssertEqual(added.app(independent)?.items.count, 0)
        let untouched = try await phone.perform(.list, revision: nil)
        let copy = try await phone.perform(add, revision: untouched.revision)
        let phoneID = try XCTUnwrap(sessionDraft.installation(in: copy))
        XCTAssertNotEqual(phoneID, id)
        XCTAssertEqual(copy.app(phoneID)?.items.count, 0)
        let deleted = try await first.perform(.deleteApp(app: id), revision: added.revision)
        XCTAssertFalse(sessionDraft.stillInstalled(retry, in: deleted))
        await refused(add, at: deleted.revision)
        let final = try await second.perform(.list, revision: nil)
        XCTAssertEqual(final.apps.map(\.id), [independent])
    }
}
#endif
