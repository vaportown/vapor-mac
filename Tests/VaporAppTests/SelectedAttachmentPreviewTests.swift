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

    func testUnknownFileShowsMetadataAndKnownTextKeepsItsContentPreview() throws {
        try withFile("readings.vaporfixture", data: Data([1, 2, 3])) { _, selected in
            guard case .metadata(.keyValueCard(let title, let rows)) = SelectedAttachmentPreview.read(selected) else {
                return XCTFail("Unknown files open as a details card")
            }
            XCTAssertEqual(title, "File details")
            XCTAssertEqual(rows.map(\.label), ["File type", "Size", "Modified"])
            XCTAssertEqual(rows[1].value, "3 bytes")
        }
        try withFile("mystery", data: Data([0xff, 0xfe, 0x80])) { _, selected in
            guard case .metadata = SelectedAttachmentPreview.read(selected) else { return XCTFail("Unnamed binary format lost its details") }
        }
        try withFile("invalid.txt", data: Data([0xff, 0xfe, 0x80])) { _, selected in
            guard case .unavailable = SelectedAttachmentPreview.read(selected),
                  case .metadata = SelectedAttachmentPreview.read(selected, details: true) else { return XCTFail("Invalid text still has file details") }
        }
        try withFile("notes.txt", data: Data("notes".utf8)) { url, selected in
            guard case .text("notes", false) = SelectedAttachmentPreview.read(selected),
                  case .metadata(.keyValueCard(_, let rows)) = SelectedAttachmentPreview.read(selected, details: true)
            else { return XCTFail("The selected text supports its content and metadata views") }
            XCTAssertEqual(rows.first { $0.label == "Size" }?.value, "5 bytes")
            try Data("replacement".utf8).write(to: url, options: .atomic)
            guard case .unavailable = SelectedAttachmentPreview.read(selected, details: true) else {
                return XCTFail("A different revision supplied metadata")
            }
        }
    }

    func testSQLiteHeaderNeedsValidPageGeometryAndOnlyExposesRecordedFacts() throws {
        // Includes SQLite's 64 KiB sentinel and an unknown encoding in a future producer.
        var bytes = Data(repeating: 0, count: 65_536)
        bytes.replaceSubrange(0..<16, with: "SQLite format 3\0".utf8)
        bytes[17] = 1
        bytes[18] = 2
        bytes[19] = 2
        bytes.replaceSubrange(21..<24, with: [64, 32, 32])
        bytes[59] = 3
        func check(_ bytes: Data, fields: [String]) throws {
            try withFile("store", data: bytes) { url, selected in
                guard case .metadata(.keyValueCard(_, let rows)) = SelectedAttachmentPreview.read(selected) else {
                    return XCTFail("Expected a binary details card")
                }
                XCTAssertEqual(rows.dropFirst(3).map(\.value), fields)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path), ["store"])
            }
        }
        let size = "\(65_536.formatted()) bytes"
        try check(bytes, fields: ["SQLite 3", size, "UTF-16BE"])
        bytes[59] = 7
        try check(bytes, fields: ["SQLite 3", size])
        bytes[17] = 3
        try check(bytes, fields: [])
        try check(Data(bytes.prefix(99)), fields: [])
    }

    @MainActor
    func testFileSheetSwitchesToTheSharedMetadataCardAndBackAtCompactWidth() throws {
        try withFile("sample.txt", data: Data("selected passage".utf8)) { _, selected in
            let rect = NSRect(x: -4000, y: -4000, width: 310, height: 320)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: SelectedAttachmentSheet(attachment: selected, close: {})
                .environment(\.accessibilityEnabled, true))
            window.contentView = host
            @MainActor func find(_ node: AnyObject, _ predicate: (AnyObject) -> Bool) -> AnyObject? {
                if predicate(node) { return node }
                for child in node.accessibilityChildrenInNavigationOrder?() ?? node.accessibilityChildren?() ?? [] {
                    if let match = find(child as AnyObject, predicate) { return match }
                }
                return nil
            }
            @MainActor func wait(_ predicate: (AnyObject) -> Bool) throws -> AnyObject {
                let end = Date().addingTimeInterval(2)
                repeat {
                    host.layoutSubtreeIfNeeded()
                    if let match = find(host, predicate) { return match }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                } while Date() < end
                return try XCTUnwrap(find(host, predicate))
            }
            @MainActor func press(_ id: String) throws {
                let button = try wait { $0.accessibilityIdentifier?() == "vapor.attachment.preview." + id }
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
            }
            @MainActor func text(_ value: String) throws {
                _ = try wait { element in
                    if element.accessibilityLabel?() == value { return true }
                    guard let object = element as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")) else { return false }
                    return object.value(forKey: "accessibilityValue") as? String == value
                }
            }
            try text("selected passage")
            try press("details")
            try text("16 bytes")
            try press("content")
            try text("selected passage")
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
