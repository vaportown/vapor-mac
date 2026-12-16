// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import VaporApp
import VaporMacCore
@testable import VaporUI

@MainActor final class PanelLibraryTests: XCTestCase {
    let subject = FieldSubject(kind: .mission, id: "brief", host: "east", project: "demo")
    let kept = String(repeating: "a", count: 32)
    let proposal = String(repeating: "b", count: 32)

    private func item(id: String, revision: UInt64, kept: Bool, markdown: String = "Summary") -> PanelLibrary.Item {
        .init(id: id, revision: revision, title: "Saturn", url: "https://example.org/space.pdf",
              format: "pdf", markdown: markdown, summary: "Rings", kept: kept,
              proposal_for: kept ? nil : self.kept, proposal_revision: kept ? nil : 7)
    }

    // spec[verify library.reader.search] spec[verify library.reader.open]
    func testBackKeepsSecondLinkPageAndScrollPosition() throws {
        @MainActor final class Reads { var offsets: [Int] = [] }
        let reads = Reads()
        let rows = (1...37).map { item(id: String(format: "%032x", $0), revision: 1, kept: true, markdown: "") }
        let selected = item(id: rows[25].id, revision: 1, kept: true, markdown: "First\u{c}Second")
        let source = PanelLibrary(links: true) { [self] key, action, _, bytes in
            XCTAssertEqual(key, subject)
            if action == .status { return Data(#"{"enabled":false}"#.utf8) }
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            if action == .read {
                XCTAssertEqual(body["id"] as? String, selected.id)
                return try JSONEncoder().encode(selected)
            }
            XCTAssertEqual(action, .list)
            let filter = try XCTUnwrap(body["filter"] as? [String: Any])
            let offset = try XCTUnwrap(filter["offset"] as? Int)
            reads.offsets.append(offset)
            let hits = try rows.dropFirst(offset).prefix(25).map { item in
                let encoded = try JSONEncoder().encode(item)
                return #"{"item":\#(String(decoding: encoded, as: UTF8.self)),"headings":[],"page":2,"excerpt":"Details"}"#
            }
            return Data(#"{"mode":"lexical","hits":[\#(hits.joined(separator: ","))]}"#.utf8)
        }
        try checkPanelBack(LinksPanel(source: source, subject: subject, target: nil), width: 620,
                           prefix: "vapor.links", first: rows[0].id, appended: selected.id, detail: "Page 2 of 2")
        XCTAssertEqual(reads.offsets, [0, 25, 0])
    }

    // spec[verify library.reader.open]
    func testForgettingALinkFetchesFreshRows() throws {
        @MainActor final class State { var removed = false }
        let state = State()
        let selected = item(id: kept, revision: 1, kept: true, markdown: "")
        let next = item(id: proposal, revision: 1, kept: true, markdown: "")
        let source = PanelLibrary(links: true) { _, action, _, _ in
            switch action {
            case .status: return Data(#"{"enabled":false}"#.utf8)
            case .list:
                let row = try JSONEncoder().encode(state.removed ? next : selected)
                return Data(#"{"mode":"lexical","hits":[{"item":\#(String(decoding: row, as: UTF8.self)),"headings":[],"excerpt":""}]}"#.utf8)
            case .read: return try JSONEncoder().encode(selected)
            case .forget:
                XCTAssertFalse(state.removed)
                state.removed = true
                return Data(#"{"removed":true}"#.utf8)
            default: throw CancellationError()
            }
        }
        let host = NSHostingView(rootView: LinksPanel(source: source, subject: subject, target: nil)
            .environment(\.accessibilityEnabled, true))
        let rect = NSRect(x: 0, y: 0, width: 360, height: 400)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.frame = rect
        defer { window.contentView = nil }
        for action in ["item." + selected.id, "forget", "confirm"] {
            let control = try SnapshotRenderer.element(in: host, id: "vapor.links." + action, enabled: true)
            XCTAssertTrue(control.accessibilityPerformPress?() == true)
        }
        _ = try SnapshotRenderer.element(in: host, id: "vapor.links.item." + next.id, enabled: true)
        XCTAssertTrue(state.removed)
    }

    // spec[verify library.reader.summary]
    func testQuotedSentencesStayDistinctFromGeneratedSummariesWhenExpanded() {
        let quote = "Excerpt · " + String(repeating: "A passage near the end of the source. ", count: 8)
        let compact = LinksPanel.summary(quote, expanded: false)
        XCTAssertTrue(compact.display.hasPrefix("Excerpt · "))
        XCTAssertTrue(compact.display.hasSuffix("…"))
        XCTAssertEqual(compact.toggle, "Full excerpt")
        let full = LinksPanel.summary(quote, expanded: true)
        XCTAssertEqual(full.display, quote)
        XCTAssertEqual(full.toggle, "Collapse excerpt")
        let generated = LinksPanel.summary("The author reviews an excerpt.", expanded: false)
        XCTAssertEqual(generated.display, "✦ The author reviews an excerpt.")
        XCTAssertNil(generated.toggle)
    }

    // spec[verify library.capture.prompt-links+2] spec[ref library.capture.per-writing-limit]
    func testStatusDoesNotEnableSavingAndSelectedAddressStaysOnStdin() async throws {
        let scope = FieldSubject(kind: .session, id: "draft", host: "east", project: "paper")
        let saved = item(id: kept, revision: 7, kept: true)
        let source = PanelLibrary(links: true) { key, action, file, bytes in
            XCTAssertEqual(key, scope)
            XCTAssertNil(file)
            switch action {
            case .status, .off, .on:
                XCTAssertTrue(bytes.isEmpty)
                return Data("{\"enabled\":\(action == .on)}".utf8)
            case .choices:
                return Data("{\"urls\":[\"\(saved.url)\"]}".utf8)
            case .save:
                let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                XCTAssertEqual(body["url"] as? String, saved.url)
                XCTAssertEqual(Set(body.keys), ["subject", "url"])
                return try JSONEncoder().encode(saved)
            default: throw CancellationError()
            }
        }
        let start = try await source.policy(scope)
        XCTAssertFalse(start)
        let on = try await source.policy(scope, change: true)
        XCTAssertTrue(on)
        let choices = try await source.choices(scope)
        let receipt = try await source.save(scope, url: XCTUnwrap(choices.first))
        XCTAssertEqual(receipt.id, saved.id)
        let off = try await source.policy(scope, change: false)
        XCTAssertFalse(off)
        XCTAssertFalse(PanelLibrary.Item.validAddress("https://private@example.org"))
    }

    // spec[verify library.reader.search]
    func testOffsetOverlapKeepsDistinctPassagesOnTheSamePageAndInTheSameLink() {
        let row = item(id: kept, revision: 7, kept: true, markdown: "")
        func hit(_ page: Int, _ text: String) -> PanelLibrary.Hit {
            .init(item: row, headings: ["Planets"], page: page, excerpt: text)
        }
        let first = PanelLibrary.Result(hits: [hit(2, "Rings")], mode: "lexical")
        let next = PanelLibrary.Result(hits: [hit(2, "Rings"), hit(2, "Moons"), hit(3, "Rings")], mode: "lexical")
        let combined = first.appending(next)
        XCTAssertEqual(combined.hits.map(\.excerpt), ["Rings", "Moons", "Rings"])
        XCTAssertEqual(combined.hits.map(\.page), [2, 2, 3])
        XCTAssertEqual(combined.appending(next).hits.count, 3)
    }

    // spec[verify library.reader.search] spec[verify library.reader.markdown]
    func testFilteredSearchIsLocalAndSurfacesFallbackAndExactPDFPage() async throws {
        let row = try JSONEncoder().encode(item(id: kept, revision: 7, kept: true, markdown: ""))
        let source = PanelLibrary(links: true) { _, action, file, bytes in
            XCTAssertEqual(action, .search)
            XCTAssertNil(file)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["subject"] as? [String: String], ["host_id": "east", "kind": "mission", "id": "brief"])
            XCTAssertEqual(body["semantic"] as? Bool, true)
            let filter = try XCTUnwrap(body["filter"] as? [String: Any])
            XCTAssertEqual(filter["format"] as? String, "pdf")
            XCTAssertEqual(filter["kept"] as? Bool, true)
            XCTAssertEqual(filter["q"] as? String, "icy rings")
            XCTAssertEqual(filter["offset"] as? Int, 25)
            return Data("""
            {"mode":"lexical","hits":[{"item":\(String(decoding: row, as: UTF8.self)),
             "page":2,"headings":["Planets"],"excerpt":"Icy rings"}]}
            """.utf8)
        }
        let filter = PanelLibrary.Filter(q: "icy rings", format: "pdf", kept: true, offset: 25)
        let result = try await source.find(subject, filter: filter, semantic: true)
        XCTAssertEqual(result.mode, "lexical")
        XCTAssertEqual(result.hits.first?.page, 2)
        XCTAssertEqual(result.hits.first?.headings, ["Planets"])
    }

    func testMustReviewTheExactOriginalAndReceiveTheProposedBytes() async throws {
        let proposed = item(id: proposal, revision: 3, kept: false, markdown: "New\n\n[source](https://example.org)")
        let saved = item(id: kept, revision: 7, kept: true)
        let stale = item(id: kept, revision: 8, kept: true)
        let reply = item(id: kept, revision: 8, kept: true, markdown: proposed.markdown)
        XCTAssertTrue(proposed.replaces(saved))
        XCTAssertFalse(proposed.replaces(stale))
        XCTAssertFalse(stale.confirms(proposed))
        let source = PanelLibrary(links: true) { _, action, _, bytes in
            XCTAssertEqual(action, .keep)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["id"] as? String, proposed.id)
            XCTAssertEqual(body["revision"] as? Int, 3)
            XCTAssertNil(body["markdown"])
            return try JSONEncoder().encode(reply)
        }
        do {
            _ = try await source.apply(subject, item: proposed, original: stale, forget: false)
            XCTFail("A stale proposal must not be applied.")
        } catch {}
        let result = try await source.apply(subject, item: proposed, original: saved, forget: false)
        XCTAssertEqual(result?.markdown, proposed.markdown)
        XCTAssertEqual(result?.revision, 8)
    }

    // spec[verify library.reader.open] spec[verify library.reader.chip]
    func testPinCarriesOnlyTheIDAndRepeatedOpeningUsesOneTab() throws {
        let data = Data(#"{"host_id":"east","kind":"mission","id":"brief","tabs":[],"revision":1}"#.utf8)
        let panel = try ConversationPanel.read(data, for: subject)
        let next = try XCTUnwrap(panel.pinningLink(kept))
        XCTAssertEqual(next.focus, next.tabs.first?.id)
        XCTAssertEqual(next.tabs.first?.title, "Links")
        XCTAssertEqual(next.tabs.first?.target, kept)
        XCTAssertEqual(next, next.pinningLink(kept))
        XCTAssertNil(panel.pinningLink("https://example.org"))
        XCTAssertNil(panel.pinningLink("../../source"))
    }

    // spec[verify app.music.project]
    func testTakeReadsOnlyTheVerifiedProjectBeforePreview() async throws {
        let projectID = "f_" + String(repeating: "0", count: 26)
        let audioID = "f_" + String(repeating: "1", count: 26)
        let project = Data(#"{"version":1,"score":"v19.Night-Bus/tempo=92/A=bass:1--1","credits":[]}"#.utf8)
        let hash = SHA256.hash(data: project).map { String(format: "%02x", $0) }.joined()
        let body = Data("""
        {"host_id":"east","kind":"mission","id":"brief","tabs":[{"id":"take-\(hash)","app":"music",
        "title":"Take","target":"\(projectID):\(audioID)"}],"revision":3}
        """.utf8)
        let tab = try XCTUnwrap(try ConversationPanel.read(body, for: subject).tabs.first)
        let source = PanelLibrary(links: false) { _, action, id, _ in
            XCTAssertEqual(id, projectID)
            if action == .meta {
                return Data("""
                {"id":"\(projectID)","bytes":\(project.count),"sha256":"\(hash)",
                "name":"track.vmusic","mime":"application/octet-stream"}
                """.utf8)
            }
            XCTAssertEqual(action, .cat)
            return project
        }
        let take = try await MusicTake.load(source, subject, tab: tab)
        XCTAssertEqual(take.title, "Night Bus")
        XCTAssertEqual(take.project, project)
        let invalid = PanelFile(id: projectID, name: "track.vmusic.txt", mime: "application/octet-stream",
                                bytes: project.count, sha256: hash)
        XCTAssertFalse(invalid.accepts(id: projectID, project: true))
        XCTAssertFalse(invalid.matches(Data(repeating: 0, count: project.count)))
        XCTAssertFalse(PanelFile.validID("f_../../name"))
        for score in ["http://example.org", "v19.Name/tempo=118", "v19.Name/A=x?y", "v19./A="] {
            let malformed = Data("{\"version\":1,\"score\":\"\(score)\",\"credits\":[]}".utf8)
            XCTAssertThrowsError(try MusicTake(bytes: malformed, audioID: audioID))
        }
    }

    func testOnlyTheDeclaredPCMContainerEntersThePrivatePlayer() throws {
        var audio = Data(repeating: 0, count: 48)
        audio.replaceSubrange(0..<4, with: "RIFF".utf8)
        audio.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
        audio.replaceSubrange(36..<40, with: "data".utf8)
        for (index, value) in [(4, 40), (16, 16), (20, 0x20001), (24, 44100), (28, 176400), (32, 0x100004), (40, 4)] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { audio.replaceSubrange(index..<index + 4, with: $0) }
        }
        XCTAssertTrue(MusicTake.isWAV(audio))
        let snapshot = try XCTUnwrap(SelectedMediaSource.openVerifiedMedia(audio, ext: "wav"))
        XCTAssertEqual(try snapshot.read(offset: 0, upTo: audio.count), audio)
        audio[22] = 1
        XCTAssertFalse(MusicTake.isWAV(audio))
        XCTAssertFalse(MusicTake.isWAV(audio.prefix(44)))
    }
}
#endif
