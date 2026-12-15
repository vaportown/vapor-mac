// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporUI

final class MarkdownLinkTests: XCTestCase {
    private func links(_ source: String) -> [MarkdownWebLink] {
        MarkdownReading.project(source).flatMap { entry in
            entry.block.runs.flatMap { run in MarkdownWebLink.matches(run).map { $0.1 } }
        }
    }

    // spec[verify markdown.core.one] spec[verify markdown.link.target-shown]
    func testWebLinksKeepPunctuationQueriesAndAuthoredDestinations() {
        let bare = "https://example.invalid/doc_(draft)?part=1&style=short#notes"
        let marked = "https://example.invalid/notes."
        let angle = "https://example.invalid/a%20b"
        let source = "Read (\(bare)), [notes](\(marked)), and <\(angle)>."
        let result = links(source)
        XCTAssertEqual(result.map(\.url.absoluteString), [bare, marked, angle])
        XCTAssertTrue(result.allSatisfy { $0.reference == nil })
    }

    // spec[verify markdown.source.utf8] spec[verify markdown.link.target-shown]
    func testOnlyExactLabelsReplaceAppendedDestinations() throws {
        let target = "https://example.invalid/saved"
        let body = "🌦️\n\nPlease [read notes](\(target)) and [résumé](\(target))."
        let entry = try XCTUnwrap(MarkdownReading.project(body).last)
        let captions = entry.captions.sorted { $0.key < $1.key }.map(\.value)
        XCTAssertEqual(captions.map(\.name), ["read notes", "résumé"])
        XCTAssertEqual(captions.map { $0.link.url.absoluteString }, [target, target])
        XCTAssertTrue(entry.block.runs.map(\.text).joined().contains(target))
        for input in ["![alt](\(target))", "[https://other.invalid](\(target))", "[ ](\(target))",
                      "[label](file:///path)", "`[literal](\(target))`", "[bad](\(target)"] {
            XCTAssertTrue(MarkdownReading.project(input).allSatisfy { $0.captions.isEmpty }, input)
        }
    }

    // spec[verify markdown.link.person-opens] spec[verify markdown.remote.no-fetch]
    func testRepositoryReferencesCarryTheAddressAndACopyableIdentifier() throws {
        let root = "https://github.com/vaportown/vapor"
        for (path, value) in [("releases/tag/v1.2.3", "v1.2.3"), ("pull/13", "vaportown/vapor#13"),
                              ("issues/5", "vaportown/vapor#5"), ("commit/abc123456789", "abc123456789")] {
            let target = "\(root)/\(path)?tab=review#details"
            let link = try XCTUnwrap(links(target).first)
            XCTAssertEqual(link.url.absoluteString, target)
            XCTAssertEqual(link.reference?.value, value)
            XCTAssertTrue(link.reference?.label.contains("vaportown/vapor") == true)
        }
        for root in ["https://github.com.invalid", "http://github.com", "https://github.com:8888"] {
            let link = try XCTUnwrap(links(root + "/vaportown/vapor/pull/13").first)
            XCTAssertNil(link.reference)
        }
        for path in ["pull/13/other", "pull/0", "issues/not-a-number", "commit/a", "releases/tag/..",
                     "releases/tag/v1%2Fv2"] {
            let link = try XCTUnwrap(links("\(root)/\(path)").first)
            XCTAssertNil(link.reference)
        }
    }

    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.text.invisible-shown]
    func testOnlyVisibleWebAddressesInProseReceiveActions() {
        for input in ["file:///path", "custom://external", "http:///empty", "https://user@example.invalid/path",
                      "https://example.invalid:65536", "https://example.invalid/\u{202e}abc", "https://bad%zz.invalid",
                      "https://example.invalid/" + String(repeating: "a", count: 2_048),
                      "[go](javascript:alert)", "`https://example.invalid`",
                      "    https://example.invalid", "<a href=\"https://example.invalid\">"] {
            XCTAssertTrue(links(input).isEmpty)
        }
    }

    // spec[verify markdown.budget.degrade]
    func testTooManyLinksKeepTheCompleteProse() throws {
        let input = String(repeating: "https://example.invalid/ ", count: 100) + "End"
        let entry = try XCTUnwrap(MarkdownReading.project(input).first)
        let run = try XCTUnwrap(entry.block.runs.first)
        XCTAssertEqual(run.text, input)
        XCTAssertEqual(MarkdownWebLink.matches(run).count, MarkdownWebLink.limit)
    }

    @MainActor private func elements(in host: NSView) -> [NSObject] {
        host.layoutSubtreeIfNeeded()
        host.window?.displayIfNeeded()
        var nodes = [NSObject]()
        var seen = Set<ObjectIdentifier>()
        func walk(_ node: NSObject) {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return }
            nodes.append(node)
            for child in SnapshotRenderer.accessibilityChildren(of: node) { walk(child) }
        }
        walk(host)
        return nodes
    }

    @MainActor private func contains(_ text: String, in nodes: [NSObject]) -> Bool {
        nodes.contains { node in
            node.responds(to: NSSelectorFromString("accessibilityValue"))
                && node.value(forKey: "accessibilityValue") as? String == text
        }
    }

    @MainActor private func press(_ name: String, in nodes: [NSObject]) throws {
        let button = try XCTUnwrap(nodes.first { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown." + name }, name)
        XCTAssertEqual((button as AnyObject).accessibilityPerformPress?(), true, name)
    }

    // spec[verify markdown.link.person-opens] spec[verify markdown.link.target-shown]
    @MainActor func testSavedForumReleasesRevealTargetsAndOpenOnlyOnConfirmation() throws {
        _ = NSApplication.shared
        let first = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        let second = "https://github.com/vaportown/vapor/releases/tag/v2"
        let notes = "https://example.invalid/notes"
        let source = "Mac release " + first + " Host release " + second + " `" + first + "`\n\nPlease [read notes](\(notes))."
        let names = ["vaportown/vapor-mac v1.2.3", "vaportown/vapor v2", "read notes"]
        for width in [CGFloat(298), 720] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 530),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var opened = [URL]()
            func post(_ text: String) -> some View {
                ForumPostBody(source: text)
                    .environment(\.accessibilityEnabled, true)
                    .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled })
            }
            let host = NSHostingView(rootView: post(source))
            window.contentView = host
            let body = elements(in: host)
            let links = body.filter { ($0 as AnyObject).accessibilityRole?() == .link }
            // AppKit exposes the label of a native text link across releases.
            // Its identifier is optional and can omit the destination entirely.
            XCTAssertEqual(links.compactMap { ($0 as AnyObject).accessibilityLabel?() }, names)
            XCTAssertTrue(contains("Please read notes.", in: body))
            XCTAssertTrue(opened.isEmpty)

            func reveal(_ name: String, _ address: String) throws -> [NSObject] {
                let available = elements(in: host)
                let link = try XCTUnwrap(available.first {
                    ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.link"
                        && ($0 as AnyObject).accessibilityLabel?() == name
                }, name)
                XCTAssertEqual((link as AnyObject).accessibilityPerformPress?(), true, name)
                let deadline = ContinuousClock.now + .seconds(2)
                var controls = elements(in: host)
                while !contains(address, in: controls), ContinuousClock.now < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    controls = elements(in: host)
                }
                XCTAssertTrue(contains(address, in: controls), address)
                XCTAssertTrue(opened.isEmpty)
                return controls
            }
            try press("dismiss", in: reveal(names[0], first))
            try press("dismiss", in: reveal(names[1], second))
            try press("open", in: reveal(names[2], notes))
            XCTAssertEqual(opened.map(\.absoluteString), [notes])
            opened.removeAll()
            try press("open", in: reveal(names[0], first))
            XCTAssertEqual(opened.map(\.absoluteString), [first])
            opened.removeAll()
            _ = try reveal(names[1], second)
            host.rootView = post("Updated post.")
            let changed = elements(in: host)
            XCTAssertTrue(contains("Updated post.", in: changed))
            XCTAssertFalse(contains(second, in: changed))
            XCTAssertFalse(changed.contains { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown.open" })
            XCTAssertTrue(opened.isEmpty)
            XCTAssertFalse(window.isVisible)
        }
    }

    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.link.person-opens]
    @MainActor func testOnlyWebLinksOfferCopyAndOpenActions() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 298, height: 460),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let first = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        var opened = [URL]()
        var copied = [String]()
        let destination = try XCTUnwrap(URL(string: first))
        var selected: MarkdownWebLink?
        let reveal = MarkdownLinkActions.reveal(Binding(get: { selected }, set: { selected = $0 }))
        reveal(try XCTUnwrap(URL(string: "file:///preview")))
        XCTAssertNil(selected)
        reveal(destination)
        let page = MarkdownLinkActions(link: try XCTUnwrap(selected), dismiss: { selected = nil },
                                       copy: { copied.append($0) })
            .environment(\.accessibilityEnabled, true)
            .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled })
        let host = NSHostingView(rootView: page)
        window.contentView = host
        let controls = elements(in: host)
        XCTAssertTrue(contains(first, in: controls))
        try press("copyReference", in: controls)
        try press("copyLink", in: controls)
        XCTAssertEqual(copied, ["v1.2.3", first])
        XCTAssertTrue(opened.isEmpty)
        try press("open", in: controls)
        XCTAssertEqual(opened, [destination])
        XCTAssertNil(selected)
        XCTAssertFalse(window.isVisible)
    }
}
