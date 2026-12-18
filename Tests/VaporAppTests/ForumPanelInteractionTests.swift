// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
import VaporUI

@MainActor
final class ForumPanelInteractionTests: XCTestCase {
    // spec[verify forum.view.documents]
    func testReadSourceToggleAndReplaceSamePostInTheForum() throws {
        let card = "```vapor-view-v1\n" + #"{"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}"# + "\n```"
        func forum(_ body: String, selected: String? = "t") throws -> some View {
            let data = try JSONSerialization.data(withJSONObject: [
                "tasks": [], "questions": [], "decisions": [],
                "threads": [["id": "t", "project": "demo", "title": "Build report", "status": "open",
                             "created_by": "Agent", "created_at_secs": 1, "updated_at_secs": 2]],
                "posts": [["id": "p", "thread_id": "t", "project": "demo", "author": "Agent",
                           "created_at_secs": 2, "body": body]]
            ])
            let snapshot = try JSONDecoder().decode(ForumSnapshot.self, from: data)
            return VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: .constant(selected), filter: .constant(""))
                .environment(\.accessibilityEnabled, true)
        }
        let frame = NSRect(x: -4000, y: -4000, width: 600, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: try forum(card))
        window.contentView = view
        func find(_ predicate: (AnyObject) -> Bool, in element: AnyObject) -> AnyObject? {
            if predicate(element) { return element }
            for child in element.accessibilityChildrenInNavigationOrder?() ?? element.accessibilityChildren?() ?? [] {
                if let match = find(predicate, in: child as AnyObject) { return match }
            }
            return nil
        }
        func waitFor(_ predicate: (AnyObject) -> Bool) throws -> AnyObject {
            let deadline = Date().addingTimeInterval(2)
            repeat {
                view.layoutSubtreeIfNeeded()
                if let match = find(predicate, in: view) { return match }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } while Date() < deadline
            return try XCTUnwrap(find(predicate, in: view))
        }
        func press(_ label: String) throws {
            let button = try waitFor { $0.accessibilityIdentifier?() == "vapor.forum.inlinePanel.source" && $0.accessibilityLabel?() == label }
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
        }
        func contains(_ text: String, in element: AnyObject) -> Bool {
            if element.accessibilityLabel?() == text { return true }
            guard let object = element as? NSObject, object.responds(to: NSSelectorFromString("accessibilityValue")) else { return false }
            return object.value(forKey: "accessibilityValue") as? String == text
        }
        _ = try waitFor { contains("Passed", in: $0) }
        try press("Show source")
        _ = try waitFor { contains(card, in: $0) }
        try press("Show panel")
        _ = try waitFor { contains("Passed", in: $0) }
        let replacement = card.replacingOccurrences(of: "key_value_card", with: "unsupported")
        view.rootView = try forum(replacement)
        _ = try waitFor { contains(replacement, in: $0) }
        _ = try waitFor { contains("Vapor can’t display this panel. Here’s the original post.", in: $0) }
        XCTAssertNil(find({ $0.accessibilityIdentifier?() == "vapor.forum.inlinePanel.source" }, in: view))
        XCTAssertNil(find({ contains("Passed", in: $0) }, in: view))

        // The list shows the result without a nested button or the underlying JSON.
        view.rootView = try forum(card, selected: nil)
        _ = try waitFor { item in
            let label = item.accessibilityLabel?() ?? ""
            return label.contains("Result") && label.contains("Passed") && !label.contains("key_value_card")
                || contains("Build · Target iPhone · Result Passed", in: item)
        }
        XCTAssertNil(find({ $0.accessibilityIdentifier?() == "vapor.forum.inlinePanel.source" }, in: view))
    }
}
