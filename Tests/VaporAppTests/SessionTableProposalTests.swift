// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
@testable import VaporApp

@MainActor
final class SessionTableProposalTests: XCTestCase {
    let rename = #"{"viewId":"sessions","baseRevision":1,"edits":[{"op":"renameColumn","id":"session-project","label":"Repository"}]}"#

    func testPostRecognizesOneCompleteTopLevelBlock() throws {
        typealias Proposal = SessionTableLayout.Proposal
        let block = "```vapor-view-edit\n" + rename + "\n```"
        let proposal = try XCTUnwrap(Proposal(json: rename))
        XCTAssertEqual(Proposal.inPost("A suggestion.\n\n" + block + "\n\nEnd."), proposal)
        XCTAssertEqual(Proposal.inPost(block.replacingOccurrences(of: "\n", with: "\r\n")), proposal)
        for prose in [rename, block + "\n" + block, "````markdown\n" + block + "\n````",
                      "> " + block.replacingOccurrences(of: "\n", with: "\n> "), String(block.dropLast(3)),
                      String(repeating: "a", count: 17000) + "\n" + block] {
            XCTAssertNil(Proposal.inPost(prose))
        }
    }

    func testUnsupportedAndUnboundedBatchesCannotChangeTheTable() {
        typealias Proposal = SessionTableLayout.Proposal
        for invalid in [rename.replacingOccurrences(of: ":1,", with: ":1,\"baseRevision\":2,"),
                        rename.replacingOccurrences(of: ":1,", with: ":1,\"base\\u0052evision\":2,"),
                        rename.replacingOccurrences(of: "\"op\":", with: "\"op\":\"hideColumn\",\"op\":"),
                        rename.replacingOccurrences(of: "\"id\":", with: "\"id\":\"session-name\",\"id\":"),
                        rename.replacingOccurrences(of: "\"label\":", with: "\"label\":\"First\",\"l\\u0061bel\":"),
                        rename.replacingOccurrences(of: "Repository", with: " Repository "),
                        rename.replacingOccurrences(of: "}]}", with: "},]}"),
                        rename.replacingOccurrences(of: "}]}", with: "}],}"),
                        rename.replacingOccurrences(of: "sessions", with: "secrets"),
                        rename.replacingOccurrences(of: ":1,", with: ":2,"),
                        rename.replacingOccurrences(of: ":1,", with: ":true,"),
                        rename.replacingOccurrences(of: "renameColumn", with: "runCommand"),
                        rename.replacingOccurrences(of: "session-project", with: "session-private"),
                        rename.replacingOccurrences(of: "Repository", with: "\\u202ePrivate"),
                        rename.replacingOccurrences(of: "Repository", with: String(repeating: "x", count: 97)),
                        rename.replacingOccurrences(of: ",\"label\"", with: ",\"host\":\"cloud\",\"label\""),
                        #"{"viewId":"sessions","baseRevision":1,"edits":[]}"#,
                        #"{"viewId":"sessions","baseRevision":1,"edits":[{"op":"hideColumn","id":"session-name"}]}"#,
                        #"{"viewId":"sessions","baseRevision":1,"edits":[{"op":"hideColumn","id":"session-project"},{"op":"hideColumn","id":"session-project"}]}"#,
                        rename + String(repeating: " ", count: 4096)] {
            XCTAssertNil(Proposal(json: invalid), invalid.prefix(64).description)
        }
    }

    func testApplyMergesOnlyReviewedPropertiesAndRejectsAnOutdatedPreview() throws {
        let suite = "vapor.table-proposal." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = MainWindowModel(defaults: defaults)
        let otherWindow = MainWindowModel(defaults: defaults)
        let proposal = try XCTUnwrap(SessionTableLayout.Proposal(json: rename))
        reader.saveSessionTableLayout(.init(name: "Conversation", project: "Repo", showsProject: false))
        let preview = try XCTUnwrap(reader.reviewTableEdit(proposal))
        XCTAssertEqual(preview.after, .init(name: "Conversation", project: "Repository", showsProject: false))
        XCTAssertEqual(reader.sessionTableLayout.project, "Repo")
        otherWindow.saveSessionTableLayout(.init(name: "Chats", status: "State", project: "Folder"))
        XCTAssertFalse(reader.applyTableEdit(proposal, reviewed: preview))
        XCTAssertEqual(reader.sessionTableLayout, otherWindow.sessionTableLayout)
        let refreshed = try XCTUnwrap(reader.reviewTableEdit(proposal))
        XCTAssertTrue(reader.applyTableEdit(proposal, reviewed: refreshed))
        XCTAssertEqual(MainWindowModel(defaults: defaults).sessionTableLayout,
                       .init(name: "Chats", status: "State", project: "Repository"))
        let reset = try XCTUnwrap(SessionTableLayout.Proposal(json: rename.replacingOccurrences(of: "Repository", with: "Project")))
        let baseline = try XCTUnwrap(reader.reviewTableEdit(reset))
        XCTAssertEqual(baseline.after.project, "Project")
        let future = ["batch": ["viewId":"sessions", "baseRevision":2, "edits":[]] as [String:Any]]
        defaults.set(future, forKey: "vapor.sessions.table.columns")
        XCTAssertFalse(reader.applyTableEdit(reset, reviewed: baseline))
        XCTAssertFalse(reader.canEditSessionTable)
        XCTAssertEqual((defaults.dictionary(forKey: "vapor.sessions.table.columns")?["batch"] as? [String:Any])?["baseRevision"] as? Int, 2)
    }

    func testReviewPresentsTheChangeAndAppliesOnlyAfterButtonPress() async throws {
        let model = MainWindowModel(defaults: nil)
        let proposal = try XCTUnwrap(SessionTableLayout.Proposal(json: rename))
        var closed = false
        let view = SessionTableProposalReview(model: model, proposal: proposal, close: { closed = true })
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: .init(x: -4000, y: -4000, width: 430, height: 240),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = .init(origin: .zero, size: window.contentLayoutRect.size)
        func findApply() -> NSObject? {
            var seen = Set<ObjectIdentifier>()
            func visit(_ item: NSObject) -> NSObject? {
                guard seen.count < 256, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
                if (item as AnyObject).accessibilityIdentifier?() == "vapor.tableEdit.apply" { return item }
                for name in ["accessibilityChildrenInNavigationOrder", "accessibilityChildren"] {
                    let selector = NSSelectorFromString(name)
                    guard item.responds(to: selector),
                          let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { continue }
                    for case let child as NSObject in children {
                        if let found = visit(child) { return found }
                    }
                }
                return nil
            }
            return visit(host)
        }
        var button: AnyObject?
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            button = findApply()
            if button != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.sessionTableLayout, .init())
        XCTAssertEqual(try XCTUnwrap(button).accessibilityPerformPress?(), true)
        XCTAssertEqual(model.sessionTableLayout.project, "Repository")
        XCTAssertTrue(closed)
    }
}
