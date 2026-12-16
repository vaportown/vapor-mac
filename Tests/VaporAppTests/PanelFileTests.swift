// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import CryptoKit
import Foundation
import XCTest
import VaporMacCore
@testable import VaporUI

@MainActor final class PanelFileTests: XCTestCase {
    let scope = FieldSubject(kind: .session, id: "review", host: "east", project: "demo")
    let id = "f_" + String(repeating: "1", count: 26)
    let content = Data("[Details](file:///tmp/fixture)".utf8)

    private func row(name: String = "Report.md", mime: String = "text/markdown", bytes: Int? = nil) -> PanelFile {
        let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        return PanelFile(id: id, name: name, mime: mime, bytes: bytes ?? content.count, sha256: digest)
    }

    // spec[verify files.preview.panel]
    func testVerifiedFileDataStaysLiteralAndIsBoundToHostAndFile() async throws {
        let entry = row()
        let source = PanelLibrary(links: false) { [self] subject, action, file, input in
            XCTAssertEqual(subject, scope)
            XCTAssertTrue(input.isEmpty)
            if action == .files {
                XCTAssertNil(file)
                return try JSONEncoder().encode(PanelFile.Page(files: [entry], next_cursor: entry.id))
            }
            XCTAssertEqual(file, entry.id)
            if action == .meta { return try JSONEncoder().encode(entry) }
            XCTAssertEqual(action, .cat)
            return content
        }
        let page = try await PanelFile.list(source, scope, after: nil)
        let file = try await PanelFile.read(source, scope, id: entry.id)
        XCTAssertEqual(page.files, [file])
        guard case .text(let text) = try await file.preview(source, scope, includeMedia: false) else {
            return XCTFail("Expected plain UTF-8")
        }
        XCTAssertEqual(Data(text.utf8), content)
        let malformed = PanelLibrary(links: false) { _, _, _, _ in Data(repeating: 42, count: entry.bytes) }
        do {
            _ = try await file.preview(malformed, scope, includeMedia: false)
            XCTFail("Accepted bytes that did not match the digest")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
    }

    func testChipsOnlyAcceptCompleteOpaqueFileIDsAndReuseTheSameTab() throws {
        XCTAssertEqual(PanelFileChips.ids(in: "Open [\(id)], \u{60}\(id)\u{60} or \(id)."), [id])
        XCTAssertEqual(PanelFileChips.ids(in: "https://example.org/\(id) /\(id) ../\(id) \(id)1 x\(id)"), [])
        let body = Data(#"{"host_id":"east","kind":"session","id":"review","revision":0,"tabs":[]}"#.utf8)
        let panel = try ConversationPanel.read(body, for: scope)
        XCTAssertNil(panel.pinningFile("../../data"))
        let next = try XCTUnwrap(panel.pinningFile(id))
        XCTAssertEqual(next.tabs.first?.app, .files)
        XCTAssertEqual(next.tabs.first?.target, id)
        XCTAssertEqual(next.focus, next.tabs.first?.id)
        XCTAssertEqual(next.pinningFile(id), next)
    }

    func testOversizeMediaUnknownTypesAndUntrustedTargetsMakeNoRead() async throws {
        let unused = PanelLibrary(links: false) { _, _, _, _ in XCTFail("Unexpected host read"); return Data() }
        for item in [row(mime: "video/mp4"), row(mime: "application/x-other"),
                     row(mime: "image/png", bytes: 20_000_000), row(bytes: 300_000)] {
            guard case .details = try await item.preview(unused, scope, includeMedia: false) else {
                return XCTFail("Unexpected automatic preview")
            }
        }
        for id in ["/tmp/file", "https://example.org", "f_" + String(repeating: "I", count: 26)] {
            do {
                _ = try await PanelFile.read(unused, scope, id: id)
                XCTFail("Accepted an untrusted file reference")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .coderInvalidValue) }
        }
        XCTAssertFalse(row(name: "../file").valid)
        XCTAssertFalse(row(name: "\u{202e}exe").valid)
        XCTAssertNil(SelectedMediaSource.openVerifiedMedia(content, ext: "mp4"))
    }

    func testRepeatedRowsStaleCursorsAndUnreadableNamesFailClosed() async throws {
        let file = row()
        for page in [PanelFile.Page(files: [file, file], next_cursor: nil),
                     .init(files: [file], next_cursor: "f_" + String(repeating: "2", count: 26)),
                     .init(files: [row(name: "line\nbreak")], next_cursor: nil)] {
            let source = PanelLibrary(links: false) { _, _, _, _ in try JSONEncoder().encode(page) }
            do {
                _ = try await PanelFile.list(source, scope, after: nil)
                XCTFail("Unreadable host page")
            } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileReadCorruptFile) }
        }
    }
}
#endif
