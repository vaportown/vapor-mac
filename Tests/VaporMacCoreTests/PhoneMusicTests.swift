// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

@MainActor final class PhoneMusicTests: XCTestCase, @unchecked Sendable {
    private func row(host: String = "studio", id: String = "build", project: String = "demo",
                     created: UInt64 = 1) -> TaskRecord {
        TaskRecord(id: id, prompt: "Private draft", title: "Build", provider: .codex,
                   cwd: "/demo", project: project, rexSession: "demo", state: .working,
                   headline: "Ready", createdAtSecs: created, updatedAtSecs: 10, hostId: host)
    }

    private func project(_ score: String, credit: Bool = false) throws -> MusicProject {
        let info = credit ? [["section": 0, "part": "keys", "source": "self-reported", "model": "Private"]] : []
        return try MusicProject(bytes: JSONSerialization.data(withJSONObject: [
            "version": 1, "score": score, "credits": info
        ], options: [.sortedKeys]))
    }

    private func wav(_ first: UInt8) -> Data {
        var bytes = Data(repeating: 0, count: 48)
        bytes.replaceSubrange(0..<4, with: "RIFF".utf8)
        bytes.replaceSubrange(8..<16, with: "WAVEfmt ".utf8)
        bytes.replaceSubrange(36..<40, with: "data".utf8)
        for (index, value) in [(4, 40), (16, 16), (20, 0x20001), (24, 44100), (28, 176400), (32, 0x100004), (40, 4)] {
            withUnsafeBytes(of: UInt32(value).littleEndian) { bytes.replaceSubrange(index..<index+4, with: $0) }
        }
        bytes[44] = first
        return bytes
    }

    // spec[verify app.music.project]
    func testTwoTakesKeepTheirBytesOrderCreditAudioAndSeparatePlayerLinks() async throws {
        let library = PhoneMusic()
        let session = try XCTUnwrap(PhoneMusic.Session(row()))
        let panel = library.open(session) { true }
        let first = try project("v19.Night-Bus/A=keys:1-3-5-", credit: true)
        let second = try project("v19.Night-Bus/A=keys:3-1-5-")
        let original = try panel.keep(first)
        try panel.attach(wav(1), to: original)
        let edit = try panel.keep(second)
        try panel.attach(wav(2), to: edit)
        XCTAssertEqual(try panel.keep(first), original)
        XCTAssertEqual(try panel.keep(second), edit)
        XCTAssertEqual(panel.take(original)?.project.playerLink, "https://vapor.town/music/" + first.score)
        XCTAssertEqual(panel.take(edit)?.project.playerLink, "https://vapor.town/music/" + second.score)
        XCTAssertEqual(panel.take(original)?.project.credits, "Private · self-reported")
        XCTAssertEqual(panel.take(edit)?.project.credits, "No clip credits")
        XCTAssertEqual(panel.page?.focus, edit)
        XCTAssertEqual(panel.page?.takes.map(\.id), [original, edit])
        XCTAssertThrowsError(try panel.attach(wav(3), to: original))
        XCTAssertThrowsError(try panel.attach(wav(3), to: edit))
        XCTAssertThrowsError(try panel.attach(Data(), to: edit))
        XCTAssertThrowsError(try panel.keep(MusicProject(bytes: Data("incomplete".utf8))))
        let restored = library.open(session) { true }
        XCTAssertEqual(restored.page?.focus, edit)
        XCTAssertEqual(restored.page?.selected?.audio, wav(2))
        restored.select(original)
        XCTAssertEqual(restored.page?.selected?.audio, wav(1))
        let copy = try XCTUnwrap(restored.page?.selected?.project.bytes)
        XCTAssertEqual(copy, first.bytes)
        XCTAssertEqual(try MusicProject(bytes: copy).score, first.score)
        restored.remove(original)
        XCTAssertNil(panel.take(original))
        XCTAssertEqual(restored.page?.focus, edit)
        XCTAssertEqual(try MusicProject(bytes: copy).credits, "Private · self-reported")
    }

    // spec[verify app.music.project] spec[verify session.live.revocation]
    func testStaleSheetCannotReadLinkReplaceAudioOrRestoreRemovedSession() async throws {
        @MainActor final class Access { var current = true }
        let access = Access()
        let library = PhoneMusic()
        let selected = try XCTUnwrap(PhoneMusic.Session(row()))
        let open = library.open(selected) { access.current }
        let take = try project("v19.Spring/A=keys:1-3-5-")
        let id = try open.keep(take)
        for other in [row(host: "other"), row(id: "other"), row(project: "other"), row(created: 2)] {
            let page = library.open(try XCTUnwrap(PhoneMusic.Session(other))) { true }
            XCTAssertNil(page.take(id))
            XCTAssertTrue(try XCTUnwrap(page.page).takes.isEmpty)
            XCTAssertThrowsError(try page.attach(wav(1), to: id))
            page.remove(id)
            XCTAssertEqual(open.page?.focus, id)
        }
        access.current = false
        XCTAssertNil(open.page)
        XCTAssertNil(open.take(id))
        XCTAssertThrowsError(try open.keep(take))
        XCTAssertThrowsError(try open.attach(wav(1), to: id))
        open.remove(id)
        let fresh = library.open(selected) { true }
        XCTAssertEqual(fresh.page?.focus, id)
        library.reconcile([row(created: 2)])
        XCTAssertNil(fresh.take(id))
        let current = library.open(selected) { true }
        XCTAssertNotEqual(try current.keep(take), id)
        library.clear()
        XCTAssertNil(current.page)
        XCTAssertThrowsError(try current.keep(take))
        XCTAssertTrue(try XCTUnwrap(library.open(selected) { true }.page).takes.isEmpty)
    }
}
