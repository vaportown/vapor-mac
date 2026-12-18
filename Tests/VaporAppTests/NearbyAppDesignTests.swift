// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import XCTest
@testable import VaporUI

/// Calls the temporary iPhone library through the production SDK. Drop the
/// first successful response after the transaction has actually committed.
private actor PhoneDesignLibrary: NativeAppsServing {
    let client: NativeAppsClient
    private(set) var calls: [NativeAppsCommand] = []
    private var loseReceipt: Bool
    private let removeBeforeReply: Bool

    init(_ root: URL, removeBeforeReply: Bool = false) {
        client = NativeAppsClient(directory: root)
        self.removeBeforeReply = removeBeforeReply
        loseReceipt = !removeBeforeReply
    }

    func perform(_ command: NativeAppsCommand, revision: UInt64?) async throws -> NativeAppsSnapshot {
        calls.append(command)
        let result = try await client.perform(command, revision: revision)
        if case .createFromTab = command, loseReceipt {
            loseReceipt = false
            throw CocoaError(.fileReadUnknown)
        }
        if case .createFromTab = command, removeBeforeReply, let id = result.focus {
            _ = try await client.perform(.deleteApp(app: id), revision: result.revision)
        }
        return result
    }

    func preview(_ url: URL, revision: UInt64) async throws -> (NativeAppsSnapshot, String) {
        XCTFail("The design must never open a file")
        throw CancellationError()
    }
}

@MainActor
final class NearbyAppDesignTests: XCTestCase {
    private let subject = FieldSubject(kind: .session, id: "row-private", host: "host-private", project: "library-private")

    private func panel(_ title: String = "Listening log", id: String = "draft-private") throws -> ConversationPanel {
        let data = Data("""
        {"host_id":"host-private","kind":"session","id":"row-private","revision":4,"focus":"\(id)","tabs":[
         {"id":"other-private","title":"Secret","app":"notes","target":"unrelated"},
         {"id":"\(id)","app":"custom","title":"\(title)","pinned":false,
          "target":"draft-v1.0123456789abcdef0123456789abcdef.tag.note-url-tag"}]}
        """.utf8)
        return try ConversationPanel.read(data, for: subject)
    }

    private func design(_ source: ConversationPanel) async throws -> Data {
        let proposal = try XCTUnwrap(PanelAppProposal(subject: subject, tab: source.tabs[1]))
        return try await NearbyAppDesign.page(proposal, panel: source, current: { true }, fresh: { source })
    }

    // spec[verify app.panel.custom] spec[verify session.live.revocation]
    func testOnlyOneReviewedDesignAndNoMacOrPhoneIdentifiersCrossTheLink() async throws {
        let source = try panel()
        let bytes = try await design(source)
        let body = String(decoding: bytes, as: UTF8.self)
        for privateText in ["private", "Secret", "unrelated", "pinned", "focus", "revision", "host_id"] {
            XCTAssertFalse(body.contains(privateText))
        }
        let received = try NearbyAppDesign.read(bytes, for: subject)
        XCTAssertEqual(received.title, "Listening log")
        XCTAssertEqual(received.fields, [.note, .url, .tag])
        XCTAssertEqual(received.layout, .tag)
        let fromElsewhere = try await design(panel(id: "second-private"))
        XCTAssertNotEqual(bytes, fromElsewhere)
        for invalid in [Data(body.dropLast().utf8) + Data(",\"items\":[]}".utf8), bytes + Data(" ".utf8),
                        Data(body.replacingOccurrences(of: "note-url-tag", with: "url-tag-note").utf8),
                        Data(repeating: 0, count: 1025)] {
            XCTAssertThrowsError(try NearbyAppDesign.read(invalid, for: subject))
        }
        let mission = FieldSubject(kind: .mission, id: subject.id, host: subject.host, project: subject.project)
        XCTAssertThrowsError(try NearbyAppDesign.read(bytes, for: mission))
        let proposal = try XCTUnwrap(PanelAppProposal(subject: subject, tab: source.tabs[1]))
        for changed in [true, false] {
            var active = true
            do {
                _ = try await NearbyAppDesign.page(proposal, panel: source, current: { active }) {
                    active = changed
                    return try changed ? panel("Edited") : source
                }
                XCTFail("A changed panel or withdrawn visit must end the share")
            } catch is CancellationError {}
        }
    }

    // spec[verify app.panel.custom] spec[verify session.live.revocation]
    func testNoLibraryReadBeforeReviewAndNoSaveWhenDesignChangesOrVisitorLeaves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PhoneDesignLibrary(root)
        let bytes = try await design(panel())
        let reader = try NearbyAppDesign.Reader(bytes, for: subject, client: library)
        let decline = try NearbyAppDesign.Reader(bytes, for: subject, client: library)
        let refuse: (NativeApp) -> Bool = { _ in XCTFail("Unexpected pin"); return false }
        decline.create()
        _ = try await decline.update(current: { true }, page: { bytes }, pin: refuse)
        decline.close()
        _ = try await reader.update(current: { true }, page: { reader.review(); return bytes }, pin: refuse)
        let calls = await library.calls
        XCTAssertEqual(calls, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(reader.phase, .checking)
        _ = try await reader.update(current: { true }, page: { bytes }, pin: refuse)
        XCTAssertEqual(reader.phase, .ready)
        reader.create()
        let replacement = try await design(panel("Different"))
        do {
            _ = try await reader.update(current: { true }, page: { replacement }, pin: refuse)
            XCTFail("The replacement is a different app")
        } catch is CancellationError {}
        XCTAssertEqual(reader.phase, .closed)
        let next = try NearbyAppDesign.Reader(bytes, for: subject, client: library)
        next.review()
        _ = try await next.update(current: { true }, page: { bytes }, pin: refuse)
        next.create()
        var present = true
        do {
            _ = try await next.update(current: { present }, page: { present = false; return bytes }, pin: refuse)
            XCTFail("The previous session cannot create an app")
        } catch is CancellationError {}
        let seen = await library.calls
        XCTAssertEqual(seen, [.list, .list])
    }

    // spec[verify app.panel.custom] spec[verify app.native.local+3]
    func testRemovedInstallationCannotBePinnedFromAnEarlierReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PhoneDesignLibrary(root, removeBeforeReply: true)
        let bytes = try await design(panel())
        let reader = try NearbyAppDesign.Reader(bytes, for: subject, client: library)
        let refuse: (NativeApp) -> Bool = { _ in XCTFail("A removed app reached the panel"); return false }
        reader.review()
        _ = try await reader.update(current: { true }, page: { bytes }, pin: refuse)
        reader.create()
        let pinned = try await reader.update(current: { true }, page: { bytes }, pin: refuse)
        XCTAssertFalse(pinned)
        XCTAssertEqual(reader.phase, .unavailable)
        let observed = await library.calls
        XCTAssertEqual(observed, [.list, .createFromTab(try NearbyAppDesign.read(bytes, for: subject)), .list])
        let latest = try await library.client.perform(.list, revision: nil)
        XCTAssertTrue(latest.apps.isEmpty)
    }

    // spec[verify app.panel.custom] spec[verify app.native.local+3]
    func testLostReceiptReusesTheOnlySavedCopyAndRemovalRefusesRecreation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PhoneDesignLibrary(root)
        let bytes = try await design(panel())
        var local = ConversationPanel.phone(subject)
        var pins = 0
        func attempt() async throws -> NearbyAppDesign.Reader.Phase {
            let reader = try NearbyAppDesign.Reader(bytes, for: subject, client: library)
            reader.review()
            _ = try await reader.update(current: { true }, page: { bytes }, pin: { _ in XCTFail(); return false })
            XCTAssertEqual(reader.phase, .ready)
            reader.create()
            _ = try await reader.update(current: { true }, page: { bytes }) { app in
                guard let pinned = local.selectingOnPhone(.custom, installed: app) else { return false }
                local = pinned
                pins += 1
                return true
            }
            return reader.phase
        }
        let lost = try await attempt()
        XCTAssertEqual(lost, .unavailable)
        XCTAssertEqual(pins, 0)
        let first = try await library.client.perform(.list, revision: nil)
        XCTAssertEqual(first.apps.count, 1)
        let installation = try XCTUnwrap(first.apps.first?.id)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(installation))
        var values = NativeAppValues()
        values.title = "Saved privately"
        let saved = try await library.client.perform(.save(app: installation, id: nil, values: values), revision: first.revision)
        let retried = try await attempt()
        XCTAssertEqual(retried, .closed)
        XCTAssertEqual(pins, 1)
        XCTAssertEqual(local.tabs.map(\.target), [nil, installation])
        XCTAssertEqual(local.focus, local.tabs.last?.id)
        let reopened = try await library.client.perform(.list, revision: nil)
        XCTAssertEqual(reopened.revision, saved.revision)
        XCTAssertEqual(reopened.apps.map(\.id), [installation])
        XCTAssertEqual(reopened.app(installation)?.items.first?.values.title, values.title)
        _ = try await library.client.perform(.deleteApp(app: installation), revision: reopened.revision)
        let removed = try await attempt()
        XCTAssertEqual(removed, .unavailable)
        XCTAssertEqual(pins, 1)
        let empty = try await library.client.perform(.list, revision: nil)
        XCTAssertTrue(empty.apps.isEmpty)
    }
}
