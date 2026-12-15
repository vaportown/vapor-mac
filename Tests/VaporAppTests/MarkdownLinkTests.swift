// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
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

    // spec[verify markdown.link.person-opens] spec[verify markdown.link.target-shown]
    @MainActor func testSavedForumReleasesRevealTargetsAndOpenOnlyOnConfirmation() throws {
        _ = NSApplication.shared
        let first = "https://github.com/vaportown/vapor-mac/releases/tag/v1.2.3"
        let second = "https://github.com/vaportown/vapor/releases/tag/v2"
        let notes = "https://example.invalid/notes"
        let source = "Mac release " + first + " Host release " + second + " `" + first + "`"
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 298, height: 460),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = [URL]()
        var copied = [String]()
        func mount(_ content: some View) -> [NSObject] {
            let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true)
                .environment(\.openURL, OpenURLAction { url in opened.append(url); return .handled }))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var nodes = [NSObject]()
            var seen = Set<ObjectIdentifier>()
            func walk(_ node: NSObject) {
                guard seen.insert(ObjectIdentifier(node)).inserted else { return }
                nodes.append(node)
                for key in ["accessibilityChildren", "accessibilityChildrenInNavigationOrder"] {
                    guard node.responds(to: NSSelectorFromString(key)), let list = node.value(forKey: key) as? NSArray else { continue }
                    for case let child as NSObject in list { walk(child) }
                }
            }
            walk(host)
            return nodes
        }
        let post = mount(ForumPostBody(source: source + "\n\nPlease [read notes](\(notes))."))
        let links = post.filter { ($0 as AnyObject).accessibilityRole?() == .link }
        XCTAssertEqual(links.compactMap { ($0 as AnyObject).accessibilityIdentifier?() }, [first, second, notes])
        XCTAssertEqual((try XCTUnwrap(links.last) as AnyObject).accessibilityLabel?(), "read notes")
        XCTAssertTrue(post.contains { node in
            node.responds(to: NSSelectorFromString("accessibilityValue"))
                && node.value(forKey: "accessibilityValue") as? String == "Please read notes."
        })
        XCTAssertTrue(opened.isEmpty)
        let destination = try XCTUnwrap(URL(string: first))
        var selected: MarkdownWebLink?
        let reveal = MarkdownLinkActions.reveal(Binding(get: { selected }, set: { selected = $0 }))
        reveal(try XCTUnwrap(URL(string: "file:///preview")))
        XCTAssertNil(selected)
        reveal(destination)
        let actions = MarkdownLinkActions(link: try XCTUnwrap(selected), dismiss: { selected = nil },
                                          copy: { copied.append($0) })
        let controls = mount(actions)
        XCTAssertTrue(controls.contains { node in
            node.responds(to: NSSelectorFromString("accessibilityValue"))
                && node.value(forKey: "accessibilityValue") as? String == first
        })
        func press(_ name: String) throws {
            let button = try XCTUnwrap(controls.first { ($0 as AnyObject).accessibilityIdentifier?() == "vapor.markdown." + name })
            XCTAssertEqual((button as AnyObject).accessibilityPerformPress?(), true)
        }
        try press("copyReference")
        try press("copyLink")
        XCTAssertEqual(copied, ["v1.2.3", first])
        XCTAssertTrue(opened.isEmpty)
        try press("open")
        XCTAssertEqual(opened, [destination])
        XCTAssertNil(selected)
        XCTAssertFalse(window.isVisible)
    }
}
