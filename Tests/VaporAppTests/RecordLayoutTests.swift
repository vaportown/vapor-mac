// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

@MainActor
final class RecordLayoutTests: XCTestCase {
    private func button(in view: NSObject, id: String, depth: Int = 0) -> AnyObject? {
        guard depth < 40 else { return nil }
        if (view as AnyObject).accessibilityIdentifier?() == id { return view }
        let children = NSSelectorFromString("accessibilityChildren")
        guard view.responds(to: children),
              let contents = view.perform(children)?.takeUnretainedValue() as? NSArray else { return nil }
        for case let child as NSObject in contents {
            if let match = button(in: child, id: id, depth: depth + 1) { return match }
        }
        return nil
    }

    // spec[verify ui.navigation.compact-detail] spec[verify field.forum.discussions]
    func testForumBackLeavesOnlyTheVisibleReaderAndKeepsTheDraft() throws {
        let data = #"""
        {"tasks":[],"posts":[],"decisions":[],
         "threads":[{"id":"t","project":"demo","title":"Build report","status":"open","created_by":"Agent","created_at_secs":1,"updated_at_secs":2}],
         "questions":[{"id":"q","project":"demo","question":"Build again?","audience":"owner","author":"Agent","created_at_secs":1,"updated_at_secs":2}]}
        """#
        for compact in [true, false] {
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [])
            store.forumSnapshot = try JSONDecoder().decode(ForumSnapshot.self, from: Data(data.utf8))
            store.forumFilter = "build"
            let controller = MainWindowController(store: store, managesActivationPolicy: false,
                                                  canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
            let model = controller.model
            model.showForum()
            let menus = controller.overlayCoordinator
            let rect = CGRect(origin: .zero, size: compact ? MainWindowMetrics.compactPreviewSize : MainWindowMetrics.defaultSize)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            let root = MainWindowView(store: store, model: model, overlayCoordinator: menus,
                                      canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
            let view = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
            view.sizingOptions = []
            window.contentView = view
            view.frame = rect
            defer { window.contentView = nil }
            let back = compact ? "vapor.compact.back" : "vapor.panel.back"
            func escape() throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                    charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: MainWindowKeys.escapeKey))
                XCTAssertNil(controller.handleKeyDown(event, in: window))
            }
            func item(_ id: String, label: String? = nil) throws -> AnyObject {
                try SnapshotRenderer.element(in: view, id: id, text: label)
            }
            let thread = "vapor.forum.thread.t"
            XCTAssertTrue(try item(thread).accessibilityPerformPress?() == true)
            _ = try item(back, label: "Back to Forum")
            XCTAssertNil(button(in: view, id: "vapor.forum.back"))
            let target = ForumDrafts.Destination(.reply, project: "demo", id: "t")
            store.forumDrafts[target].text = "Review **first**"
            menus.open(id: "workspace-pages", anchorRect: .zero, items: [VaporMenuItem(id: "a", title: "Page") {}])
            try escape()
            XCTAssertFalse(menus.isMenuOpen)
            XCTAssertEqual(store.selectedForumThreadId, "t")
            // A missing record may return on refresh. Keep the reader chosen in the meantime.
            let saved = store.forumSnapshot
            store.forumSnapshot.threads = []
            XCTAssertTrue(try SnapshotRenderer.element(in: view, text: "Answer").accessibilityPerformPress?() == true)
            _ = try item(back, label: "Back to Forum")
            XCTAssertNil(store.selectedForumThreadId)
            store.forumSnapshot = saved
            XCTAssertTrue(try item(back, label: "Back to Forum").accessibilityPerformPress?() == true)
            XCTAssertEqual(model.pane, .forum)
            XCTAssertNil(store.selectedForumThreadId)
            XCTAssertEqual(store.forumDrafts[target].text, "Review **first**")
            XCTAssertEqual(store.forumFilter, "build")
            _ = try item(thread)
            let field = try XCTUnwrap(SnapshotRenderer.visibleTextField(in: view, placeholder: "Search Forum"))
            XCTAssertTrue(window.makeFirstResponder(field))
            XCTAssertNotNil(field.currentEditor())
            try escape()
            XCTAssertNil(field.currentEditor())
            XCTAssertEqual(model.pane, .forum)
            XCTAssertEqual(store.forumFilter, "build")
            XCTAssertTrue(try SnapshotRenderer.element(in: view, text: "Answer").accessibilityPerformPress?() == true)
            _ = try item(back, label: "Back to Forum")
            let answer = ForumDrafts.Destination(.answer(Data("Build again?".utf8)), project: "demo", id: "q")
            store.forumDrafts[answer].text = "Yes, on Mac."
            store.forumSnapshot.questions = []
            XCTAssertTrue(try item(thread).accessibilityPerformPress?() == true)
            _ = try item(back, label: "Back to Forum")
            store.forumSnapshot = saved
            _ = try item("vapor.forum.projectContext")
            XCTAssertEqual(store.forumDrafts[target].text, "Review **first**")
            try escape()
            _ = try item(thread)
            XCTAssertEqual(model.pane, .forum)
            XCTAssertEqual(store.forumDrafts[answer].text, "Yes, on Mac.")
            _ = try item(back, label: "Back to sessions")
            try escape()
            XCTAssertEqual(model.pane, .sessions)
            XCTAssertFalse(window.isVisible)

            // A workspace link waiting for its catalog must not act on the previous thread.
            model.showForum()
            store.selectedForumThreadId = "t"
            _ = try item(back, label: "Back to Forum")
            let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=notes&plugin_id=example%2Fnotes"))
            let link = try XCTUnwrap(WorkspacePageLink(url))
            model.request(.page(.init(link: link, mode: store.client.mode)), store: store)
            try escape()
            XCTAssertEqual(model.pane, .sessions)
            XCTAssertEqual(store.selectedForumThreadId, "t")
            XCTAssertEqual(store.forumDrafts[target].text, "Review **first**")
        }
    }

    func testHistoryPickerOwnsKeysWithAndWithoutSearchFocus() throws {
        let store = PoolStore(environment: [:], allowConnections: false)
        let controller = MainWindowController(store: store, managesActivationPolicy: false,
                                              canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
        controller.model.showsSessionHistory = true
        let menus = controller.overlayCoordinator
        let hosts = ["Studio", "Office"].map {
            HostSummary(hostId: $0, name: $0, online: true, lastSeenSecs: 1, projectCount: 0, activeTasks: 0)
        }
        let root = ZStack(alignment: .topLeading) {
            VaporSessionHistoryView(hosts: hosts, hostID: nil, requiresHost: true,
                                    load: { _, _, _ in SessionHistoryPage(tasks: []) }, close: {})
            VaporMenuOverlayHost(coordinator: menus)
        }
        .environment(menus)
        .frame(width: 540, height: 490)
        .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: root)
        let rect = CGRect(x: 0, y: 0, width: 540, height: 490)
        let window = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        host.sizingOptions = []
        host.frame = rect
        window.contentView = host
        defer { window.contentView = nil }

        func key(_ code: UInt16, _ characters: String, consumed: Bool = true) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: characters, charactersIgnoringModifiers: characters,
                                                       isARepeat: false, keyCode: code))
            XCTAssertEqual(controller.handleKeyDown(event, in: window) == nil, consumed)
        }
        func search(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            for child in view.subviews {
                if let field = search(in: child) { return field }
            }
            return nil
        }
        func picker(showing label: String? = nil) throws -> AnyObject {
            let deadline = ContinuousClock.now + .seconds(1)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let item = button(in: host, id: "vapor.history.host"),
                   label == nil || item.accessibilityLabel?() == label { return item }
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(button(in: host, id: "vapor.history.host"))
        }
        _ = window.makeFirstResponder(nil)
        var stale = false
        menus.open(id: "previous", anchorRect: .zero,
                   items: [VaporMenuItem(id: "archive", title: "Archive") { stale = true }])
        try key(36, "\r", consumed: false)
        XCTAssertFalse(stale)
        menus.dismiss()

        XCTAssertTrue(try picker().accessibilityPerformPress?() == true)
        XCTAssertTrue(menus.isOpen(id: "history-host"))
        try key(53, "\u{1b}")
        XCTAssertFalse(menus.isMenuOpen)
        XCTAssertTrue(controller.model.showsSessionHistory)

        let field = try XCTUnwrap(search(in: host))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        XCTAssertTrue(try picker().accessibilityPerformPress?() == true)
        try key(126, "\u{f700}")
        XCTAssertEqual(menus.highlightedIndex, 1)
        try key(36, "\r")
        XCTAssertFalse(menus.isMenuOpen)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor === window.firstResponder)
        XCTAssertEqual(try picker(showing: "Office").accessibilityLabel?(), "Office")
        XCTAssertTrue(controller.model.showsSessionHistory)
        XCTAssertTrue(window.makeFirstResponder(nil))
        try key(53, "\u{1b}")
        XCTAssertFalse(controller.model.showsSessionHistory)
        XCTAssertFalse(window.isVisible)
    }

    func testVariableHeightActionsWrapInReadingOrderAndKeepTheirRowCenter() {
        let controls = [
            CGSize(width: 60, height: 24), CGSize(width: 44, height: 44),
            CGSize(width: 120, height: 28), CGSize(width: 30, height: 22),
        ]
        let row = VaporActionRow.Arrangement(controls, width: 158, spacing: 8)
        XCTAssertEqual(row.frames.map(\.minX), [0, 68, 0, 128])
        XCTAssertEqual(row.frames.map(\.midY), [22, 22, 66, 66])
        XCTAssertEqual(row.size, CGSize(width: 158, height: 80))
        XCTAssertEqual(VaporActionRow.Arrangement([], width: 0, spacing: 8).size, .zero)
    }

    // One host draws the scrolled content. A second draws the floating menu.
    func testMenuButtonOpensAtTheScrolledPositionEvenWithoutAnotherLayout() throws {
        _ = NSApplication.shared
        let menus = VaporOverlayCoordinator()
        let view = ZStack(alignment: .topLeading) {
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 300)
                    VaporMenuTrigger(id: "more", coordinator: menus, accessibilityId: "mission.more", items: {
                        [VaporMenuItem(id: "edit", title: "Edit brief", action: {})]
                    }) { _, _ in
                        Text("Actions").frame(width: 100, height: 30)
                    }
                    Color.clear.frame(height: 400)
                }
            }
            .padding(.leading, 20).padding(.top, 32)
            VaporMenuOverlayHost(coordinator: menus)
        }
        .coordinateSpace(name: "vaporPanel")
        .padding(.leading, 7).padding(.top, 13)
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
        let rect = CGRect(x: 0, y: 0, width: 420, height: 320)
        host.sizingOptions = []
        host.frame = rect
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollView(in: host))
        let deadline = Date().addingTimeInterval(1)
        while (scroll.documentView?.frame.height ?? 0) < 700 && Date() < deadline {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 220))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(scroll.documentView)
        document.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let limit = Date().addingTimeInterval(2)
        while button(in: document, id: "mission.more") == nil && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            document.layoutSubtreeIfNeeded()
        }
        let trigger = try XCTUnwrap(button(in: document, id: "mission.more"))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 241))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(trigger.accessibilityPerformPress?(), true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertEqual(menus.activeMenu?.anchorRect, CGRect(x: 20, y: 91, width: 100, height: 30))
    }
}
