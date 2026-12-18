// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Security
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

enum PDFPreviewFixture {
    static func executable() throws -> PDFRenderer {
        // Only the fixture supplies a code identity directly. A packaged app uses its signed plist.
        let product = Bundle(for: SelectedPDFPreviewTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("VaporPDFRenderer")
        var code: SecStaticCode?
        XCTAssertEqual(SecStaticCodeCreateWithPath(product as CFURL, [], &code), errSecSuccess)
        let hash = try XCTUnwrap(PDFRenderer.codeHash(try XCTUnwrap(code)))
        return PDFRenderer(executable: product, hashes: hash)
    }

    static func pdf(password: Bool = false, lastPage: CGColor = CGColor(red: 0, green: 0, blue: 1, alpha: 1)) throws -> Data {
        let result = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: result))
        var extent = CGRect(x: 3, y: 7, width: 200, height: 100)
        let options = password ? [kCGPDFContextUserPassword: "synthetic", kCGPDFContextOwnerPassword: "synthetic-owner"] as CFDictionary : nil
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &extent, options))
        for color in [CGColor(red: 1, green: 0, blue: 0, alpha: 1), lastPage] {
            context.beginPDFPage(nil)
            context.setFillColor(color)
            context.fill(extent)
            context.endPDFPage()
        }
        context.closePDF()
        if password {
            let source = try XCTUnwrap(CGDataProvider(data: result))
            XCTAssertTrue(try XCTUnwrap(CGPDFDocument(source)).isEncrypted)
        }
        return result as Data
    }
}

final class SelectedPDFPreviewTests: XCTestCase {
    private func selection(_ data: Data, in directory: URL, name: String = "Document.pdf") throws -> ComposerAttachment {
        let path = directory.appendingPathComponent(name)
        try data.write(to: path)
        return try XCTUnwrap(ComposerAttachmentStore.importFileURLs([path]).first)
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    // spec[verify session.timeline.not-stored]
    func testReplyPDFUsesTheSameRendererFromMemoryAndRejectsOversizedInput() throws {
        let renderer = try PDFPreviewFixture.executable()
        var document = try PDFPreviewFixture.pdf()
        document.append(Data(repeating: 32, count: 128 * 1024))
        let page = try XCTUnwrap(SelectedPDFPreview.read(data: document, size: .compact, executable: renderer))
        XCTAssertEqual(page.width, 2 * page.height)
        XCTAssertNil(SelectedPDFPreview.read(data: try PDFPreviewFixture.pdf(password: true), size: .compact, executable: renderer))
        document.append(Data(repeating: 0, count: 8 * 1024 * 1024))
        XCTAssertNil(SelectedPDFPreview.read(data: document, size: .compact, executable: renderer))
    }

    func testSelectedFirstPageAtBothSizesFillsItsBoundsAndTheSecondPageStaysClosed() throws {
        let root = try folder(), bytes = try PDFPreviewFixture.pdf(), file = try selection(bytes, in: root), tool = try PDFPreviewFixture.executable()
        for size in [SelectedPDFPreview.Size.compact, .regular] {
            guard case .pdf(let image) = SelectedAttachmentPreview.read(file, pdfSize: size, pdfExecutable: tool) else {
                return XCTFail("Expected a static first page at \(size)")
            }
            XCTAssertEqual(image.width, size.pixels)
            XCTAssertEqual(image.height, size.pixels / 2)
            let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
            for offset in [0, (image.width * image.height / 2) * 4, pixels.count - 4] {
                XCTAssertGreaterThan(pixels[offset], 220)
                XCTAssertLessThan(pixels[offset + 1], 64)
                XCTAssertLessThan(pixels[offset + 2], 32)
                XCTAssertEqual(pixels[offset + 3], 255)
            }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file.path)), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Document.pdf"])
    }

    func testCropAndQuarterTurnPreservePageOrientation() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "rotated-crop", withExtension: "pdf", subdirectory: "MediaFixtures"))
        let file = try selection(Data(contentsOf: fixture), in: folder(), name: "Drawing")
        guard case .pdf(let image) = SelectedAttachmentPreview.read(file, pdfExecutable: try PDFPreviewFixture.executable()) else {
            return XCTFail("Expected the rotated crop of the selected page")
        }
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 640)
        let pixels = try XCTUnwrap(image.dataProvider?.data) as Data
        // Green surrounds the crop in media coordinates. Within it red is on
        // the left and blue on the right, so rotating clockwise puts red on top.
        let upper = (image.width * (image.height / 4) + image.width / 2) * 4
        let lower = (image.width * (3 * image.height / 4) + image.width / 2) * 4
        XCTAssertEqual(Array(pixels[upper..<(upper + 4)]), [255, 0, 0, 255])
        XCTAssertEqual(Array(pixels[lower..<(lower + 4)]), [0, 0, 255, 255])
    }

    func testPasswordCorruptionAndSizeCapReturnFileDetailsAndStaleSelectionIsUnavailable() throws {
        let root = try folder(), tool = try PDFPreviewFixture.executable()
        let sources = [try PDFPreviewFixture.pdf(password: true), Data("%PDF-1.7\nnot a document".utf8), Data("Disguised".utf8),
                       Data(repeating: 0x41, count: SelectedPDFPreview.byteLimit + 1)]
        for (index, input) in sources.enumerated() {
            let file = try selection(input, in: root, name: "\(index).pdf")
            guard case .metadata(.keyValueCard(_, let rows)) = SelectedAttachmentPreview.read(file, pdfExecutable: tool) else {
                return XCTFail("Expected file details for \(index)")
            }
            XCTAssertEqual(rows.last?.label, "Preview")
            XCTAssertEqual(rows.last?.value, index == 3 ? "PDF previews support files up to 8 MiB." : "First page unavailable.")
        }
        let file = try selection(PDFPreviewFixture.pdf(), in: root)
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: file.path), options: .atomic)
        guard case .unavailable = SelectedAttachmentPreview.read(file, pdfExecutable: tool) else {
            return XCTFail("A replacement file cannot supply a preview or metadata")
        }
    }

    func testUntrustedRendererCannotReadSelectedInput() throws {
        let tool = try PDFPreviewFixture.executable(), root = try folder()
        let fixture = try selection(PDFPreviewFixture.pdf(), in: root)
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: fixture.path))
        defer { try? file.close() }
        let absent = root.appendingPathComponent("Missing")
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tool.executable)
        let requirement = try XCTUnwrap(tool.prepare()?.requirement)
        XCTAssertFalse(PDFRenderer.accepts(getpid(), requirement: requirement),
                       "A different running executable must fail the decoder check")
        for invalid in [PDFRenderer(executable: absent, hashes: tool.hashes),
                        PDFRenderer(executable: link, hashes: tool.hashes),
                        PDFRenderer(executable: tool.executable, hashes: ""),
                        PDFRenderer(executable: tool.executable, hashes: String(repeating: "0", count: 40)),
                        PDFRenderer(executable: tool.executable, hashes: tool.hashes + " or always")] {
            XCTAssertNil(SelectedPDFPreview.read(handle: file, size: .compact, executable: invalid))
            XCTAssertEqual(try file.offset(), 0)
            guard case .metadata = SelectedAttachmentPreview.read(fixture, pdfExecutable: invalid) else {
                return XCTFail("Unverified renderer must fall back to file details")
            }
        }
    }

    func testStreamPreservesACompleteLargePDFAndRejectsAnExtraByte() throws {
        let tool = try PDFPreviewFixture.executable(), root = try folder()
        var document = try PDFPreviewFixture.pdf()
        let tail = try XCTUnwrap(document.range(of: Data("startxref".utf8), options: .backwards))
        document.insert(contentsOf: Data(repeating: 0x20, count: SelectedPDFPreview.byteLimit - document.count), at: tail.lowerBound)
        let path = root.appendingPathComponent("Large.pdf")
        for length in [SelectedPDFPreview.byteLimit, SelectedPDFPreview.byteLimit + 1] {
            try document.write(to: path)
            let input = try FileHandle(forReadingFrom: path)
            defer { try? input.close() }
            let image = SelectedPDFPreview.read(handle: input, size: .compact, executable: tool)
            XCTAssertEqual(image != nil, length == SelectedPDFPreview.byteLimit)
            document.append(0x20)
        }
    }

    func testMemoryAndDeadlineBudgetsAndCancellationReapTheirWorker() async throws {
        let tool = try PDFPreviewFixture.executable()
        let fixture = try selection(PDFPreviewFixture.pdf(), in: folder())
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: fixture.path))
        defer { try? file.close() }
        XCTAssertNil(SelectedPDFPreview.read(handle: file, size: .compact, executable: tool, footprintLimit: 1))
        try file.seek(toOffset: 0)
        XCTAssertNotNil(SelectedPDFPreview.read(handle: file, size: .compact, executable: tool))

        let blocked = Pipe() // No bytes or EOF, keeping the real helper waiting on stdin.
        defer { try? blocked.fileHandleForWriting.close() }
        let clock = ContinuousClock()
        let start = clock.now
        XCTAssertNil(SelectedPDFPreview.read(handle: blocked.fileHandleForReading, size: .compact, executable: tool,
                                             timeout: .milliseconds(100)))
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(2))
        let (events, started) = AsyncStream.makeStream(of: pid_t.self)
        let worker = Task.detached {
            SelectedPDFPreview.read(handle: blocked.fileHandleForReading, size: .regular, executable: tool,
                                    didLaunch: { started.yield($0); started.finish() })
        }
        var iterator = events.makeAsyncIterator()
        let value = await iterator.next()
        let pid = try XCTUnwrap(value)
        let cancelled = clock.now
        worker.cancel()
        let result = await worker.value
        XCTAssertNil(result)
        XCTAssertLessThan(cancelled.duration(to: clock.now), .seconds(1))
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    @MainActor
    func testOffscreenSheetShowsFirstPageAndReplacesItWithUnreadableFileDetails() throws {
        let root = try folder(), good = try selection(PDFPreviewFixture.pdf(), in: root), tool = try PDFPreviewFixture.executable()
        let bad = try selection(Data("%PDF-1.7\nunreadable".utf8), in: root, name: "Unreadable.pdf")
        let view = { (file: ComposerAttachment) in
            SelectedAttachmentSheet(attachment: file, close: {}, pdfExecutable: tool).environment(\.accessibilityEnabled, true)
        }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 310, height: 340),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view(good))
        window.contentView = host
        @MainActor func find(_ node: AnyObject, _ match: (AnyObject) -> Bool) -> AnyObject? {
            if match(node) { return node }
            for child in node.accessibilityChildrenInNavigationOrder?() ?? node.accessibilityChildren?() ?? [] {
                if let result = find(child as AnyObject, match) { return result }
            }
            return nil
        }
        @MainActor func wait(_ message: String, _ match: (AnyObject) -> Bool, line: UInt = #line) throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(6)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let target = find(host, match) { return target }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(find(host, match), message, line: line)
        }
        for width in [310, 620] {
            window.setContentSize(NSSize(width: width, height: 340))
            _ = try wait("Page at width \(width)") { $0.accessibilityLabel?() == "First page of Document.pdf" }
            let details = try wait("Details button") { $0.accessibilityIdentifier?() == "vapor.attachment.preview.details" }
            XCTAssertEqual(details.accessibilityPerformPress?(), true)
            let back = try wait("Show preview button") { $0.accessibilityIdentifier?() == "vapor.attachment.preview.content" }
            XCTAssertEqual(back.accessibilityPerformPress?(), true)
        }
        host.rootView = view(bad)
        _ = try wait("Fallback on replacement") { element in
            if element.accessibilityLabel?() == "First page unavailable." { return true }
            guard let object = element as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")) else { return false }
            return object.value(forKey: "accessibilityValue") as? String == "First page unavailable."
        }
        XCTAssertNil(find(host) { $0.accessibilityLabel?() == "First page of Document.pdf" })
        XCTAssertFalse(window.isVisible)
    }
}
