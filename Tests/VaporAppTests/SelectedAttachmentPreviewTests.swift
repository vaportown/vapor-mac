// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

final class SelectedAttachmentPreviewTests: XCTestCase {
    private func withFile(_ name: String, data: Data, body: (URL, ComposerAttachment) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        let selected = try XCTUnwrap(ComposerAttachmentStore.importFileURLs([url]).first)
        try body(url, selected)
    }

    func testSelectedCodeRemainsUnmodifiedAndTheReceiptSurvivesDraftRecovery() throws {
        let code = "let language = \"Swift\"\n"
        try withFile("Example.swift", data: Data(code.utf8)) { url, selected in
            let restored = try JSONDecoder().decode(ComposerAttachment.self, from: JSONEncoder().encode(selected))
            guard case .text(let text, let truncated) = SelectedAttachmentPreview.read(restored) else {
                return XCTFail("Expected a text preview")
            }
            XCTAssertEqual(text, code)
            XCTAssertFalse(truncated)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), code)
        }
    }

    func testOldDraftMissingRevisionAndReplacedOrRemovedFileRemainClosed() throws {
        try withFile("Example.rs", data: Data("original".utf8)) { url, selected in
            let old = ComposerAttachment(id: selected.id, kind: .file, path: url.path)
            guard case .unavailable = SelectedAttachmentPreview.read(old) else { return XCTFail("Old draft requires a new selection") }
            try Data("replaced".utf8).write(to: url, options: .atomic)
            guard case .unavailable = SelectedAttachmentPreview.read(selected) else { return XCTFail("Replaced selection exposed bytes") }
            try FileManager.default.removeItem(at: url)
            guard case .unavailable = SelectedAttachmentPreview.read(selected) else { return XCTFail("Removed file remained available") }
        }
    }

    func testLargeCodeStopsAtAWholeCharacterAndEmptyTextOpens() throws {
        let prefix = String(repeating: "a", count: 256 * 1024 - 1)
        try withFile("draft.txt", data: Data((prefix + "🦋end").utf8)) { _, selected in
            guard case .text(let text, let truncated) = SelectedAttachmentPreview.read(selected) else { return XCTFail("Expected bounded text") }
            XCTAssertEqual(text, prefix)
            XCTAssertTrue(truncated)
        }
        try withFile("empty.txt", data: Data()) { _, selected in
            guard case .text("", false) = SelectedAttachmentPreview.read(selected) else { return XCTFail("Expected empty text") }
        }
    }

    func testOnlyImageBytesOpenAsAnImageAndMarkupRemainsText() throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jVhcAAAAASUVORK5CYII="))
        try withFile("sample.png", data: png) { _, selected in
            guard case .image(let image) = SelectedAttachmentPreview.read(selected) else { return XCTFail("Expected decoded PNG") }
            XCTAssertEqual(image.width, 1)
        }
        let markup = "<img src='https://example.invalid/preview'>"
        try withFile("sample.png", data: Data(markup.utf8)) { _, selected in
            guard case .unavailable = SelectedAttachmentPreview.read(selected) else { return XCTFail("Accepted a disguised image") }
        }
        try withFile("sample.html", data: Data(markup.utf8)) { _, selected in
            guard case .text(markup, false) = SelectedAttachmentPreview.read(selected) else { return XCTFail("Markup must remain literal") }
        }
    }
}
