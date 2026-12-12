// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest

@testable import VaporApp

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

        func find(_ id: String, in element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == id { return element }
            for child in element.accessibilityChildrenInNavigationOrder?() ?? element
                .accessibilityChildren?() ?? []
            {
                if let match = find(id, in: child as AnyObject) { return match }
            }
            return nil
        }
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
