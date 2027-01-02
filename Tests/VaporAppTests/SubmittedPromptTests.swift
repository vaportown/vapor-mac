// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporUI

@MainActor
final class SubmittedPromptTests: XCTestCase {
    func testOneReadingPerExactPromptAndBoundedFoldedPreview() throws {
        let cache = SubmittedPromptReading()
        func read(_ text: String, fold: Bool = true) -> SubmittedPromptReading.Document {
            cache.document(for: MarkdownSource(text: text), fold: fold)
        }
        XCTAssertFalse(read(String(repeating: "a", count: 700)).collapsible)
        XCTAssertTrue(read(String(repeating: "a", count: 701)).collapsible)
        XCTAssertFalse(read(String(repeating: "a\n", count: 9) + "z").collapsible)
        XCTAssertTrue(read(String(repeating: "a\n", count: 10) + "z").collapsible)
        let long = "  **é**\n" + String(repeating: "a", count: 24_000)
        let document = read(long)
        XCTAssertTrue(document.collapsible)
        let excerpt = MarkdownPreview.Input(document.source.text).source.text
        XCTAssertTrue(excerpt.hasPrefix("  **é**\n"))
        XCTAssertLessThanOrEqual(excerpt.utf8.count, 1_024)
        for _ in 0..<100 { XCTAssertTrue(read(long) === document) }
        XCTAssertTrue(document.original.utf8.elementsEqual(long.utf8))
        let changed = long.decomposedStringWithCanonicalMapping
        XCTAssertFalse(read(changed) === document)
        XCTAssertTrue(read(changed).original.utf8.elementsEqual(changed.utf8))
        XCTAssertFalse(read(changed, fold: false).collapsible)
        let controls = read("**Input**\u{202e}\u{001b}")
        XCTAssertEqual(controls.original, "**Input**⟦U+202E⟧⟦U+001B⟧")
        XCTAssertTrue(controls.source.text.utf8.elementsEqual("**Input**\u{202e}\u{001b}".utf8))
    }

    // spec[verify markdown.rich.shared] spec[verify markdown.source.utf8]
    func testFormattedPromptOriginalCopyAndFoldingUseOneSource() throws {
        _ = NSApplication.shared
        let width: CGFloat = 196
        let rect = CGRect(x: 0, y: 0, width: width, height: 480)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var copied: String?
        func reader(_ text: String, title: Bool = false, conversation: Bool = false,
                    reading: VaporReadingStyle? = nil) -> some View {
            VaporSubmittedPrompt(text, isTitle: title, inConversation: conversation) { copied = $0 }
                .environment(\.vaporReadingStyle, reading)
                .frame(width: width).environment(\.accessibilityEnabled, true)
        }
        let prompt = "    let title = **exact**\n\n- First **item**\n- Second \u{65}\u{301}  \n"
        let host = NSHostingView(rootView: reader(prompt))
        window.contentView = host
        func elements() -> [NSObject] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var result: [NSObject] = []
            var seen = Set<ObjectIdentifier>()
            func walk(_ node: NSObject) {
                guard seen.insert(ObjectIdentifier(node)).inserted else { return }
                result.append(node)
                for key in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder"] {
                    guard node.responds(to: NSSelectorFromString(key)),
                          let children = node.value(forKey: key) as? NSArray else { continue }
                    for case let child as NSObject in children { walk(child) }
                }
            }
            walk(host)
            return result
        }
        func values() -> [String] {
            elements().compactMap { node in
                guard node.responds(to: NSSelectorFromString("accessibilityValue")) else { return nil }
                return node.value(forKey: "accessibilityValue") as? String
            }
        }
        func press(_ id: String, named label: String? = nil) throws {
            let item: AnyObject = try XCTUnwrap(elements().first { node in
                (node as AnyObject).accessibilityIdentifier?() == id
            })
            if let label { XCTAssertEqual(item.accessibilityLabel?(), label) }
            XCTAssertTrue(item.accessibilityPerformPress?() == true)
        }
        XCTAssertTrue(values().contains { $0.contains("let title = **exact**") })
        XCTAssertTrue(values().contains("First item"))
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        try press("vapor.main.detail.copyPrompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(prompt.utf8))
        try press("vapor.prompt.original", named: "Show original")
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual(prompt.utf8) })
        host.rootView = reader(String(decoding: prompt.utf8, as: UTF8.self))
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual(prompt.utf8) })
        try press("vapor.prompt.original", named: "Show formatted")
        XCTAssertTrue(values().contains("First item"))

        let long = String(repeating: "- **One**\n", count: 20) + "Last paragraph"
        host.rootView = reader(long)
        let folded = host.fittingSize.height
        try press("vapor.prompt.fold")
        XCTAssertTrue(values().contains("One"))
        XCTAssertGreaterThan(host.fittingSize.height, folded)
        host.rootView = reader(long)
        XCTAssertTrue(values().contains("One"))
        try press("vapor.prompt.fold")
        XCTAssertLessThanOrEqual(host.fittingSize.height, folded + 1)
        try press("vapor.main.detail.copyPrompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(long.utf8))
        try press("vapor.prompt.original")
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual(long.utf8) })

        host.rootView = reader("**é**", title: true)
        XCTAssertTrue(values().contains("é"))
        try press("vapor.prompt.original")
        XCTAssertTrue(values().contains("**é**"))
        host.rootView = reader("**e\u{301}**", title: true)
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual("e\u{301}".utf8) })
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)

        // An authored title follows the same type preference as the row.
        // The original and copy actions must still use the input bytes.
        let authored = "Make the **cafe\u{301}** sign"
        func style(_ size: CGFloat) -> VaporReadingStyle {
            .init(headingSize: 21, title: size, body: 14, detail: 12, largeText: size > 20)
        }
        host.rootView = reader(authored, title: true, reading: style(15))
        XCTAssertFalse(values().isEmpty)
        let compactHeight = host.fittingSize.height
        host.rootView = reader(authored, title: true, reading: style(30))
        XCTAssertFalse(values().isEmpty)
        XCTAssertGreaterThan(host.fittingSize.height, compactHeight)
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        try press("vapor.prompt.original")
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual(authored.utf8) })
        try press("vapor.main.detail.copyPrompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(authored.utf8))

        let queued = "## Waiting for formatting\n\n" + String(repeating: "Large prompt. ", count: 320)
        host.rootView = reader(queued)
        try press("vapor.prompt.fold")
        XCTAssertTrue(values().contains { $0.hasPrefix("## Waiting for formatting") })
        try press("vapor.prompt.original")
        XCTAssertTrue(values().contains { $0.utf8.elementsEqual(queued.utf8) })
        try press("vapor.main.detail.copyPrompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(queued.utf8))

        // A plain line has only one representation. Keep the copy target
        // next to the message and leave the text in place after a copy.
        let plain = "Check totals"
        host.rootView = reader(plain, conversation: true)
        func promptFrame(of value: String) throws -> CGRect {
            let item: AnyObject = try XCTUnwrap(elements().first {
                $0.responds(to: NSSelectorFromString("accessibilityValue")) &&
                    $0.value(forKey: "accessibilityValue") as? String == value
            })
            return try XCTUnwrap(item.accessibilityFrame?())
        }
        XCTAssertFalse(elements().contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.prompt.original" })
        let copy: AnyObject = try XCTUnwrap(elements().first {
            ($0 as AnyObject).accessibilityIdentifier?() == "vapor.main.detail.copyPrompt"
        })
        let before = try promptFrame(of: plain)
        let target = try XCTUnwrap(copy.accessibilityFrame?())
        XCTAssertGreaterThanOrEqual(target.width, 20)
        XCTAssertGreaterThanOrEqual(target.height, 20)
        XCTAssertGreaterThanOrEqual(target.minX, before.maxX)
        XCTAssertGreaterThan(before.maxY, target.minY)
        XCTAssertLessThan(before.minY, target.maxY)
        try press("vapor.main.detail.copyPrompt", named: "Copy prompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(plain.utf8))
        XCTAssertEqual(try promptFrame(of: plain), before)
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)

        for value in ["Confirm  twice", "Confirm ", "An\u{202e}update", "Check\nagain", "See https://example.invalid"] {
            host.rootView = reader(value, conversation: true)
            try press("vapor.prompt.original", named: "Show original prompt")
            try press("vapor.main.detail.copyPrompt")
            XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(value.utf8))
        }
        let followup = "**Yes**"
        host.rootView = reader(followup, conversation: true)
        XCTAssertTrue(values().contains("Yes"))
        let label: AnyObject = try XCTUnwrap(elements().first {
            $0.responds(to: NSSelectorFromString("accessibilityValue")) &&
                $0.value(forKey: "accessibilityValue") as? String == "Yes"
        })
        let frame = try XCTUnwrap(label.accessibilityFrame?())
        let panel = window.convertToScreen(host.convert(host.bounds, to: nil))
        XCTAssertGreaterThan(frame.minX, panel.midX)
        XCTAssertLessThanOrEqual(frame.maxX, panel.maxX)
        try press("vapor.prompt.original", named: "Show original prompt")
        XCTAssertTrue(values().contains(followup))
        try press("vapor.main.detail.copyPrompt")
        XCTAssertEqual(copied, followup)
        try press("vapor.prompt.original", named: "Show formatted prompt")
        XCTAssertTrue(values().contains("Yes"))
        host.rootView = reader(queued, conversation: true)
        try press("vapor.prompt.fold")
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        try press("vapor.main.detail.copyPrompt")
        XCTAssertTrue(try XCTUnwrap(copied).utf8.elementsEqual(queued.utf8))
    }
}
