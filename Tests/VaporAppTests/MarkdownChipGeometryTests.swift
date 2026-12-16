// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class MarkdownChipGeometryTests: XCTestCase {
    // spec[verify markdown.link.target-shown]
    func testVisibleRangeFollowsTheLineLimitAndWidthAcrossReuse() throws {
        _ = NSApplication.shared
        MarkdownLinkTests.registerCaptureFonts()
        let first = try XCTUnwrap(MarkdownWebLink("https://example.invalid/" + String(repeating: "segment/", count: 10)))
        let last = try XCTUnwrap(MarkdownWebLink("https://vapor.town/docs"))
        let spans: [MarkdownParagraph.Span] = [
            .init(run: MarkdownParagraph.Span.text(first.label).run, link: first), .text(" then "),
            .init(run: MarkdownParagraph.Span.text(last.label).run, link: last),
        ]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 160), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let text = MarkdownLinkView(usingTextLayoutManager: false)
        window.contentView?.addSubview(text)
        text.isEditable = false
        text.isSelectable = false
        text.isVerticallyResizable = false
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.heightTracksTextView = false
        text.textContainer?.lineFragmentPadding = 0
        text.textContainerInset = CGSize(width: 3, height: 0)
        text.layoutManager?.delegate = text
        var style = MarkdownTextStyle(size: 13, title: false)
        style.compact = true
        for (width, limit) in [(CGFloat(140), 1), (220, 2), (580, 5), (140, 1)] {
            style.lines = limit
            text.install(spans, style: style, enabled: true)
            text.setFrameSize(text.measure(width))
            let parts = text.rects(for: 0)
            XCTAssertFalse(parts.isEmpty)
            XCTAssertLessThanOrEqual(parts.count, limit)
            for part in parts {
                let point = CGPoint(x: part.midX, y: part.midY)
                XCTAssertEqual(text.hit(point)?.index, 0)
                XCTAssertTrue(text.bounds.intersects(part))
            }
            if limit < 5 {
                XCTAssertEqual(parts.count, limit)
                XCTAssertTrue(text.rects(for: 1).isEmpty)
                let end = try XCTUnwrap(parts.last)
                XCTAssertNil(text.hit(CGPoint(x: width - 5, y: end.midY)), "Ellipsis must be outside the chip")
            } else {
                XCTAssertFalse(text.rects(for: 1).isEmpty)
            }
        }
        text.install(spans, style: style, enabled: false)
        let rect = try XCTUnwrap(text.rects(for: 0).first)
        XCTAssertNil(text.hit(CGPoint(x: rect.midX, y: rect.midY)))
    }

    // spec[verify ui.design.site-and-app]
    func testMarkAlignsWithTheVisibleLabelAtRowAndReadingSizes() throws {
        _ = NSApplication.shared
        let font = VaporFontRegistry.regularPostScriptName
        let fonts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/VaporApp/Resources/Fonts")
        CTFontManagerRegisterFontsForURL(fonts.appendingPathComponent(font + ".ttf") as CFURL, .process, nil)
        XCTAssertNotNil(NSFont(name: font, size: 13))

        for size: CGFloat in [10.5, 14, 18] {
            let frame = CGRect(x: 0, y: 0, width: 422, height: 60)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            defer { window.close() }
            let text = MarkdownLinkView(usingTextLayoutManager: false)
            window.contentView = text
            text.frame = frame
            text.isEditable = false
            text.isVerticallyResizable = false
            text.textContainer?.lineFragmentPadding = 0
            text.textContainerInset = CGSize(width: 3, height: 0)
            text.drawsBackground = false
            var style = MarkdownTextStyle(size: size, title: false)
            style.ink = .white
            let links = ["https://github.com/team/demo/pull/12", "https://vapor.town/news", "https://example.org"]
            for address in links {
                let link = try XCTUnwrap(MarkdownWebLink(address))
                let run = MarkdownParagraph.Span.text(link.label).run
                text.install([.init(run: run, link: link)], style: style, enabled: true)
                text.setFrameSize(frame.size)
                let hit = try XCTUnwrap(text.rects(for: 0).first)
                let layout = try XCTUnwrap(text.layoutManager)
                let index = layout.glyphIndexForCharacter(at: 1)
                let x = layout.location(forGlyphAt: index).x + text.textContainerOrigin.x
                let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: text.bounds))
                text.cacheDisplay(in: text.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / frame.width
                let pixels = try XCTUnwrap(bitmap.bitmapData)
                XCTAssertEqual(bitmap.bitsPerSample, 8)
                XCTAssertFalse(bitmap.isPlanar)
                let stride = bitmap.bitsPerPixel / 8
                var mark = CGRect.null, label = CGRect.null
                for row in 0..<min(bitmap.pixelsHigh, Int(ceil(hit.maxY * scale))) {
                    for col in 0..<Int(hit.maxX * scale) {
                        // Opaque white in any channel order, excluding the border.
                        let start = row * bitmap.bytesPerRow + col * stride
                        guard (0..<bitmap.samplesPerPixel).allSatisfy({ pixels[start + $0] > 130 }) else { continue }
                        let pixel = CGRect(x: CGFloat(col) / scale, y: CGFloat(row) / scale, width: 1 / scale, height: 1 / scale)
                        if pixel.midX < x { mark = mark.union(pixel) }
                        else { label = label.union(pixel) }
                    }
                }
                let sample = "\(address) \(size) pt, mark \(mark), label \(label), hit \(hit)"
                if ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] != nil { print(sample) }
                XCTAssertFalse(mark.isEmpty || label.isEmpty, sample)
                XCTAssertEqual(mark.midY, label.midY, accuracy: 1, sample)
                XCTAssertGreaterThanOrEqual(mark.height, size * 0.7, sample)
                XCTAssertLessThanOrEqual(mark.minX - hit.minX, 4, sample)
                XCTAssertGreaterThanOrEqual(label.minX - mark.maxX, 1.5, sample)
                XCTAssertLessThanOrEqual(label.minX - mark.maxX, 5, sample)
            }
        }
    }
}
