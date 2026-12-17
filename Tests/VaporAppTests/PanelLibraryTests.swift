// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import CryptoKit
import Foundation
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

    // spec[verify library.reader.summary]
    func testQuotedSentencesStayDistinctFromGeneratedSummariesWhenExpanded() async {
        let run = "https://github.com/team/demo/actions/runs/12345678901"
        // A cut at the old 220-character boundary would link to a different run.
        let start = "Excerpt · " + String(repeating: "Read the report. ", count: 9)
        let quote = start + String(repeating: "x", count: 224 - start.count - run.count) + " " + run
        XCTAssertEqual(quote.count, 225)
        let compact = LinksPanel.summary(quote, expanded: false)
        XCTAssertEqual(compact.prose.prefix, "Excerpt · ")
        XCTAssertEqual(compact.prose.prefix + compact.prose.source, quote)
        XCTAssertEqual(compact.toggle, "Full excerpt")
        let full = LinksPanel.summary(quote, expanded: true)
        XCTAssertEqual(full.prose, compact.prose)
        let row = await MarkdownPreview.shared.render(.init(compact.prose.source))
        XCTAssertEqual(row?.spans.compactMap(\.link?.url.absoluteString), [run])
        XCTAssertEqual(full.toggle, "Collapse excerpt")
        let generated = LinksPanel.summary("The author reviews an excerpt.", expanded: false)
        XCTAssertEqual(generated.prose.prefix, "✦ ")
        XCTAssertEqual(generated.prose.source, "The author reviews an excerpt.")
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

    // spec[verify library.reader.markdown] spec[verify markdown.link.target-shown]
    func testSearchNeverOffersAPartialPullRequestAtTheExcerptBoundary() async throws {
        let row = item(id: kept, revision: 1, kept: true, markdown: "")
        let guide = "https://example.invalid/guide"
        let pull = "https://github.com/team/demo/pull/123"
        let start = guide + " e\u{301} "
        for length in [239, 240, 241] {
            let address = length == 239 ? pull : String(pull.dropLast(2))
            let count = length - start.unicodeScalars.count - address.unicodeScalars.count - 1
            let text = start + String(repeating: "a", count: count) + " " + address
            XCTAssertEqual(text.unicodeScalars.count, length)
            XCTAssertLessThan(text.count, length)
            let hit = PanelLibrary.Hit(item: row, headings: [], page: nil, excerpt: text)
            for mode in ["semantic", "lexical"] {
                let input = MarkdownPreview.Input(hit.excerpt, end: hit.excerptEnd(mode: mode))
                let result = await MarkdownPreview.shared.render(input)
                let expected = mode == "semantic" && length < 240 ? [guide, pull] : [guide]
                XCTAssertEqual(result?.spans.compactMap(\.link?.url.absoluteString), expected, "\(mode) \(length)")
            }
        }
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

    func testPlayerLinkIncludesOnlyTheSelectedScoreAndStaysInThePlayer() throws {
        let audioID = "f_" + String(repeating: "1", count: 26)
        func link(_ score: String) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: [
                "version": 1, "score": score,
                "credits": [["section": 0, "part": "keys", "source": "self-reported", "model": "Private"]]
            ])
            return try MusicTake(bytes: data, audioID: audioID).playerLink
        }
        let score = "v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-"
        XCTAssertEqual(try link(score), "https://vapor.town/music/" + score)
        for invalid in ["v19.Name/../../A=x", "v19.Name/./A=x", "v19.Name/../\u{301}/A=x",
                        "v19.Name/A=x\\..\\..", "v19.Name/A=x\\\u{301}"] {
            XCTAssertNil(try link(invalid))
        }
        for delimiter in ["%", "?", "#", " ", "\u{FEFF}"] {
            XCTAssertThrowsError(try link("v19.Name/A=x" + delimiter + "\u{301}y"))
        }
    }

    private func wav(frames: Int) -> Data {
        let size = frames * 4
        var audio = Data(repeating: 0, count: 44 + size)
        audio.replaceSubrange(0..<4, with: "RIFF".utf8)
        audio.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
        audio.replaceSubrange(36..<40, with: "data".utf8)
        for (index, value) in [(4, 36 + size), (16, 16), (20, 0x20001), (24, 44100), (28, 176400), (32, 0x100004), (40, size)] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { audio.replaceSubrange(index..<index + 4, with: $0) }
        }
        return audio
    }

    func testMusicPlaysTheFullEffectsTailWithoutRaisingTheFilesPreviewLimit() async throws {
        let frames = (240 + 4) * 44_100
        let id = "f_" + String(repeating: "1", count: 26)
        let project = Data(#"{"version":1,"score":"v19.Spring/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-","credits":[]}"#.utf8)
        let take = try MusicTake(bytes: project, audioID: id)
        let audio = wav(frames: frames)
        let hash = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        func file(bytes: Int) -> PanelFile {
            PanelFile(id: id, name: "take.wav", mime: "audio/wav", bytes: bytes, sha256: hash)
        }
        XCTAssertFalse(file(bytes: audio.count).playable)
        XCTAssertNil(SelectedMediaSource.openVerifiedMedia(audio, ext: "wav"))
        let meta = try JSONEncoder().encode(file(bytes: audio.count))
        let source = PanelLibrary(links: false) { _, action, requested, _ in
            XCTAssertEqual(requested, id)
            if action == .meta { return meta }
            XCTAssertEqual(action, .cat)
            return audio
        }
        let stream = try await take.preview(source, subject)
        XCTAssertEqual(try stream.read(offset: Int64(audio.count - 4), upTo: 4), audio.suffix(4))
        XCTAssertFalse(file(bytes: audio.count + 4).accepts(id: id, project: false))
        XCTAssertNil(SelectedMediaSource.openMusic(wav(frames: frames + 1)))
    }

    func testOnlyTheDeclaredPCMContainerEntersThePrivatePlayer() throws {
        var audio = wav(frames: 1)
        XCTAssertTrue(MusicTake.isWAV(audio))
        let snapshot = try XCTUnwrap(SelectedMediaSource.openVerifiedMedia(audio, ext: "wav"))
        XCTAssertEqual(try snapshot.read(offset: 0, upTo: audio.count), audio)
        audio[22] = 1
        XCTAssertFalse(MusicTake.isWAV(audio))
        XCTAssertFalse(MusicTake.isWAV(audio.prefix(44)))
    }
}
#endif
