// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class MarkdownChipGeometryTests: XCTestCase {
    // spec[verify markdown.link.target-shown] spec[verify ui.design.site-and-app]
    func testReusedLinksMatchFreshTextAcrossRolesAndAppearanceChanges() throws {
        _ = NSApplication.shared
        func make() -> MarkdownLinkView {
            let view = MarkdownLinkView(usingTextLayoutManager: false)
            view.isEditable = false
            view.isHorizontallyResizable = false
            view.isVerticallyResizable = false
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.heightTracksTextView = false
            view.textContainer?.lineFragmentPadding = 0
            view.layoutManager?.delegate = view
            return view
        }
        let reused = make()
        for compact in [true, false] {
            var style = MarkdownTextStyle(size: compact ? 11 : 16, title: !compact)
            style.compact = compact
            style.lines = compact ? 1 : 0
            for i in 0..<12 {
                if i == 4 { style.ui = "Menlo-Regular" }
                if i == 7 { style.ink = .systemPurple }
                if i == 9 { style.code = "Courier" }
                var lead = MarkdownParagraph.Span.text("Build ", label: i.isMultiple(of: 2))
                lead.run.strong = i.isMultiple(of: 3)
                lead.run.emphasis = i.isMultiple(of: 4)
                lead.run.strike = i.isMultiple(of: 5)
                var file = MarkdownParagraph.Span.text("test.swift")
                file.run.code = true
                let url = "https://example.invalid/change/\(i)"
                let target = try XCTUnwrap(MarkdownWebLink(url))
                var label = MarkdownParagraph.Span.text(i == 3 ? "résumé" : "report")
                label.run.strike = i == 2
                let link = MarkdownParagraph.Span(run: label.run, link: target)
                let fresh = make()
                for view in [fresh, reused] {
                    view.isSelectable = !compact
                    view.install([lead, link, .text(" in "), file], style: style, enabled: true)
                    view.setFrameSize(view.measure(i.isMultiple(of: 2) ? 158 : 580))
                }
                XCTAssertEqual(reused.attributedString(), fresh.attributedString())
                XCTAssertEqual(reused.chips.first?.link, target)
                XCTAssertEqual(reused.chips.first?.width, fresh.chips.first?.width)
                XCTAssertFalse(reused.rects(for: 0).isEmpty)
                XCTAssertEqual(reused.rects(for: 0), fresh.rects(for: 0))
            }
        }
    }

    func testRepeatedStackProposalsLeaveVisibleLinkAtItsReadingWidth() throws {
        _ = NSApplication.shared
        let view = MarkdownLinkView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = CGSize(width: 3, height: 0)
        let container = try XCTUnwrap(view.textContainer)
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        view.layoutManager?.delegate = view
        let chip = try XCTUnwrap(MarkdownParagraph.Span.address("https://example.invalid/notes"))
        var style = MarkdownTextStyle(size: 13, title: false)
        for compact in [true, false] {
            style.compact = compact
            style.lines = compact ? 2 : 0
            view.install([.text("Read "), chip], style: style, enabled: true)
            let collapsed = view.measure(6)
            let ideal = view.measure(nil)
            let fixed = view.measure(223)
            view.setFrameSize(fixed)
            let targets = view.rects(for: 0)
            XCTAssertFalse(targets.isEmpty)
            XCTAssertEqual(view.measure(6), collapsed)
            XCTAssertEqual(container.containerSize.width, 217)
            XCTAssertEqual(view.measure(.infinity), ideal)
            XCTAssertEqual(container.containerSize.width, 217)
            XCTAssertEqual(view.measure(100_000), CGSize(width: 100_000, height: ideal.height))
            _ = view.measure(147)
            XCTAssertEqual(container.containerSize.width, 217)
            XCTAssertEqual(view.measure(223), fixed)
            XCTAssertEqual(view.rects(for: 0), targets)

            let long = MarkdownParagraph.Span.text(String(repeating: "More notes. ", count: 40))
            view.install([long, chip], style: style, enabled: true)
            let next = view.measure(223)
            XCTAssertGreaterThan(next.height, fixed.height)
            view.setFrameSize(next)
            XCTAssertEqual(view.rects(for: 0).isEmpty, compact)
            style.lines = 1
            view.install([long, chip], style: style, enabled: true)
            XCTAssertLessThan(view.measure(223).height, next.height)
        }
    }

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
