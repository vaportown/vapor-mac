// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import VaporUI

final class MarkdownReadingTests: XCTestCase {
    // spec[verify markdown.budget.degrade]
    @MainActor func testLargeBodyDefersProjectionAndSmallBodyRendersInline() {
        let reader = MarkdownReading()
        let large = String(repeating: "**Read** the result.\n\n", count: 800)
        let pending: [MarkdownReading.Entry]? = reader.read(large)
        XCTAssertTrue(pending == nil, "A long document must not run the parser during layout")
        let ready: [MarkdownReading.Entry]? = reader.read("**Ready**")
        XCTAssertTrue(ready?.first?.block.runs.first?.strong == true)
        XCTAssertEqual(reader.projections, 2)
        let dense = String(repeating: "x\n\n", count: 680)
        XCTAssertTrue(reader.read(dense) == nil, "A short input can contain hundreds of paragraphs")
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.text.invisible-shown]
    @MainActor func testLiteralPreviewKeepsUTF8BoundariesAndNeutralizesUntrustedText() {
        let reader = MarkdownReading()
        let bytes = String(repeating: "a", count: 511)
        let suffix = String(repeating: "x", count: 3_000)
        XCTAssertNil(reader.read(bytes + "🚀" + suffix))
        XCTAssertEqual(reader.preview, bytes)
        let body = "**title** [link](https://example.invalid/) \u{202e}\u{001b}" + suffix
        XCTAssertNil(reader.read(body))
        XCTAssertTrue(reader.preview.hasPrefix("**title** [link](https://example.invalid/) ⟦U+202E⟧⟦U+001B⟧"))
        XCTAssertNil(reader.read(String(repeating: "\u{001b}", count: 4_096)))
        XCTAssertLessThanOrEqual(reader.preview.utf8.count, 768)
        XCTAssertTrue(reader.preview.hasSuffix("⟦U+001B⟧"))
        let combined = "é" + suffix
        let decomposed = "e\u{0301}" + suffix
        XCTAssertNil(reader.read(combined))
        let revision = reader.projections
        XCTAssertNil(reader.read(decomposed))
        XCTAssertNotEqual(reader.projections, revision)
        XCTAssertTrue(reader.preview.utf8.starts(with: "e\u{0301}".utf8))
        XCTAssertNil(reader.read("a\u{0301}\u{0323}" + suffix))
        XCTAssertNil(reader.read("a\u{0323}\u{0301}" + suffix))
        XCTAssertTrue(reader.preview.utf8.starts(with: "a\u{0323}\u{0301}".utf8))
    }

    // spec[verify markdown.source.utf8]
    @MainActor func testHostReplacesThePreviousBodyBeforeTheReaderFinishes() {
        _ = NSApplication.shared
        func document(_ source: String) -> some View {
            VaporMarkdown(source).frame(width: 286).environment(\.accessibilityEnabled, true)
        }
        func values(_ node: NSObject, depth: Int = 0) -> [String] {
            guard depth < 32 else { return [] }
            let value = NSSelectorFromString("accessibilityValue")
            let children = NSSelectorFromString("accessibilityChildren")
            var result: [String] = []
            if node.responds(to: value), let text = node.perform(value)?.takeUnretainedValue() as? String {
                result.append(text)
            }
            if node.responds(to: children),
               let items = node.perform(children)?.takeUnretainedValue() as? NSArray {
                for case let child as NSObject in items { result += values(child, depth: depth + 1) }
            }
            return result
        }
        let host = NSHostingView(rootView: document("é **Ready**"))
        let rect = CGRect(x: 0, y: 0, width: 286, height: 450)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func text() -> [String] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return values(host)
        }
        XCTAssertTrue(text().contains { $0.utf8.elementsEqual("é Ready".utf8) })
        host.rootView = document("e\u{0301} **Ready**")
        XCTAssertTrue(text().contains { $0.utf8.elementsEqual("e\u{0301} Ready".utf8) })
        host.rootView = document("## Current host\n\n" + String(repeating: "Private reply. ", count: 200))
        let pending = text()
        XCTAssertTrue(pending.contains { $0.hasPrefix("## Current host") })
        XCTAssertFalse(pending.contains { $0.contains("Ready") })

        // Replacing a long brief with another should keep the scroll range
        // until the formatted text can claim its own height.
        host.rootView = document(String(repeating: "Old revision. Read the installation instructions.\n\n", count: 20))
        _ = text()
        let height = host.fittingSize.height
        XCTAssertGreaterThan(height, rect.height)
        host.rootView = document(String(repeating: "Updated instructions for the new version.\n\n", count: 200))
        let edited = text()
        XCTAssertTrue(edited.contains { $0.hasPrefix("Updated instructions") && $0.utf8.count > 512 })
        XCTAssertFalse(edited.contains { $0.contains("Old revision") })
        XCTAssertEqual(host.fittingSize.height, height, accuracy: 1)
        host.rootView = document("Completed.")
        _ = text()
        XCTAssertLessThan(host.fittingSize.height, rect.height)
    }

    // spec[verify markdown.rich.shared]
    @MainActor func testOnlyTheLatestAttachedReaderCanPublish() {
        let started = expectation(description: "The first projection is running")
        let ready = expectation(description: "The last document is ready")
        let gate = AsyncStream<Void>.makeStream()
        let previous = String(repeating: "Old host.\n\n", count: 400)
        let latest = String(repeating: "New host.\n\n", count: 400)
        let queue = MarkdownQueue { source in
            XCTAssertFalse(Thread.isMainThread)
            if source == previous {
                started.fulfill()
                for await _ in gate.stream { break }
            } else {
                XCTAssertEqual(source, latest)
            }
            return MarkdownReading.project(source)
        }
        let reader = MarkdownReading(queue: queue)
        XCTAssertNil(reader.read(previous))
        let retired = reader.projections
        reader.start(retired)
        wait(for: [started], timeout: 3)

        weak var discarded: MarkdownReading?
        do {
            let other = MarkdownReading(queue: queue)
            discarded = other
            _ = other.read("Removed " + previous)
            other.start(other.projections)
        }
        XCTAssertNil(discarded)
        for index in 0..<100 {
            XCTAssertNil(reader.read("Superseded \(index)" + previous))
            reader.start(reader.projections)
        }
        XCTAssertNil(reader.read("Hidden " + previous))
        reader.start(reader.projections)
        reader.stop(reader.projections)
        XCTAssertNil(reader.read(latest))
        let revision = reader.projections
        reader.start(revision)
        reader.start(revision)
        reader.stop(retired)
        XCTAssertTrue(reader.preview.hasPrefix("New host."))
        let listener = reader.objectWillChange.sink { _ in ready.fulfill() }
        gate.continuation.finish()
        wait(for: [ready], timeout: 3)
        listener.cancel()
        let entries = reader.read(latest)
        XCTAssertEqual(entries?.count, 400)
        XCTAssertEqual(entries?.first?.block.runs.first?.text, "New host.")
        XCTAssertEqual(reader.preview, "")
        reader.showMore(retired)
        XCTAssertEqual(reader.page, 0)
        reader.showMore(revision)
        XCTAssertEqual(reader.page, 1)
        XCTAssertNotNil(reader.read("Short reply"))
        XCTAssertEqual(reader.page, 0)
        XCTAssertEqual(reader.preview, "")
    }

    // spec[verify markdown.table.narrow]
    func testRowsStayWithTheirColumnLabelsAndKeepStableByteOffsets() {
        let grid = "| App | Action |\n|---|---|\n" + (1...300).map { "| App \($0) | Repeat |\n" }.joined()
        let entries = MarkdownReading.project(grid)
        XCTAssertGreaterThan(entries.count, 1)
        XCTAssertTrue(entries.allSatisfy { $0.block.cells.first?.runs.first?.text == "App" })
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(entries.map(\.page), Array(entries.indices))
        XCTAssertEqual(entries.flatMap(\.rows).compactMap { $0.cells.first?.runs.first?.text },
                       (1...300).map { "App \($0)" })
    }
}
