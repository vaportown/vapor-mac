// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest

@testable import VaporApp
@testable import VaporUI

@MainActor
final class PublicWorkflowTests: XCTestCase {
    private let revision = "f90992d54b63112be830b17e1f7dfdf5627a9dfbb6e1928622d33752dcd5a17d"

    private func url(_ step: String) -> String {
        "https://vapor.town/workflows/review-a-change?rev=\(revision)#step-\(step)"
    }

    func testPublicReferenceAndExampleAreIndependentOfThePrivateSource() throws {
        let link = url("summarize")
        let retired = link.replacingOccurrences(of: revision, with: String(repeating: "0", count: 64))
        XCTAssertEqual(
            PublicWorkflowSelection.links(in: "[Summary](\(link)). \(retired) \(link) other text"),
            [link, retired])
        XCTAssertTrue(PublicWorkflowSelection.isReference(try XCTUnwrap(URL(string: retired))))
        XCTAssertNil(PublicWorkflowSelection.open(retired))
        XCTAssertNil(PublicWorkflowSelection.open(url("missing")))
        XCTAssertTrue(
            PublicWorkflowSelection.links(in: String(repeating: "k", count: 32_768) + link).isEmpty)
        let selection = try XCTUnwrap(PublicWorkflowSelection.open(link))
        let package = selection.workflow
        XCTAssertEqual(package.id, "vapor-examples/software-handoff")
        XCTAssertEqual(package.steps[selection.index].id, "summarize")
        XCTAssertEqual(package.link(to: package.steps[selection.index])?.absoluteString, link)
        XCTAssertEqual(
            Set(package.edges.filter { $0.target == "summarize" }.map(\.source)), ["tests", "review"])
        let example = try XCTUnwrap(package.examples.first { $0.id == "test-fails" })
        XCTAssertNil(example.status(of: "summarize", at: 1))
        XCTAssertEqual(example.status(of: "summarize", at: 2), "skipped")
    }

    func testWorkflowReferencesFollowTheMountedSource() {
        let link = url("summarize")
        let source = MarkdownSource(text: String(repeating: "Review this guide. ", count: 1_500) + link)
        let references = WorkflowReferences()
        var scans = 0
        func read(_ next: MarkdownSource) -> [String] {
            references.read(next) { text in
                scans += 1
                return PublicWorkflowSelection.links(in: text)
            }
        }

        XCTAssertEqual(read(source), [link])
        for _ in 0..<16 {
            let refreshed = String(decoding: source.text.utf8, as: UTF8.self)
            XCTAssertEqual(read(MarkdownSource(text: refreshed)), [link])
        }
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(read(MarkdownSource(text: "Removed.")), [])
        XCTAssertEqual(scans, 2)
        references.clear()
        XCTAssertEqual(read(MarkdownSource(text: "Removed.")), [])
        XCTAssertEqual(scans, 3)
    }

    private func find(_ id: String, in element: AnyObject) -> AnyObject? {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: AnyObject) -> AnyObject? {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.accessibilityIdentifier?() == id { return node }
            for child in SnapshotRenderer.accessibilityChildren(of: node) {
                if let match = visit(child) { return match }
            }
            return nil
        }
        return visit(element)
    }

    func testUpdatingTheSameBriefWithdrawsAReferenceAboveTheByteLimit() {
        let link = url("summarize")
        let padding = String(repeating: "x", count: 32_768 - link.utf8.count - 3)
        let allowed = link + " " + padding + "é"
        let oversized = link + " " + padding + "e\u{0301}"
        XCTAssertEqual(allowed, oversized)
        XCTAssertEqual(allowed.utf8.count, 32_768)
        XCTAssertEqual(oversized.utf8.count, 32_769)

        func pane(_ source: String) -> some View {
            PublicWorkflowLinks(text: source)
                .frame(width: 358, height: 180, alignment: .topLeading)
                .publicWorkflowNavigation()
                .environment(\.accessibilityEnabled, true)
        }
        let rect = NSRect(x: 0, y: 0, width: 358, height: 180)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: pane(allowed))
        window.contentView = host
        func hasAction() -> Bool {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return find("workflow-open", in: host) != nil
        }
        XCTAssertTrue(hasAction())
        host.rootView = pane(oversized)
        XCTAssertFalse(hasAction())
        host.rootView = pane(allowed)
        XCTAssertTrue(hasAction())
    }

    func testNavigateAndScrubAnOffscreenPublicWindow() async throws {
        VaporFonts.register()
        func forum(_ link: String) throws -> some View {
            let data = try JSONSerialization.data(withJSONObject: [
                "tasks": [], "questions": [], "decisions": [],
                "threads": [
                    [
                        "id": "t", "project": "demo", "title": "Review", "status": "open",
                        "created_by": "Agent", "created_at_secs": 1, "updated_at_secs": 2,
                    ]
                ],
                "posts": [
                    [
                        "id": "p", "thread_id": "t", "project": "demo", "author": "Agent",
                        "created_at_secs": 2, "body": link,
                    ]
                ],
            ])
            let snapshot = try JSONDecoder().decode(ForumSnapshot.self, from: data)
            return VaporForumWorkspaceView(
                snapshot: snapshot, selectedThreadId: .constant("t"), filter: .constant("")
            )
            .publicWorkflowNavigation()
            .environment(\.accessibilityEnabled, true)
        }
        let frame = NSRect(x: -4000, y: -4000, width: 358, height: 680)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: try forum(url("summarize")))
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: frame.size)

        func node(_ id: String) async throws -> AnyObject {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if let found = find(id, in: host) { return found }
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(find(id, in: host), id)
        }
        func press(_ id: String) async throws {
            let button = try await node(id)
            XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
            try await Task.sleep(for: .milliseconds(30))
        }
        try await press("workflow-open")
        try await press("workflow-step-build")
        try await press("workflow-back")
        try await press("workflow-example-test-fails")
        try await press("workflow-later")
        try await press("workflow-later")
        let status = try await node("workflow-example-state")
        let text = try XCTUnwrap(status as? NSObject)
        let value = text.responds(to: NSSelectorFromString("accessibilityValue"))
            ? text.value(forKey: "accessibilityValue") as? String : nil
        let spoken = [status.accessibilityLabel?(), value].compactMap { $0 }.joined(separator: " ")
        XCTAssertTrue(spoken.contains("Summarize · skipped"), spoken)
        if let folder = ProcessInfo.processInfo.environment["VAPOR_TEST_IMAGES"] {
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let destination = URL(fileURLWithPath: folder).appendingPathComponent(
                "public-workflow-mac.png")
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: destination)
        }
        host.rootView = try forum("This source no longer contains a workflow reference.")
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if find("workflow-step-heading", in: host) == nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(find("workflow-step-heading", in: host))
        XCTAssertNil(find("workflow-open", in: host))
    }
}
